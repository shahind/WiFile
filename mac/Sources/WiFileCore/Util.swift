import Foundation

/// Tiny rolling file logger.
public enum Log {
    private static let gate = NSLock()
    private static var file: String?
    public static var toConsole = false
    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    public static func initialize(dir: String) {
        let f = (dir as NSString).appendingPathComponent("wifile.log")
        gate.lock(); file = f; gate.unlock()
        if let size = (try? FileManager.default.attributesOfItem(atPath: f))?[.size] as? Int, size > 2_000_000 {
            try? FileManager.default.removeItem(atPath: f + ".old")
            try? FileManager.default.moveItem(atPath: f, toPath: f + ".old")
        }
    }

    public static func info(_ msg: String) { write("INFO", msg) }
    public static func error(_ msg: String, _ err: Error? = nil) {
        write("ERR ", err == nil ? msg : "\(msg): \(err!)")
    }

    private static func write(_ level: String, _ msg: String) {
        gate.lock(); defer { gate.unlock() }
        let line = "\(fmt.string(from: Date())) \(level) \(msg)\n"
        if toConsole { FileHandle.standardError.write(line.data(using: .utf8)!) }
        guard let file else { return }
        if let h = FileHandle(forWritingAtPath: file) {
            h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
        } else {
            try? line.write(toFile: file, atomically: false, encoding: .utf8)
        }
    }
}

public typealias JDict = [String: Any]

/// JSON helpers matching the loose typing of the Windows side (JavaScriptSerializer + Convert.*).
public enum Json {
    public static func serialize(_ d: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: d, options: [.fragmentsAllowed])) ?? Data("{}".utf8)
    }

    public static func parse(_ data: Data) throws -> JDict {
        guard let d = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? JDict else {
            throw WireError.protocolError("JSON is not an object")
        }
        return d
    }

    /// Optional string value as JSON (nil -> null).
    public static func opt(_ s: String?) -> Any { s ?? NSNull() }
}

public extension Dictionary where Key == String, Value == Any {
    func str(_ key: String) -> String? {
        switch self[key] {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        default: return nil
        }
    }

    func long(_ key: String, _ def: Int64 = 0) -> Int64 {
        switch self[key] {
        case let n as NSNumber: return n.int64Value
        case let s as String: return Int64(s) ?? Int64(Double(s) ?? Double(def))
        default: return def
        }
    }

    func bool(_ key: String) -> Bool {
        guard let n = self[key] as? NSNumber else { return false }
        return CFGetTypeID(n) == CFBooleanGetTypeID() && n.boolValue
    }

    func dict(_ key: String) -> JDict? { self[key] as? JDict }
}

/// Hybrid logical clock: wall-clock milliseconds that never go backwards and always move
/// past any timestamp seen from a peer, so "newer" is well defined.
public enum HybridClock {
    private static let gate = NSLock()
    private static var last: Int64 = 0

    static var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    public static func next() -> Int64 {
        gate.lock(); defer { gate.unlock() }
        last = max(now, last + 1)
        return last
    }

    public static func observe(_ stamp: Int64) {
        gate.lock(); defer { gate.unlock() }
        // Ignore absurd future stamps (> 1 day ahead) from a peer with a broken clock.
        if stamp > last && stamp < now + 86_400_000 { last = stamp }
    }
}

/// .NET DateTime ticks (100 ns since 0001-01-01 UTC): the timestamp unit used in the index.
public enum Ticks {
    static let unixEpoch: Int64 = 621_355_968_000_000_000

    public static func of(_ ts: timespec) -> Int64 {
        Int64(ts.tv_sec) * 10_000_000 + Int64(ts.tv_nsec) / 100 + unixEpoch
    }

    public static func toTimespec(_ ticks: Int64) -> timespec {
        let rel = ticks - unixEpoch
        var sec = rel / 10_000_000
        var rem = rel % 10_000_000
        if rem < 0 { rem += 10_000_000; sec -= 1 }
        return timespec(tv_sec: Int(sec), tv_nsec: Int(rem * 100))
    }

    public static var now: Int64 {
        var ts = timespec(); clock_gettime(CLOCK_REALTIME, &ts)
        return of(ts)
    }

    public static func fromSeconds(_ s: Double) -> Int64 { Int64(s * 10_000_000) }
}

/// Minimal stat(2) wrapper: size and modification time in ticks.
public struct FileStat {
    public let isDir: Bool
    public let isFile: Bool
    public let isLink: Bool
    public let size: Int64
    public let mtime: Int64

