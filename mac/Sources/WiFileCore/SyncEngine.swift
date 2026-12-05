import Foundation
import CoreServices

public struct SyncStatus {
    public var busy: Bool
    public var text: String
    public var pending: Int
    public init(busy: Bool, text: String, pending: Int) { self.busy = busy; self.text = text; self.pending = pending }
}

/// Keeps the local shared folder identical to every peer's copy (Windows or Mac).
///
/// Model: each node keeps an index (path -> version). A local scan turns disk changes into new
/// versions stamped with a hybrid clock; peers pull each other's index deltas and apply any version
/// newer than their own (last writer wins). Deletions are tombstones. All disk mutation happens on
/// a single sync thread, so there are no local races.
public final class SyncEngine {
    final class Pending {
        var entry: FileEntry
        var sources: Set<String> = []
        var attempts = 0
        var notBefore = Date.distantPast
        init(_ e: FileEntry) { entry = e }
    }

    struct Cursor { var epoch: String?; var seq: Int64 }
    struct TrashItem { var path: String; var size: Int64; var hash: String?; var at: Date }

    static let fullScanInterval: TimeInterval = 30
    static let trashKeep: TimeInterval = 5 * 60

    public let root: String
    let trashDir, tmpDir, myId: String
    let peers: () -> [Peer]
    let findPeer: (String) -> Peer?
    let connect: (Peer) throws -> TCPConn
    private var pending: [String: Pending] = [:]   // sync thread only
    private var cursors: [String: Cursor] = [:]    // sync thread only
    private var trash: [TrashItem] = []            // sync thread only
    private let wake = NSCondition()
    private var wakeFlag = false
    private var stream: FSEventStreamRef?
    private let fsQueue = DispatchQueue(label: "WiFile.FSEvents")
    private var thread: Thread?
    private var running = false
    private var stopped = DispatchSemaphore(value: 0)
    private var scanRequested = true
    private let flagGate = NSLock()
    private var lastFsEvent = Date.distantPast
    private var lastScan = Date.distantPast, lastAnnounce = Date.distantPast, lastPurge = Date.distantPast
    private var lastStatus: String?
    private var announcedSeq: Int64 = 0

    public let index: FileIndex
    public private(set) var currentStatus = SyncStatus(busy: true, text: "Starting…", pending: 0)

    /// Local index sequence advanced; peers should be told.
    public var indexAdvanced: (() -> Void)?
    public var statusChanged: ((SyncStatus) -> Void)?
    /// A file or folder changed on disk (full path, is folder, removed). Lets the UI refresh instantly.
    public var itemChanged: ((String, Bool, Bool) -> Void)?

    init(root: String, dataDir: String, myId: String, peers: @escaping () -> [Peer],
         findPeer: @escaping (String) -> Peer?, connect: @escaping (Peer) throws -> TCPConn) {
        self.root = (root as NSString).standardizingPath
        self.myId = myId
        self.peers = peers
        self.findPeer = findPeer
        self.connect = connect
        trashDir = (dataDir as NSString).appendingPathComponent("trash")
        tmpDir = (dataDir as NSString).appendingPathComponent("tmp")
        index = FileIndex(file: (dataDir as NSString).appendingPathComponent("index.dat"))
    }

    func start() throws {
        let fm = FileManager.default
        for d in [root, tmpDir, trashDir] { try fm.createDirectory(atPath: d, withIntermediateDirectories: true) }
        for f in (try? fm.contentsOfDirectory(atPath: tmpDir)) ?? [] { try? fm.removeItem(atPath: (tmpDir as NSString).appendingPathComponent(f)) }
        for d in (try? fm.contentsOfDirectory(atPath: trashDir)) ?? [] { recycle((trashDir as NSString).appendingPathComponent(d)) }
        index.load()
        startWatcher()
        running = true
        let t = Thread { [weak self] in self?.loop() }
        t.name = "WiFile-Sync"
        t.start()
        thread = t
    }

