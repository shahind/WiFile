import Foundation

public final class ChatMessage: Codable, Identifiable {
    public var id: String
    public var from: String?
    public var fromName: String?
    public var to: String?          // nil = everyone
    public var toName: String?
    public var time: Int64 = 0      // unix ms
    public var text: String?
    public var fileName: String?
    public var fileSize: Int64 = 0
    public var localPath: String?   // local only: where the attachment lives on this machine
    public var outgoing = false     // local only
    public var status: String?      // not persisted

    enum CodingKeys: String, CodingKey {
        case id = "Id", from = "From", fromName = "FromName", to = "To", toName = "ToName", time = "Time"
        case text = "Text", fileName = "FileName", fileSize = "FileSize", localPath = "LocalPath", outgoing = "Outgoing"
    }

    init(id: String) { self.id = id }

    public var isFile: Bool { fileName != nil }
    public var date: Date { Date(timeIntervalSince1970: Double(time) / 1000) }

    func toWire() -> JDict {
        ["id": id, "from": Json.opt(from), "fromName": Json.opt(fromName), "to": Json.opt(to), "toName": Json.opt(toName),
         "time": time, "text": Json.opt(text), "fileName": Json.opt(fileName), "fileSize": fileSize]
    }

    static func fromWire(_ d: JDict) -> ChatMessage {
        let m = ChatMessage(id: d.str("id") ?? newId())
        m.from = d.str("from")
        m.fromName = d.str("fromName") ?? "Unknown"
        m.to = d.str("to")
        m.toName = d.str("toName")
        m.time = d.long("time")
        m.text = d.str("text")
        m.fileName = d.str("fileName")
        m.fileSize = d.long("fileSize")
        return m
    }
}

/// Direct peer-to-peer chat. A message (plus optional attachment bytes) is pushed straight to each
/// online recipient; attachments land in the receive folder (~/Downloads/WiFile).
public final class ChatService {
    let myId: () -> String
    let myName: () -> String
    let peers: () -> [Peer]
    let findPeer: (String?) -> Peer?
    let connect: (Peer) throws -> TCPConn
    let historyFile: String
    private let gate = NSLock()
    private var receiving: Set<String> = []
    public let receiveDir: String

    public var messageReceived: ((ChatMessage) -> Void)?
    public var messageUpdated: ((ChatMessage) -> Void)?
    /// A message was removed (by us, or by its sender for everyone).
    public var messageDeleted: ((String) -> Void)?

    init(myId: @escaping () -> String, myName: @escaping () -> String, peers: @escaping () -> [Peer],
         findPeer: @escaping (String?) -> Peer?, receiveDir: String, historyFile: String,
         connect: @escaping (Peer) throws -> TCPConn) {
        self.myId = myId
        self.myName = myName
        self.peers = peers
        self.findPeer = findPeer
        self.receiveDir = receiveDir
        self.historyFile = historyFile
        self.connect = connect
    }

