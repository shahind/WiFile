// End-to-end test: real nodes in one process talking over loopback TCP/UDP.
// Mirrors tests/WiFile.Tests on Windows, plus a byte-level check of the wire formats.
import Foundation
import CryptoKit
@testable import WiFileCore

var failures = 0
Log.toConsole = CommandLine.arguments.contains("-v")
let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("wifile-test-" + String(newId().prefix(6)))
print("Test dir: \(base)")
let fm = FileManager.default

func check(_ name: String, timeout: Double = 20, _ cond: () -> Bool) {
    let start = Date()
    while Date().timeIntervalSince(start) < timeout {
        if cond() { print(String(format: "PASS  %@  (%.1fs)", name, Date().timeIntervalSince(start))); return }
        Thread.sleep(forTimeInterval: 0.2)
    }
    failures += 1
    print("FAIL  \(name)  (timeout \(Int(timeout))s)")
}

func makeNode(_ i: Int, _ udp: [Int], blockedInbound: Bool = false) -> WiFileNode {
    let dir = (base as NSString).appendingPathComponent("node\(i)")
    let cfg = NodeConfig(sharedDir: dir + "/shared", dataDir: dir + "/data", receiveDir: dir + "/received")
    cfg.discoveryPort = udp[i]
    cfg.tcpPort = 0
    cfg.useBroadcast = false
    cfg.extraBeaconTargets = udp.enumerated().filter { $0.offset != i }.map { Endpoint.loopback($0.element) }
    cfg.advertisedPortOverride = blockedInbound ? 1 : 0 // port 1: connection refused, like a firewall
    let n = try! WiFileNode(config: cfg)
    n.rename("Node" + String(UnicodeScalar(UInt8(65 + i))))
    return n
}

func P(_ n: WiFileNode, _ rel: String) -> String { (n.config.sharedDir as NSString).appendingPathComponent(rel) }
func read(_ n: WiFileNode, _ rel: String) -> String? { try? String(contentsOfFile: P(n, rel), encoding: .utf8) }
func write(_ n: WiFileNode, _ rel: String, _ text: String) { try! text.write(toFile: P(n, rel), atomically: false, encoding: .utf8) }
func exists(_ n: WiFileNode, _ rel: String) -> Bool { fm.fileExists(atPath: P(n, rel)) }
func same(_ nodes: [WiFileNode], _ rel: String) -> Bool {
    var hashes = Set<String>()
    for n in nodes {
        guard let d = fm.contents(atPath: P(n, rel)) else { return false }
        hashes.insert(Data(Insecure.MD5.hash(data: d)).base64EncodedString())
    }
    return hashes.count == 1
}

// ---- 0. wire-format compatibility with the .NET implementation
do {
    // BinaryWriter: 7-bit length prefix, little-endian.
    var w = BinWriter()
    w.string(String(repeating: "a", count: 200)); w.int64(1)
    let ok1 = w.data.prefix(2) == Data([0xC8, 0x01]) && w.data.suffix(8) == Data([1, 0, 0, 0, 0, 0, 0, 0])
    var e = FileEntry(path: "Fotos/été.jpg"); e.size = 5; e.mtime = 638_000_000_000_000_000; e.hash = "x"; e.stamp = 7; e.origin = "o"
    let back = try! FileIndex.unpack(FileIndex.pack([e]), count: 1)[0]
    let ok2 = back.path == e.path && back.mtime == e.mtime && back.stamp == 7 && back.origin == "o"
    // Fingerprint of "hello world": MD5(int64 len LE + bytes), base64 without '='.
    let f = base + "-fp.txt"
    try! "hello world".write(toFile: f, atomically: false, encoding: .utf8)
    var md5 = Insecure.MD5(); var l = Int64(11).littleEndian
    withUnsafeBytes(of: &l) { md5.update(bufferPointer: $0) }; md5.update(data: Data("hello world".utf8))
    let expected = Data(md5.finalize()).base64EncodedString().replacingOccurrences(of: "=", with: "")
    let ok3 = FileEntry.fingerprint(path: f) == expected
    try? fm.removeItem(atPath: f)
    // Ticks round-trip through the file system.
    let tf = base + "-t.txt"; fm.createFile(atPath: tf, contents: Data())
    let ok4 = FileStat.setMTime(tf, 638_123_456_789_012_345) && FileStat.of(tf)?.mtime == 638_123_456_789_012_345
    try? fm.removeItem(atPath: tf)
    check("wire formats match .NET", timeout: 0.5) { ok1 && ok2 && ok3 && ok4 }
}

let udp = [47101, 47102, 47103]
var nodes = (0..<3).map { makeNode($0, udp) }
for n in nodes { try! n.start() }
let (a, b, c) = (nodes[0], nodes[1], nodes[2])

check("discovery", timeout: 10) { nodes.allSatisfy { $0.peers.count == 2 } }

// 1. create file + nested folder
write(a, "hello.txt", "hello world")
try! fm.createDirectory(atPath: P(a, "Photos/2024"), withIntermediateDirectories: true)
write(a, "Photos/2024/pic.jpg", "fake jpeg")
check("create propagates") { same(nodes, "hello.txt") && same(nodes, "Photos/2024/pic.jpg") }

// 2. modify on B
Thread.sleep(forTimeInterval: 0.3)
write(b, "hello.txt", "hello from B, edited")
check("edit propagates") { nodes.allSatisfy { read($0, "hello.txt") == "hello from B, edited" } }

// 3. delete on C
try! fm.removeItem(atPath: P(c, "hello.txt"))
check("delete propagates") { nodes.allSatisfy { !exists($0, "hello.txt") } }

// 4. folder rename on A (move = delete + create; bytes reused from trash)
try! fm.moveItem(atPath: P(a, "Photos"), toPath: P(a, "Pictures"))
check("folder move propagates") { nodes.allSatisfy { !exists($0, "Photos") && exists($0, "Pictures/2024/pic.jpg") } }

// 5. large file
var big = Data(count: 60 * 1024 * 1024)
big.withUnsafeMutableBytes { p in
    var x: UInt64 = 88172645463325252
    for i in stride(from: 0, to: p.count, by: 8) {
        x ^= x << 13; x ^= x >> 7; x ^= x << 17
        p.storeBytes(of: x, toByteOffset: i, as: UInt64.self)
    }
}
fm.createFile(atPath: P(b, "big.bin"), contents: big)
let bigStart = Date()
check("60 MB file propagates", timeout: 60) { same(nodes, "big.bin") }
print(String(format: "      (60 MB replicated to 2 peers in %.1fs)", Date().timeIntervalSince(bigStart)))

// 6. empty folder + delete folder tree
try! fm.createDirectory(atPath: P(c, "Empty/Nested"), withIntermediateDirectories: true)
check("empty folders propagate") { nodes.allSatisfy { exists($0, "Empty/Nested") } }
try! fm.removeItem(atPath: P(b, "Pictures"))
check("folder tree delete propagates") { nodes.allSatisfy { !exists($0, "Pictures") } }

// 7. concurrent conflicting edits converge to a single winner
write(a, "conflict.txt", "version A")
write(b, "conflict.txt", "version B")
check("conflict converges", timeout: 30) { same(nodes, "conflict.txt") }
for n in nodes { print("      \(n.name): '\(read(n, "conflict.txt") ?? "")' idx=\(n.sync.index.get("conflict.txt").map { "\($0)" } ?? "-")") }

// 8. chat text + attachment
let rgate = NSLock()
var received: [ChatMessage] = []
b.chat.messageReceived = { m in rgate.lock(); received.append(m); rgate.unlock() }
c.chat.messageReceived = { m in rgate.lock(); received.append(m); rgate.unlock() }
a.chat.sendText("hi all https://example.com", to: nil)
let att = (base as NSString).appendingPathComponent("song.mp3")
fm.createFile(atPath: att, contents: big.prefix(3_000_000))
a.chat.sendFile(att, to: b.id) // direct message to B only
check("chat delivered") {
    rgate.lock(); defer { rgate.unlock() }
    return received.filter { $0.text == "hi all https://example.com" }.count == 2
        && received.filter { $0.fileName == "song.mp3" }.count == 1
        && received.filter { $0.fileName == "song.mp3" }.allSatisfy { FileStat.of($0.localPath ?? "")?.size == 3_000_000 }
}

// 8b. delete for everyone: removed from every recipient's history
var deleted: [String] = []
b.chat.messageDeleted = { id in rgate.lock(); deleted.append("B:" + id); rgate.unlock() }
c.chat.messageDeleted = { id in rgate.lock(); deleted.append("C:" + id); rgate.unlock() }
let oops = a.chat.sendText("sent by mistake", to: nil)
check("message to delete delivered") { rgate.lock(); defer { rgate.unlock() }; return received.filter { $0.id == oops.id }.count == 2 }
do {
    // Someone other than the sender cannot delete it.
    let conn = try! TCPConn.connect(.loopback(b.serverPort))
    try! Wire.send(conn, ["t": "chatdel", "id": oops.id, "from": c.id])
    let r = try! Wire.receive(conn)
    conn.close()
    check("non-sender cannot delete", timeout: 1) { !r.bool("removed") }
}
a.chat.delete(oops, everyone: true)
check("delete for everyone") {
    rgate.lock(); let d = deleted; rgate.unlock()
    return d.contains("B:" + oops.id) && d.contains("C:" + oops.id)
        && b.chat.loadHistory().allSatisfy { $0.id != oops.id } && c.chat.loadHistory().allSatisfy { $0.id != oops.id }
        && a.chat.loadHistory().allSatisfy { $0.id != oops.id }
}

// 9. offline changes: stop C, change things on A, restart C
c.stop()
Thread.sleep(forTimeInterval: 0.5)
try! fm.removeItem(atPath: P(a, "big.bin"))
write(a, "while-offline.txt", "you missed me")
let c2 = makeNode(2, udp)
try! c2.start()
nodes[2] = c2
check("offline node catches up", timeout: 30) { !exists(c2, "big.bin") && read(c2, "while-offline.txt") == "you missed me" }

// 10. file created on restarted node while others keep running
write(c2, "from-c.txt", "back online")
check("restarted node shares again") { same(nodes, "from-c.txt") }

// 11. a firewalled machine (nobody can connect to it) still syncs and chats via reverse connections
let d = makeNode(3, udp + [47104], blockedInbound: true)
for n in nodes { n.discovery.addTarget(.loopback(47104)) }
try! d.start()
let all = nodes + [d]
check("firewalled node receives existing files", timeout: 30) { same(all, "from-c.txt") && same(all, "while-offline.txt") }
write(d, "from-firewalled.txt", "made behind a firewall")
check("others pull files from firewalled node", timeout: 30) { same(all, "from-firewalled.txt") }
var gotByD = 0
d.chat.messageReceived = { _ in rgate.lock(); gotByD += 1; rgate.unlock() }
let toD = a.chat.sendText("can you hear me?", to: d.id)
check("chat reaches firewalled node", timeout: 30) { rgate.lock(); defer { rgate.unlock() }; return gotByD == 1 && toD.status == "Delivered" }
d.stop()

for n in nodes { n.stop() }

// 12. interoperability with the C# engine (the code the Windows and Linux apps run).
// Set WIFILE_INTEROP to a command that starts it, e.g. "dotnet src/WiFile.Linux/bin/Release/net10.0/WiFile.dll".
if let cmd = ProcessInfo.processInfo.environment["WIFILE_INTEROP"] {
    let dir = (base as NSString).appendingPathComponent("dotnet")
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/sh")
    proc.arguments = ["-c", "exec \(cmd) --headless --profile interop --shared \(dir)/shared --data \(dir)/data --downloads \(dir)/received"
                      + " --udp 47202 --tcp 0 --no-broadcast --peer 127.0.0.1:47201 --name DotNet --echo"]
    proc.standardOutput = FileHandle(forWritingAtPath: "/dev/null")
    try! proc.run()
    let e = makeNode(0, [47201, 47202])
    try! e.start()
    let shared = dir + "/shared"
    check("C# node discovered", timeout: 20) { e.peers.contains { $0.name == "DotNet" } }
    write(e, "from-swift.txt", "hello from the Mac")
    check("Mac -> C# file") { (try? String(contentsOfFile: shared + "/from-swift.txt", encoding: .utf8)) == "hello from the Mac" }
    try! fm.createDirectory(atPath: shared + "/Ünïcödé folder", withIntermediateDirectories: true)
    try! "hello from C#".write(toFile: shared + "/Ünïcödé folder/from-dotnet.txt", atomically: false, encoding: .utf8)
    check("C# -> Mac file") { read(e, "Ünïcödé folder/from-dotnet.txt") == "hello from C#" }
    fm.createFile(atPath: P(e, "big.bin"), contents: big.prefix(20_000_000))
    check("Mac -> C# 20 MB file", timeout: 30) { fm.contents(atPath: shared + "/big.bin") == big.prefix(20_000_000) }
    try! fm.removeItem(atPath: shared + "/from-swift.txt")
    check("C# delete reaches Mac") { !exists(e, "from-swift.txt") }
    var echoes: [String] = []
    e.chat.messageReceived = { m in rgate.lock(); echoes.append(m.text ?? ""); rgate.unlock() }
    let dotnetId = e.peers.first { $0.name == "DotNet" }?.id
    let hi = e.chat.sendText("ping ✓", to: dotnetId)
    check("chat both ways with C#") { rgate.lock(); defer { rgate.unlock() }; return echoes.contains("echo: ping ✓") && hi.status == "Delivered" }
    let song = e.chat.sendFile(att, to: dotnetId)
    check("chat file Mac -> C#", timeout: 30) {
        FileStat.of(dir + "/received/song.mp3")?.size == 3_000_000 && song.status == "Delivered"
    }
    if song.status != "Delivered" { print("      status: \(song.status ?? "-")") }
    e.stop()
    proc.terminate()
    proc.waitUntilExit()
}

print(failures == 0 ? "\nALL TESTS PASSED" : "\n\(failures) TEST(S) FAILED")
try? fm.removeItem(atPath: base)
exit(failures == 0 ? 0 : 1)