    public static func of(_ path: String) -> FileStat? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        let fmt = st.st_mode & S_IFMT
        return FileStat(isDir: fmt == S_IFDIR, isFile: fmt == S_IFREG, isLink: fmt == S_IFLNK,
                        size: Int64(st.st_size), mtime: Ticks.of(st.st_mtimespec))
    }

    public static func setMTime(_ path: String, _ ticks: Int64) -> Bool {
        let ts = Ticks.toTimespec(ticks)
        var times = [ts, ts]
        return utimensat(AT_FDCWD, path, &times, 0) == 0
    }
}

public enum PathUtil {
    /// Windows' invalid file-name characters: names must be valid on every PC in the network.
    static let invalid: Set<Character> = {
        var s: Set<Character> = ["\"", "<", ">", "|", ":", "*", "?", "\\", "/"]
        for i in 0..<32 { s.insert(Character(UnicodeScalar(UInt8(i)))) }
        return s
    }()

    static let ignoredNames: Set<String> = [
        "desktop.ini", "thumbs.db", "ehthumbs.db", ".ds_store", "$recycle.bin", "system volume information",
        ".localized", "icon\r",
    ]

    /// Case-insensitive key, like StringComparer.OrdinalIgnoreCase on Windows.
    public static func key(_ rel: String) -> String { rel.lowercased() }

    /// Relative paths always use '/' on the wire and in the index.
    public static func join(_ parent: String, _ name: String) -> String { parent.isEmpty ? name : parent + "/" + name }

    public static func isSafeName(_ seg: String) -> Bool {
        if seg.isEmpty || seg == "." || seg == ".." { return false }
        if seg.contains(where: { invalid.contains($0) }) { return false }
        if seg.hasSuffix(" ") || seg.hasSuffix(".") { return false }
        return true
    }

    public static func isSafe(_ rel: String?) -> Bool {
        guard let rel, !rel.isEmpty, rel.count <= 1024 else { return false }
        return rel.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { isSafeName(String($0)) }
    }

    public static func toFull(_ root: String, _ rel: String) -> String { (root as NSString).appendingPathComponent(rel) }

    public static func depth(_ rel: String) -> Int { rel.filter { $0 == "/" }.count }

    public static func parent(_ rel: String) -> String {
        guard let i = rel.lastIndex(of: "/") else { return "" }
        return String(rel[..<i])
    }

    public static func isUnder(_ rel: String, _ dir: String) -> Bool {
        let r = key(rel), d = key(dir)
        return r.count > d.count && r.hasPrefix(d + "/")
    }

    /// Editor lock files, OS metadata and our own partial downloads never sync.
    public static func isIgnored(_ name: String) -> Bool {
        let lower = name.lowercased()
        if ignoredNames.contains(lower) { return true }
        if name.hasPrefix("~$") || name.hasPrefix(".~lock") || name.hasPrefix("._") { return true }
        if name.hasPrefix("~") && lower.hasSuffix(".tmp") { return true }
        if lower.hasSuffix(".wifile-part") { return true }
        return false
    }

    public static func safeFileName(_ name: String?) -> String {
        var n = ((name ?? "").replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
        n = String(n.map { invalid.contains($0) ? "_" : $0 })
        n = n.trimmingCharacters(in: .whitespaces)
        while n.hasSuffix(".") { n.removeLast() }
        return n.isEmpty ? "file" : n
    }

    /// "photo.jpg" -> "photo (1).jpg" if taken.
    public static func uniquePath(_ dir: String, _ name: String) -> String {
        let fm = FileManager.default
        var path = (dir as NSString).appendingPathComponent(name)
        if !fm.fileExists(atPath: path) { return path }
        let stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var i = 1
        while true {
            let n = ext.isEmpty ? "\(stem) (\(i))" : "\(stem) (\(i)).\(ext)"
            path = (dir as NSString).appendingPathComponent(n)
            if !fm.fileExists(atPath: path) { return path }
            i += 1
        }
    }

    public static func formatSize(_ bytes: Int64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var v = Double(bytes); var u = 0
        while v >= 1024 && u < units.count - 1 { v /= 1024; u += 1 }
        if u == 0 { return "\(bytes) B" }
        let s = String(format: "%.1f", v)
        return (s.hasSuffix(".0") ? String(s.dropLast(2)) : s) + " " + units[u]
    }
}

public func newId() -> String { UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }
