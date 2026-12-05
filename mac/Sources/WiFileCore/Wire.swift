import Foundation

/// Peer-to-peer TCP framing. Every message is: int32 (little-endian) length + UTF-8 JSON header,
/// optionally followed by exactly header["len"] raw bytes (file content, index blob).
public enum Wire {
    static let maxHeader = 16 * 1024 * 1024
    static let bufferSize = 256 * 1024

    public static func send(_ c: TCPConn, _ header: JDict) throws {
        let body = Json.serialize(header)
        var frame = Data(capacity: 4 + body.count)
        var len = UInt32(body.count).littleEndian
        withUnsafeBytes(of: &len) { frame.append(contentsOf: $0) }
        frame.append(body)
        try c.write(frame)
    }

    public static func receive(_ c: TCPConn) throws -> JDict {
        let lenData = try c.readExact(4)
        let len = Int(Int32(littleEndian: lenData.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }))
        if len <= 0 || len > maxHeader { throw WireError.protocolError("Invalid frame length \(len)") }
        return try Json.parse(try c.readExact(len))
    }

    /// Copies exactly `count` bytes from the connection into a file handle.
    public static func copy(from c: TCPConn, to fh: FileHandle, count: Int64, progress: ((Int64) -> Void)? = nil) throws {
        let buf = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 16)
        defer { buf.deallocate() }
        var done: Int64 = 0
        while done < count {
            let n = try c.read(into: buf, count: Int(min(Int64(bufferSize), count - done)))
            if n == 0 { throw WireError.protocolError("Connection closed during transfer") }
            fh.write(Data(bytesNoCopy: buf, count: n, deallocator: .none))
            done += Int64(n)
            progress?(done)
        }
    }

    /// Copies exactly `count` bytes from a file handle to the connection.
    public static func copy(from fh: FileHandle, to c: TCPConn, count: Int64) throws {
        var done: Int64 = 0
        while done < count {
            let chunk = try fh.read(upToCount: Int(min(Int64(bufferSize), count - done))) ?? Data()
            if chunk.isEmpty { throw WireError.protocolError("File shrank during transfer") }
            try c.write(chunk)
            done += Int64(chunk.count)
        }
    }

    public static func error(_ msg: String) -> JDict { ["ok": false, "err": msg] }
}

/// .NET BinaryWriter-compatible encoder (little-endian, 7-bit length-prefixed UTF-8 strings).
struct BinWriter {
    var data = Data()

    mutating func int32(_ v: Int32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
    mutating func int64(_ v: Int64) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
    mutating func byte(_ v: UInt8) { data.append(v) }
    mutating func string(_ s: String) {
        let bytes = Array(s.utf8)
        var n = UInt32(bytes.count)
        while n >= 0x80 { data.append(UInt8(n & 0x7F) | 0x80); n >>= 7 }
        data.append(UInt8(n))
        data.append(contentsOf: bytes)
    }
}

/// .NET BinaryReader-compatible decoder.
struct BinReader {
    let data: Data
    var pos: Int

    init(_ data: Data) { self.data = data; pos = data.startIndex }

    mutating func take(_ n: Int) throws -> Data {
        guard n >= 0, pos + n <= data.endIndex else { throw WireError.protocolError("Truncated data") }
        defer { pos += n }
        return data[pos..<pos + n]
    }

    mutating func byte() throws -> UInt8 { try take(1).first! }
    mutating func int32() throws -> Int32 { Int32(littleEndian: try take(4).withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }) }
    mutating func int64() throws -> Int64 { Int64(littleEndian: try take(8).withUnsafeBytes { $0.loadUnaligned(as: Int64.self) }) }
    mutating func string() throws -> String {
        var n = 0, shift = 0
        while true {
            let b = try byte()
            n |= Int(b & 0x7F) << shift
            if b & 0x80 == 0 { break }
            shift += 7
            if shift > 28 { throw WireError.protocolError("Bad string length") }
        }
        return String(decoding: try take(n), as: UTF8.self)
    }
}
