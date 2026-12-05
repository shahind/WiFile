import Foundation
import CryptoKit

/// One versioned item of the shared folder. Deleted items are kept as tombstones so a deletion
/// propagates instead of the file being "re-shared" by a peer that still has it.
public struct FileEntry: CustomStringConvertible {
    public var path: String     // relative, '/' separated
    public var isDir = false
    public var deleted = false
    public var size: Int64 = 0
    public var mtime: Int64 = 0  // UTC .NET ticks of last write
    public var hash: String?     // content fingerprint (files only)
    public var stamp: Int64 = 0  // hybrid clock of the change
    public var origin: String?   // device id that made the change
    public var seq: Int64 = 0    // local sequence number (for delta sync), not replicated

    public init(path: String) { self.path = path }

    /// Total order used for last-writer-wins (ordinal string compare, as on Windows).
    public func newerThan(_ o: FileEntry?) -> Bool {
        guard let o else { return true }
        if stamp != o.stamp { return stamp > o.stamp }
        return Array((o.origin ?? "").utf16).lexicographicallyPrecedes(Array((origin ?? "").utf16))
    }

    public func sameVersion(_ o: FileEntry?) -> Bool { o != nil && stamp == o!.stamp && origin == o!.origin }

    func write(_ w: inout BinWriter) {
        w.string(path)
        w.byte((isDir ? 1 : 0) | (deleted ? 2 : 0))
        w.int64(size)
        w.int64(mtime)
        w.string(hash ?? "")
        w.int64(stamp)
        w.string(origin ?? "")
        w.int64(seq)
    }

    static func read(_ r: inout BinReader) throws -> FileEntry {
        var e = FileEntry(path: try r.string())
        let f = try r.byte()
        e.isDir = f & 1 != 0
        e.deleted = f & 2 != 0
        e.size = try r.int64()
        e.mtime = try r.int64()
        let h = try r.string()
        e.hash = h       // Windows writes "" for folders and reads it back as ""
        e.stamp = try r.int64()
        e.origin = try r.string()
        e.seq = try r.int64()
        return e
    }

    /// Fast fingerprint: MD5 over size + first 64 KB + last 64 KB, base64 without padding.
    /// Identical to the Windows implementation, so both sides agree on content identity.
    public static func fingerprint(_ fh: FileHandle) throws -> String {
        let chunk: UInt64 = 64 * 1024
        let len = try fh.seekToEnd()
        var md5 = Insecure.MD5()
        var l = Int64(len).littleEndian
        withUnsafeBytes(of: &l) { md5.update(bufferPointer: $0) }
        try fh.seek(toOffset: 0)
        md5.update(data: try readFull(fh, Int(min(chunk, len))))
        if len > chunk {
            let start = max(chunk, len - chunk)
            try fh.seek(toOffset: start)
            md5.update(data: try readFull(fh, Int(len - start)))
        }
        var s = Data(md5.finalize()).base64EncodedString()
        while s.hasSuffix("=") { s.removeLast() }
        return s
    }

    public static func fingerprint(path: String) -> String? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        return try? fingerprint(fh)
    }

    static func readFull(_ fh: FileHandle, _ count: Int) throws -> Data {
        var out = Data()
        while out.count < count {
            guard let d = try fh.read(upToCount: count - out.count), !d.isEmpty else { break }
            out.append(d)
        }
        return out
    }

    public var description: String {
        "\(deleted ? "DEL " : "")\(isDir ? "dir " : "")\(path) (\(size)b @\(stamp) by \(origin ?? ""))"
    }
}

/// Thread-safe index of the shared folder with a monotonically increasing sequence number.
/// Keys are case-insensitive, matching Windows (and the default macOS file system).
public final class FileIndex {
    static let magic: Int32 = 0x3249_4657 // "WFI2"
    private var map: [String: FileEntry] = [:]
    private let gate = NSLock()
    private let file: String
    private var dirty = false
    private var _seq: Int64 = 0
    private var _epoch = newId()

    /// Identifies this index incarnation; peers restart delta sync when it changes.
    public var epoch: String { gate.lock(); defer { gate.unlock() }; return _epoch }
    public var seq: Int64 { gate.lock(); defer { gate.unlock() }; return _seq }

    public init(file: String) { self.file = file }

    public func get(_ path: String) -> FileEntry? {
        gate.lock(); defer { gate.unlock() }
        return map[PathUtil.key(path)]
    }

    public func put(_ entry: FileEntry) {
        gate.lock(); defer { gate.unlock() }
        var e = entry
        _seq += 1
        e.seq = _seq
        map[PathUtil.key(e.path)] = e
        dirty = true
    }

    public func snapshot() -> [FileEntry] {
        gate.lock(); defer { gate.unlock() }
        return Array(map.values)
    }

    public func since(_ seq: Int64) -> [FileEntry] {
        gate.lock(); defer { gate.unlock() }
        return map.values.filter { $0.seq > seq }
    }

    /// Forget everything (used when the shared folder vanished) so peers re-send all files.
    public func reset() {
        gate.lock(); defer { gate.unlock() }
        map.removeAll()
        _seq = 0
        _epoch = newId()
        dirty = true
    }

    public func load() {
        guard let data = FileManager.default.contents(atPath: file) else { return }
        do {
            var r = BinReader(data)
            guard try r.int32() == FileIndex.magic else { throw WireError.protocolError("bad magic") }
            let epoch = try r.string()
            let seq = try r.int64()
            let n = Int(try r.int32())
            var m: [String: FileEntry] = [:]
            for _ in 0..<n {
                let e = try FileEntry.read(&r)
                m[PathUtil.key(e.path)] = e
            }
            gate.lock()
            map = m; _epoch = epoch; _seq = seq
            gate.unlock()
            Log.info("Index loaded: \(m.count) entries, seq \(seq)")
        } catch {
            Log.error("Index load failed, starting fresh", error)
            reset()
        }
    }

    public func saveIfDirty() {
        gate.lock()
        if !dirty { gate.unlock(); return }
        dirty = false
        let entries = Array(map.values), epoch = _epoch, seq = _seq
        gate.unlock()
        var w = BinWriter()
        w.int32(FileIndex.magic)
        w.string(epoch)
        w.int64(seq)
        w.int32(Int32(entries.count))
        for e in entries { e.write(&w) }
        do {
            try w.data.write(to: URL(fileURLWithPath: file), options: .atomic)
        } catch {
            Log.error("Index save failed", error)
            gate.lock(); dirty = true; gate.unlock()
        }
    }

    static func pack(_ entries: [FileEntry]) -> Data {
        var w = BinWriter()
        for e in entries { e.write(&w) }
        return w.data
    }

    static func unpack(_ data: Data, count: Int) throws -> [FileEntry] {
        var r = BinReader(data)
        var list: [FileEntry] = []
        list.reserveCapacity(count)
        for _ in 0..<count { list.append(try FileEntry.read(&r)) }
        return list
    }
}
