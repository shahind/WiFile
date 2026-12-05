import Foundation
import Darwin

public enum WireError: Error, CustomStringConvertible {
    case closed
    case timeout(String)
    case sys(String, Int32)
    case protocolError(String)
    case remote(String)

    public var description: String {
        switch self {
        case .closed: return "Connection closed"
        case .timeout(let s): return "Timeout: \(s)"
        case .sys(let op, let e): return "\(op): \(String(cString: strerror(e)))"
        case .protocolError(let s): return s
        case .remote(let s): return s
        }
    }
}

/// An IPv4 address + port.
public struct Endpoint: Hashable, CustomStringConvertible {
    public var ip: UInt32   // host byte order
    public var port: UInt16

    public init(ip: UInt32, port: UInt16) { self.ip = ip; self.port = port }

    public static let loopbackIP: UInt32 = 0x7F00_0001
    public static let broadcastIP: UInt32 = 0xFFFF_FFFF
    public static func loopback(_ port: Int) -> Endpoint { Endpoint(ip: loopbackIP, port: UInt16(port)) }

    init(_ sa: sockaddr_in) {
        ip = UInt32(bigEndian: sa.sin_addr.s_addr)
        port = UInt16(bigEndian: sa.sin_port)
    }

    var sockaddr: sockaddr_in {
        var sa = sockaddr_in()
        sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sa.sin_family = sa_family_t(AF_INET)
        sa.sin_port = port.bigEndian
        sa.sin_addr.s_addr = ip.bigEndian
        return sa
    }

    public var address: String { "\(ip >> 24).\((ip >> 16) & 255).\((ip >> 8) & 255).\(ip & 255)" }
    public var description: String { "\(address):\(port)" }
}

private func withSockaddr<T>(_ ep: Endpoint, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
    var sa = ep.sockaddr
    return withUnsafePointer(to: &sa) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
}

private func setOpt(_ fd: Int32, _ level: Int32, _ name: Int32, _ value: Int32) {
    var v = value
    setsockopt(fd, level, name, &v, socklen_t(MemoryLayout<Int32>.size))
}

private func setTimeout(_ fd: Int32, _ name: Int32, ms: Int) {
    var tv = timeval(tv_sec: ms / 1000, tv_usec: Int32((ms % 1000) * 1000))
    setsockopt(fd, SOL_SOCKET, name, &tv, socklen_t(MemoryLayout<timeval>.size))
}

/// A blocking TCP connection. One request/response per connection, as on Windows.
public final class TCPConn {
    public let fd: Int32
    public let remote: Endpoint?
    private var closed = false
    private let gate = NSLock()

    init(fd: Int32, remote: Endpoint?) {
        self.fd = fd
        self.remote = remote
        setOpt(fd, SOL_SOCKET, SO_NOSIGPIPE, 1)
        setOpt(fd, IPPROTO_TCP, TCP_NODELAY, 1)
        setOpt(fd, SOL_SOCKET, SO_RCVBUF, 1 << 20)
        setOpt(fd, SOL_SOCKET, SO_SNDBUF, 1 << 20)
        setTimeout(fd, SO_RCVTIMEO, ms: 30_000)
        setTimeout(fd, SO_SNDTIMEO, ms: 30_000)
    }

    deinit { close() }

    public func close() {
        gate.lock(); defer { gate.unlock() }
        if closed { return }
        closed = true
        Darwin.close(fd)
    }

    public static func connect(_ ep: Endpoint, timeoutMs: Int = 4000) throws -> TCPConn {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        if fd < 0 { throw WireError.sys("socket", errno) }
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let r = withSockaddr(ep) { Darwin.connect(fd, $0, $1) }
        if r != 0 {
            if errno != EINPROGRESS { let e = errno; Darwin.close(fd); throw WireError.sys("connect to \(ep)", e) }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let n = poll(&pfd, 1, Int32(timeoutMs))
            if n == 0 { Darwin.close(fd); throw WireError.timeout("connect to \(ep)") }
            if n < 0 { let e = errno; Darwin.close(fd); throw WireError.sys("connect to \(ep)", e) }
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
            if err != 0 { Darwin.close(fd); throw WireError.sys("connect to \(ep)", err) }
        }
        _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        return TCPConn(fd: fd, remote: ep)
    }