    private func startWatcher() {
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        let cb: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<SyncEngine>.fromOpaque(info).takeUnretainedValue().onFsEvent()
        }
        // Watch the parent too, so deleting/moving the shared folder itself is noticed.
        guard let s = FSEventStreamCreate(nil, cb, &ctx, [root] as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.15,
                                          FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot)) else { return }
        FSEventStreamSetDispatchQueue(s, fsQueue)
        FSEventStreamStart(s)
        stream = s
    }

    private func onFsEvent() {
        flagGate.lock(); lastFsEvent = Date(); scanRequested = true; flagGate.unlock()
    }

    /// Wake the sync thread (a peer advertised new changes).
    public func poke() {
        wake.lock(); wakeFlag = true; wake.signal(); wake.unlock()
    }

    public func requestScan() {
        flagGate.lock(); scanRequested = true; flagGate.unlock()
        poke()
    }

    private func loop() {
        defer { stopped.signal() }
        while running {
            wake.lock()
            if !wakeFlag { _ = wake.wait(until: Date().addingTimeInterval(0.7)) }
            wakeFlag = false
            wake.unlock()
            if !running { break }
            autoreleasepool {
                flagGate.lock()
                let quiet = Date().timeIntervalSince(lastFsEvent) > 0.6
                let doScan = (scanRequested && quiet) || Date().timeIntervalSince(lastScan) > SyncEngine.fullScanInterval
                if doScan { scanRequested = false }
                flagGate.unlock()
                if doScan {
                    scan()
                    lastScan = Date()
                }
                pull()
                processPending()
                if Date().timeIntervalSince(lastPurge) > 30 { purgeTrash() }
                flush(force: true)
            }
        }
    }

    /// Persist the index and announce new versions to peers.
    private func flush(force: Bool) {
        let seq = index.seq
        if seq == announcedSeq { return }
        if !force && Date().timeIntervalSince(lastAnnounce) < 1 { return }
        index.saveIfDirty()
        announcedSeq = seq
        lastAnnounce = Date()
        indexAdvanced?()
    }

    // MARK: - local scan

    struct DiskItem { var path: String; var isDir: Bool; var size: Int64; var mtime: Int64 }

    private func scan() {
        var isDir: ObjCBool = false
        if !FileManager.default.fileExists(atPath: root, isDirectory: &isDir) || !isDir.boolValue {
            // Shared folder was deleted/moved away. Never interpret that as "delete everything
            // everywhere": recreate it and fetch the full content again from peers.
            Log.info("Shared folder missing - recreating and resyncing")
            try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
            index.reset()
            cursors.removeAll()
            return
        }

        var disk: [String: DiskItem] = [:]
        var unreadable: [String] = []
        walk(root, "", &disk, &unreadable)

        let now = Ticks.now
        for d in disk.values {
            let l = index.get(d.path)
            var changed: Bool
            if d.isDir {
                changed = l == nil || l!.deleted || !l!.isDir
            } else {
                changed = l == nil || l!.deleted || l!.isDir || l!.size != d.size || l!.mtime != d.mtime
            }
            if !changed, let l, l.path != d.path { changed = true } // case-only rename
            if !changed { continue }

            var hash: String?
            if !d.isDir {
                // Skip files still being written (recent mtime); retry soon.
                if now - d.mtime < Ticks.fromSeconds(1.5) {
                    flagGate.lock(); scanRequested = true; flagGate.unlock()
                    continue
                }
                hash = FileEntry.fingerprint(path: PathUtil.toFull(root, d.path))
                if hash == nil {
                    flagGate.lock(); scanRequested = true; flagGate.unlock()
                    continue
                }
                if var same = l, !same.deleted, !same.isDir, same.hash == hash, same.size == d.size, same.path == d.path {
                    // Only the timestamp moved: refresh local metadata, no new version.
                    same.mtime = d.mtime
                    index.put(same)
                    continue
                }
            }
            var e = FileEntry(path: d.path)
            e.isDir = d.isDir
            e.size = d.isDir ? 0 : d.size
            e.mtime = d.isDir ? 0 : d.mtime
            e.hash = hash
            e.stamp = HybridClock.next()
            e.origin = myId
            index.put(e)
            notify(d.path, d.isDir, false)
        }

        for l in index.snapshot() {
            if l.deleted || disk[PathUtil.key(l.path)] != nil { continue }
            if unreadable.contains(where: { PathUtil.isUnder(l.path, $0) }) { continue }
            var t = l
            t.deleted = true
            t.size = 0
            t.stamp = HybridClock.next()
            t.origin = myId
            index.put(t)
            notify(t.path, t.isDir, true)
        }
    }

    private func walk(_ full: String, _ rel: String, _ acc: inout [String: DiskItem], _ unreadable: inout [String]) {
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: full) }
        catch {
            Log.error("scan \(full)", error)
            unreadable.append(rel)
            return
        }
        for raw in names {
            let name = raw.precomposedStringWithCanonicalMapping
            if PathUtil.isIgnored(name) || !PathUtil.isSafeName(name) { continue }
            let fullPath = (full as NSString).appendingPathComponent(raw)
            guard let st = FileStat.of(fullPath), !st.isLink else { continue } // symlinks never sync
            let r = PathUtil.join(rel, name)
            if st.isDir {
                if (name as NSString).pathExtension.lowercased() == "app" { continue } // bundles don't travel well
                acc[PathUtil.key(r)] = DiskItem(path: r, isDir: true, size: 0, mtime: 0)
                walk(fullPath, r, &acc, &unreadable)
            } else if st.isFile {
                acc[PathUtil.key(r)] = DiskItem(path: r, isDir: false, size: st.size, mtime: st.mtime)
            }
        }
    }

    // MARK: - pulling from peers

    private func pull() {
        for p in peers() {
            if !running { return }
            let c = cursors[p.id]
            let sameEpoch = c != nil && c!.epoch == p.epoch
            if sameEpoch && c!.seq >= p.seq { continue }
            let since = sameEpoch ? c!.seq : 0
            do {
                let conn = try connect(p)
                defer { conn.close() }
                try Wire.send(conn, ["t": "index", "since": since, "epoch": sameEpoch ? (c!.epoch ?? "") : ""])
                let h = try Wire.receive(conn)
                let n = Int(h.long("n"))
                let blob = try conn.readExact(Int(h.long("len")))
                let entries = try FileIndex.unpack(blob, count: n)
                for e in entries {
                    HybridClock.observe(e.stamp)
                    consider(e, p.id)
                }
                cursors[p.id] = Cursor(epoch: h.str("epoch"), seq: h.long("seq"))
                if !entries.isEmpty { Log.info("Pulled \(entries.count) entries from \(p.name)") }
            } catch { Log.error("pull from \(p)", error) }
        }
    }

    private func consider(_ e: FileEntry, _ peerId: String) {
        guard PathUtil.isSafe(e.path) else { return }
        let l = index.get(e.path)
        if l != nil && !e.newerThan(l) { return }
        let k = PathUtil.key(e.path)
        if let p = pending[k] {
            if p.entry.sameVersion(e) { p.sources.insert(peerId); return }
            if !e.newerThan(p.entry) { return }
        }
        let p = Pending(e)
        p.sources.insert(peerId)
        pending[k] = p
    }

    // MARK: - applying remote changes

    private func processPending() {
        if pending.isEmpty { report(false, "Up to date", 0); return }
        let now = Date()
        // Deletions deepest-first, then folders shallowest-first, then files.
        func rank(_ e: FileEntry) -> Int { e.deleted ? 0 : e.isDir ? 1 : 2 }
        func depth(_ e: FileEntry) -> Int { e.deleted ? -PathUtil.depth(e.path) : PathUtil.depth(e.path) }
        let batch = pending.values.filter { $0.notBefore <= now }.sorted {
            let a = $0.entry, b = $1.entry
            if rank(a) != rank(b) { return rank(a) < rank(b) }
            if depth(a) != depth(b) { return depth(a) < depth(b) }
            return PathUtil.key(a.path) < PathUtil.key(b.path)
        }
        for p in batch {
            if !running { return }
            var done: Bool
            done = apply(p)
            if done { notify(p.entry.path, p.entry.isDir, p.entry.deleted) }
            if done { pending.removeValue(forKey: PathUtil.key(p.entry.path)) } else {
                p.attempts += 1
                p.notBefore = Date().addingTimeInterval(Double(min(30, 2 * p.attempts)))
            }
            flush(force: false)
        }
        if pending.isEmpty { report(false, "Up to date", 0) }
        else { report(true, "Waiting for \(pending.count) item(s)…", pending.count) }
    }

    private func matchesIndex(_ st: FileStat, _ l: FileEntry?) -> Bool {
        guard let l else { return false }
        return !l.deleted && !l.isDir && st.size == l.size && st.mtime == l.mtime
    }

    private func apply(_ p: Pending) -> Bool {
        let e = p.entry
        let l = index.get(e.path)
        if l != nil && !e.newerThan(l) { return true } // superseded meanwhile
        let full = PathUtil.toFull(root, e.path)
        let fm = FileManager.default
        let st = FileStat.of(full)

        if e.deleted {
            if e.isDir {
                if st?.isDir == true && isEffectivelyEmpty(full) {
                    do { try fm.removeItem(atPath: full) }
                    catch { Log.error("rmdir \(e.path)", error); return false }
                }
                // If it still holds unsynced local files, the next scan re-creates the folder entry.
            } else if let st, st.isFile {
                if matchesIndex(st, l) && !moveToTrash(full, size: st.size) { return false }
                // Otherwise the local copy has unsynced edits: keep it, the next scan re-shares it.
            }
            index.put(e)
            return true
        }

        if e.isDir {
            if st?.isFile == true { Log.info("Name clash (file vs folder), skipping \(e.path)"); return true }
            do { try fm.createDirectory(atPath: full, withIntermediateDirectories: true) }
            catch { Log.error("mkdir \(e.path)", error); return false }
            index.put(e)
            return true
        }

        // ---- file
        if st?.isDir == true { Log.info("Name clash (folder vs file), skipping \(e.path)"); return true }
        if let st, st.isFile {
            if st.size == e.size && FileEntry.fingerprint(path: full) == e.hash {
                // Identical content already here (e.g. same file copied to both machines).
                var same = e
                same.mtime = st.mtime
                index.put(same)
                return true
            }
            if !matchesIndex(st, l) {
                // Local edits not yet indexed: index them first; LWW then decides.
                requestScan()
                return false
            }
        }

        let tmp = (tmpDir as NSString).appendingPathComponent(newId() + ".wifile-part")
        if !takeFromTrash(e, tmp) && !download(p, tmp) { return false }
        if FileEntry.fingerprint(path: tmp) != e.hash {
            Log.error("Fingerprint mismatch for \(e.path), discarding")
            try? fm.removeItem(atPath: tmp)
            return false
        }
        do {
            try fm.createDirectory(atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            if let cur = FileStat.of(full), !moveToTrash(full, size: cur.size) {
                try? fm.removeItem(atPath: tmp)
                return false
            }
            try fm.moveItem(atPath: tmp, toPath: full)
            _ = FileStat.setMTime(full, e.mtime)
        } catch {
            Log.error("place \(e.path)", error)
            try? fm.removeItem(atPath: tmp)
            return false
        }
        guard let placed = FileStat.of(full) else { return false }
        var ne = e
        ne.size = placed.size
        ne.mtime = placed.mtime
        index.put(ne)
        return true
    }

    private func isEffectivelyEmpty(_ dir: String) -> Bool {
        guard let en = FileManager.default.enumerator(atPath: dir) else { return false }
        for case let rel as String in en {
            let full = (dir as NSString).appendingPathComponent(rel)
            if FileStat.of(full)?.isDir == true { continue }
            if !PathUtil.isIgnored((rel as NSString).lastPathComponent) { return false }
        }
        return true
    }

    private func download(_ p: Pending, _ tmp: String) -> Bool {
        let e = p.entry
        let name = (e.path as NSString).lastPathComponent
        for id in p.sources {
            guard let peer = findPeer(id) else { continue }
            do {
                let c = try connect(peer)
                defer { c.close() }
                try Wire.send(c, ["t": "get", "path": e.path, "size": e.size, "hash": Json.opt(e.hash)])
                let h = try Wire.receive(c)
                if !h.bool("ok") {
                    Log.info("\(peer.name) can't serve \(e.path): \(h.str("err") ?? "")")
                    continue
                }
                let len = h.long("len")
                FileManager.default.createFile(atPath: tmp, contents: nil)
                guard let fh = FileHandle(forWritingAtPath: tmp) else { continue }
                defer { try? fh.close() }
                var last = Date.distantPast
                try Wire.copy(from: c, to: fh, count: len) { done in
                    if Date().timeIntervalSince(last) < 0.25 { return }
                    last = Date()
                    let pct = len == 0 ? 100 : Int(done * 100 / len)
                    self.report(true, "Receiving \(name) — \(pct)% of \(PathUtil.formatSize(len)) from \(peer.name)", self.pending.count)
                }
                report(true, "Received \(name)", pending.count)
                return true
            } catch {
                Log.error("download \(e.path) from \(peer)", error)
                try? FileManager.default.removeItem(atPath: tmp)
            }
        }
        return false
    }

    // MARK: - serving peers

    func serveIndex(_ c: TCPConn, _ h: JDict) throws {
        let since = h.str("epoch") == index.epoch ? h.long("since") : 0
        // Read seq before collecting so a concurrent put is re-sent next time rather than lost.
        let seq = index.seq
        let epoch = index.epoch
        let entries = index.since(since)
        let blob = FileIndex.pack(entries)
        try Wire.send(c, ["ok": true, "epoch": epoch, "seq": seq, "n": entries.count, "len": blob.count])
        try c.write(blob)
    }

    func serveFile(_ c: TCPConn, _ h: JDict) throws {
        guard let path = h.str("path"), PathUtil.isSafe(path) else { try Wire.send(c, Wire.error("bad path")); return }
        let size = h.long("size")
        guard let l = index.get(path), !l.deleted, !l.isDir, l.size == size, l.hash == h.str("hash") else {
            try Wire.send(c, Wire.error("changed")); return
        }
        let full = PathUtil.toFull(root, path)
        guard let fh = FileHandle(forReadingAtPath: full) else { try Wire.send(c, Wire.error("can't open file")); return }
        defer { try? fh.close() }
        guard let st = FileStat.of(full), st.size == size, st.mtime == l.mtime else {
            try Wire.send(c, Wire.error("changed")); return
        }
        try Wire.send(c, ["ok": true, "len": size])
        try Wire.copy(from: fh, to: c, count: size)
    }

    // MARK: - trash (move detection + safety net)

    /// Files removed/overwritten by remote changes are parked here for a few minutes, so a remote
    /// move/rename (= delete + create) reuses the local bytes instead of re-downloading, then go
    /// to the macOS Trash.
    private func moveToTrash(_ full: String, size: Int64) -> Bool {
        do {
            let dir = (trashDir as NSString).appendingPathComponent(newId())
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let dest = (dir as NSString).appendingPathComponent((full as NSString).lastPathComponent)
            try FileManager.default.moveItem(atPath: full, toPath: dest)
            trash.append(TrashItem(path: dest, size: size, hash: FileEntry.fingerprint(path: dest), at: Date()))
            return true
        } catch {
            Log.error("trash \(full)", error)
            return false
        }
    }

    private func takeFromTrash(_ e: FileEntry, _ dest: String) -> Bool {
        guard let i = trash.firstIndex(where: { $0.size == e.size && $0.hash == e.hash && FileManager.default.fileExists(atPath: $0.path) })
        else { return false }
        let t = trash[i]
        do {
            try FileManager.default.moveItem(atPath: t.path, toPath: dest)
            trash.remove(at: i)
            try? FileManager.default.removeItem(atPath: (t.path as NSString).deletingLastPathComponent)
            return true
        } catch { return false }
    }

    private func purgeTrash() {
        lastPurge = Date()
        let old = trash.filter { Date().timeIntervalSince($0.at) > SyncEngine.trashKeep }
        trash.removeAll { Date().timeIntervalSince($0.at) > SyncEngine.trashKeep }
        for t in old { recycle((t.path as NSString).deletingLastPathComponent) }
    }

    /// Send a parked item (a folder holding one file) to the Trash; fall back to deleting.
    private func recycle(_ dir: String) {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(atPath: dir)) ?? []
        for name in items {
            let p = (dir as NSString).appendingPathComponent(name)
            do { try fm.trashItem(at: URL(fileURLWithPath: p), resultingItemURL: nil) }
            catch { try? fm.removeItem(atPath: p) }
        }
        try? fm.removeItem(atPath: dir)
    }

    // MARK: -

    private func notify(_ rel: String, _ isDir: Bool, _ removed: Bool) {
        itemChanged?(PathUtil.toFull(root, rel), isDir, removed)
    }

    private func report(_ busy: Bool, _ text: String, _ pending: Int) {
        if text == lastStatus { return }
        lastStatus = text
        currentStatus = SyncStatus(busy: busy, text: text, pending: pending)
        statusChanged?(currentStatus)
    }

    func stop() {
        guard running else { return }
        running = false
        poke()
        if let s = stream {
            FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s)
            stream = nil
        }
        _ = stopped.wait(timeout: .now() + 5)
        index.saveIfDirty()
    }
}