    private func readLines() -> [String] {
        guard let s = try? String(contentsOfFile: historyFile, encoding: .utf8) else { return [] }
        return s.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    private func writeLines(_ lines: [String]) {
        try? (lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")).write(toFile: historyFile, atomically: true, encoding: .utf8)
    }

    private static func decode(_ line: String) -> ChatMessage? { try? JSONDecoder().decode(ChatMessage.self, from: Data(line.utf8)) }

    public func loadHistory(max: Int = 200) -> [ChatMessage] {
        gate.lock(); defer { gate.unlock() }
        let all = readLines()
        // Keep the history file bounded.
        if all.count > 2000 { writeLines(Array(all.suffix(1000))) }
        return all.suffix(max).compactMap(ChatService.decode)
    }

    private func persist(_ m: ChatMessage) {
        gate.lock(); defer { gate.unlock() }
        guard let data = try? JSONEncoder().encode(m) else { return }
        let line = String(decoding: data, as: UTF8.self) + "\n"
        if let h = FileHandle(forWritingAtPath: historyFile) {
            h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
        } else {
            try? line.write(toFile: historyFile, atomically: false, encoding: .utf8)
        }
    }

    private func targets(_ m: ChatMessage) -> [Peer] {
        m.to == nil ? peers() : [findPeer(m.to)].compactMap { $0 }
    }

    /// Removes a message from this machine; with `everyone` (own messages only) also asks every
    /// recipient that is online to remove it.
    public func delete(_ m: ChatMessage, everyone: Bool) {
        _ = removeFromHistory(m.id, requiredFrom: nil)
        messageDeleted?(m.id)
        guard everyone, m.outgoing else { return }
        let request: JDict = ["t": "chatdel", "id": m.id, "from": myId()]
        for peer in targets(m) {
            DispatchQueue.global().async { [self] in
                for attempt in 1...3 {
                    do {
                        let c = try connect(findPeer(peer.id) ?? peer)
                        defer { c.close() }
                        try Wire.send(c, request)
                        _ = try Wire.receive(c)
                        return
                    } catch {
                        Log.error("chat delete to \(peer) (attempt \(attempt))", error)
                        Thread.sleep(forTimeInterval: 2.0 * Double(attempt))
                    }
                }
            }
        }
    }

    /// A sender asks us to delete one of its messages.
    func receiveDelete(_ c: TCPConn, _ h: JDict) throws {
        let id = h.str("id")
        // Only the original sender may delete a message for everyone.
        let removed = id != nil && removeFromHistory(id!, requiredFrom: h.str("from") ?? "")
        try Wire.send(c, ["ok": true, "removed": removed])
        if removed { messageDeleted?(id!) }
    }

    private func removeFromHistory(_ id: String, requiredFrom: String?) -> Bool {
        gate.lock(); defer { gate.unlock() }
        var kept: [String] = []
        var found = false
        for line in readLines() {
            if let m = ChatService.decode(line), m.id == id, requiredFrom == nil || m.from == requiredFrom {
                found = true
                continue
            }
            kept.append(line)
        }
        if found { writeLines(kept) }
        return found
    }

    @discardableResult
    public func sendText(_ text: String, to toId: String?) -> ChatMessage {
        let m = newMessage(toId)
        m.text = text
        return send(m, attachment: nil)
    }

    @discardableResult
    public func sendFile(_ path: String, to toId: String?) -> ChatMessage {
        let m = newMessage(toId)
        m.fileName = (path as NSString).lastPathComponent
        m.fileSize = FileStat.of(path)?.size ?? 0
        m.localPath = path
        return send(m, attachment: path)
    }

    private func newMessage(_ toId: String?) -> ChatMessage {
        let m = ChatMessage(id: newId())
        m.from = myId()
        m.fromName = myName()
        m.to = toId
        m.toName = findPeer(toId)?.name
        m.time = Int64(Date().timeIntervalSince1970 * 1000)
        m.outgoing = true
        return m
    }

    private func send(_ m: ChatMessage, attachment: String?) -> ChatMessage {
        persist(m)
        let targets = targets(m)
        if targets.isEmpty {
            m.status = "Not delivered — no one else is online"
            return m
        }
        m.status = m.isFile ? "Sending…" : ""
        let counter = NSLock()
        var ok = 0, left = targets.count
        for peer in targets {
            DispatchQueue.global().async { [self] in
                // A few retries ride out Wi-Fi hiccups and a peer that is just reconnecting.
                var success = false
                for attempt in 1...4 {
                    do {
                        try sendTo(findPeer(peer.id) ?? peer, m, attachment)
                        success = true
                        break
                    } catch {
                        Log.error("chat send to \(peer) (attempt \(attempt))", error)
                        if attempt < 4 { Thread.sleep(forTimeInterval: 2.0 * Double(attempt)) }
                    }
                }
                counter.lock()
                if success { ok += 1 }
                left -= 1
                let finished = left == 0, okNow = ok
                counter.unlock()
                if finished {
                    m.status = okNow == targets.count
                        ? (targets.count == 1 ? "Delivered" : "Delivered to \(okNow)")
                        : okNow == 0 ? "Not delivered" : "Delivered to \(okNow) of \(targets.count)"
                    messageUpdated?(m)
                }
            }
        }
        return m
    }

    private func sendTo(_ peer: Peer, _ m: ChatMessage, _ attachment: String?) throws {
        let c = try connect(peer)
        defer { c.close() }
        if let attachment {
            guard let fh = FileHandle(forReadingAtPath: attachment) else { throw WireError.remote("can't open \(attachment)") }
            defer { try? fh.close() }
            let len = Int64(try fh.seekToEnd())
            try fh.seek(toOffset: 0)
            try Wire.send(c, ["t": "chat", "msg": m.toWire(), "len": len])
            try Wire.copy(from: fh, to: c, count: len)
        } else {
            try Wire.send(c, ["t": "chat", "msg": m.toWire(), "len": 0])
        }
        let r = try Wire.receive(c)
        if !r.bool("ok") { throw WireError.remote(r.str("err") ?? "rejected") }
    }

    func receive(_ c: TCPConn, _ h: JDict) throws {
        let m = ChatMessage.fromWire(h.dict("msg") ?? [:])
        let len = h.long("len")
        if m.fileName != nil {
            try FileManager.default.createDirectory(atPath: receiveDir, withIntermediateDirectories: true)
            let name = PathUtil.safeFileName(m.fileName)
            gate.lock()
            var dest = PathUtil.uniquePath(receiveDir, name)
            var i = 1
            while receiving.contains(dest) {
                let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
                dest = PathUtil.uniquePath(receiveDir, ext.isEmpty ? "\(stem) (\(i))" : "\(stem) (\(i)).\(ext)")
                i += 1
            }
            receiving.insert(dest) // reserve the name while bytes arrive
            gate.unlock()
            let part = dest + ".wifile-part"
            defer { gate.lock(); receiving.remove(dest); gate.unlock() }
            do {
                FileManager.default.createFile(atPath: part, contents: nil)
                guard let fh = FileHandle(forWritingAtPath: part) else { throw WireError.remote("can't write \(part)") }
                defer { try? fh.close() }
                try Wire.copy(from: c, to: fh, count: len)
                try fh.close()
                try FileManager.default.moveItem(atPath: part, toPath: dest)
            } catch {
                try? FileManager.default.removeItem(atPath: part)
                throw error
            }
            m.localPath = dest
            m.fileSize = len
        }
        try Wire.send(c, ["ok": true])
        persist(m)
        messageReceived?(m)
    }
}