    /// Reads up to `count` bytes into `buf`; returns 0 on EOF.
    public func read(into buf: UnsafeMutableRawPointer, count: Int) throws -> Int {
        while true {
            let n = Darwin.recv(fd, buf, count, 0)
            if n >= 0 { return n }
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK { throw WireError.timeout("receive") }
            throw WireError.sys("recv", errno)
        }
    }

    public func readExact(_ count: Int) throws -> Data {
        var data = Data(count: count)
        var off = 0
        try data.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) in
            while off < count {
                let n = try read(into: p.baseAddress! + off, count: count - off)
                if n == 0 { throw WireError.closed }
                off += n
            }
        }
        return data
    }

    public func write(_ buf: UnsafeRawPointer, count: Int) throws {
        var off = 0
        while off < count {
            let n = Darwin.send(fd, buf + off, count - off, 0)
            if n < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { throw WireError.timeout("send") }
                throw WireError.sys("send", errno)
            }
            off += n
        }
    }

    public func write(_ data: Data) throws {
        try data.withUnsafeBytes { p in
            if let base = p.baseAddress { try write(base, count: p.count) }
        }
    }
}

/// Blocking TCP listener on all IPv4 interfaces.
public final class TCPListener {
    let fd: Int32
    public let port: Int

    public init(port: Int) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        if fd < 0 { throw WireError.sys("socket", errno) }
        setOpt(fd, SOL_SOCKET, SO_REUSEADDR, 1)
        let r = withSockaddr(Endpoint(ip: 0, port: UInt16(port))) { bind(fd, $0, $1) }
        if r != 0 { let e = errno; Darwin.close(fd); throw WireError.sys("bind TCP \(port)", e) }
        if listen(fd, 64) != 0 { let e = errno; Darwin.close(fd); throw WireError.sys("listen", e) }
        var sa = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &sa) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        self.fd = fd
        self.port = Int(UInt16(bigEndian: sa.sin_port))
    }

    public func accept() throws -> TCPConn {
        while true {
            var sa = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let c = withUnsafeMutablePointer(to: &sa) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(fd, $0, &len) }
            }
            if c >= 0 { return TCPConn(fd: c, remote: Endpoint(sa)) }
            if errno == EINTR || errno == ECONNABORTED { continue }
            throw WireError.sys("accept", errno)
        }
    }

    public func close() {
        shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
    }
}

/// UDP socket bound to a port, able to broadcast.
public final class UDPSocket {
    let fd: Int32

    public init(port: Int) throws {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        if fd < 0 { throw WireError.sys("socket", errno) }
        setOpt(fd, SOL_SOCKET, SO_REUSEADDR, 1)
        setOpt(fd, SOL_SOCKET, SO_REUSEPORT, 1)
        setOpt(fd, SOL_SOCKET, SO_BROADCAST, 1)
        let r = withSockaddr(Endpoint(ip: 0, port: UInt16(port))) { bind(fd, $0, $1) }
        if r != 0 { let e = errno; Darwin.close(fd); throw WireError.sys("bind UDP \(port)", e) }
        self.fd = fd
    }

    public func send(_ data: Data, to ep: Endpoint) {
        data.withUnsafeBytes { p in
            _ = withSockaddr(ep) { sendto(fd, p.baseAddress, p.count, 0, $0, $1) }
        }
    }

    /// Blocks until a datagram arrives. Throws when the socket is closed.
    public func receive() throws -> (Data, Endpoint) {
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            var sa = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &sa) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &len) }
            }
            if n >= 0 { return (Data(buf[0..<n]), Endpoint(sa)) }
            if errno == EINTR || errno == ECONNREFUSED { continue }
            throw WireError.sys("recvfrom", errno)
        }
    }

    public func close() {
        shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
    }
}

/// Subnet broadcast addresses of every IPv4 interface that is up (not loopback).
func subnetBroadcasts() -> [UInt32] {
    var result: [UInt32] = []
    var ifap: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifap) == 0, let first = ifap else { return result }
    defer { freeifaddrs(ifap) }
    var p: UnsafeMutablePointer<ifaddrs>? = first
    while let cur = p {
        defer { p = cur.pointee.ifa_next }
        let flags = Int32(cur.pointee.ifa_flags)
        guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
              let addr = cur.pointee.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET),
              let mask = cur.pointee.ifa_netmask else { continue }
        let a = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
        let m = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
        if m == 0 { continue }
        let b = a | ~m
        if !result.contains(b) { result.append(b) }
    }
    return result
}
