import Foundation
import Network

public final class Peer: CustomStringConvertible {
    public let id: String
    public internal(set) var name = "Unknown"
    public internal(set) var address: UInt32 = 0
    public internal(set) var port = 0
    public internal(set) var epoch: String?
    public internal(set) var seq: Int64 = 0
    var lastSeen = Date.distantPast
    public internal(set) var udpEndpoint: Endpoint?
    public internal(set) var supportsReverse = false   // protocol v2+
    var useReverse = false                              // direct TCP to this peer is blocked
    var reverseSince = Date.distantPast

    init(id: String) { self.id = id }

    public var endpoint: Endpoint { Endpoint(ip: address, port: UInt16(clamping: port)) }
    public var description: String { "\(name) (\(Endpoint(ip: address, port: UInt16(clamping: port))))" }
}

/// Zero-config discovery: every node broadcasts a small UDP beacon every 2 s on each network
/// interface. A beacon carries the node's TCP port and index version so peers know when to pull
/// changes. Peers silent for 8 s are considered gone.
public final class Discovery {
    static let magic = "WIFILE1"
    static let reverseMagic = "WIFILEREV"
    static let peerTimeout: TimeInterval = 8

    let cfg: NodeConfig
    let myId: String
    let beacon: () -> JDict
    private var peers: [String: Peer] = [:]
    private let gate = NSLock()
    private var udp: UDPSocket?
    private var timer: DispatchSourceTimer?
    private var running = false
    private var targets: [Endpoint] = []
    private var targetsAt = Date.distantPast
    private var pathMonitor: NWPathMonitor?
    private let queue = DispatchQueue(label: "WiFile.Discovery")

    /// Peer list or names changed.
    public var peersChanged: (() -> Void)?
    /// A peer is new or advertised a new index version.
    public var peerUpdated: ((Peer) -> Void)?
    /// A peer can't connect to us and asks us to dial it: (peerId, from, token, tcpPort).
    public var reverseRequested: ((String?, Endpoint, String?, Int) -> Void)?

    init(cfg: NodeConfig, myId: String, beacon: @escaping () -> JDict) {
        self.cfg = cfg
        self.myId = myId
        self.beacon = beacon
    }

    public var allPeers: [Peer] {
        gate.lock(); defer { gate.unlock() }
        return peers.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    public func find(_ id: String?) -> Peer? {
        guard let id else { return nil }
        gate.lock(); defer { gate.unlock() }
        return peers[id]
    }

    func start() throws {
        udp = try UDPSocket(port: cfg.discoveryPort)
        running = true
        let t = Thread { [weak self] in self?.receiveLoop() }
        t.name = "WiFile-Discovery"
        t.start()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 2.0)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
        let mon = NWPathMonitor()
        mon.pathUpdateHandler = { [weak self] _ in
            guard let self else { return }
            self.gate.lock(); self.targetsAt = .distantPast; self.gate.unlock()
            self.announce()
        }
        mon.start(queue: queue)
        pathMonitor = mon
    }

    /// Send a beacon right now (e.g. after a local change).
    public func announce() { queue.async { [weak self] in self?.sendBeacon(nil) } }

    private func tick() {
        guard running else { return }
        sendBeacon(nil)
        expire()
    }

    private func sendBeacon(_ only: Endpoint?) {
        guard running, let udp else { return }
        var data = Data(Discovery.magic.utf8)
        data.append(Json.serialize(beacon()))
        for t in only.map({ [$0] }) ?? currentTargets() { udp.send(data, to: t) }
    }

    private func currentTargets() -> [Endpoint] {
        gate.lock(); defer { gate.unlock() }
        if Date().timeIntervalSince(targetsAt) < 15 { return targets }
        var list: [Endpoint] = []
        let port = UInt16(cfg.discoveryPort)
        if cfg.useBroadcast {
            list.append(Endpoint(ip: Endpoint.broadcastIP, port: port))
            for b in subnetBroadcasts() {
                let ep = Endpoint(ip: b, port: port)
                if !list.contains(ep) { list.append(ep) }
            }
        }
        list.append(contentsOf: cfg.extraBeaconTargets)
        targets = list
        targetsAt = Date()
        return list
    }

    /// Lets tests add beacon targets after start.
    public func addTarget(_ ep: Endpoint) {
        gate.lock(); cfg.extraBeaconTargets.append(ep); targetsAt = .distantPast; gate.unlock()
    }

    private func receiveLoop() {
        while running {
            do {
                guard let udp else { return }
                let (data, from) = try udp.receive()
                handle(data, from)
            } catch {
                if !running { break }
                Log.error("discovery receive", error)
                Thread.sleep(forTimeInterval: 0.2)
            }
        }
    }

    func sendReverseRequest(to: Endpoint, token: String, tcpPort: Int) {
        var data = Data(Discovery.reverseMagic.utf8)
        data.append(Json.serialize(["id": myId, "token": token, "port": tcpPort] as JDict))
        udp?.send(data, to: to)
    }

    private func handle(_ data: Data, _ from: Endpoint) {
        guard let text = String(data: data, encoding: .utf8) else { return }
        if text.hasPrefix(Discovery.reverseMagic) {
            guard let r = try? Json.parse(Data(text.dropFirst(Discovery.reverseMagic.count).utf8)) else { return }
            reverseRequested?(r.str("id"), from, r.str("token"), Int(r.long("port")))
            return
        }
        guard text.hasPrefix(Discovery.magic),
              let d = try? Json.parse(Data(text.dropFirst(Discovery.magic.count).utf8)),
              let id = d.str("id"), !id.isEmpty, id != myId else { return }

        var isNew = false, nameChanged = false, versionChanged = false
        gate.lock()
        let p: Peer
        if let existing = peers[id] { p = existing } else {
            p = Peer(id: id)
            peers[id] = p
            isNew = true
        }
        let name = d.str("name") ?? "Unknown"
        if p.name != name || isNew { p.name = name; nameChanged = true }
        let epoch = d.str("epoch")
        let seq = d.long("seq")
        if p.epoch != epoch || p.seq != seq { versionChanged = true }
        if p.address != 0 && p.address != from.ip { p.useReverse = false }
        p.address = from.ip
        p.udpEndpoint = from
        p.supportsReverse = d.long("v") >= 2
        p.port = Int(d.long("port"))
        p.epoch = epoch
        p.seq = seq
        p.lastSeen = Date()
        gate.unlock()

        if isNew {
            Log.info("Peer joined: \(p)")
            sendBeacon(from) // let the newcomer discover us immediately
        }
        if isNew || nameChanged { peersChanged?() }
        if isNew || versionChanged { peerUpdated?(p) }
    }

    private func expire() {
        gate.lock()
        let now = Date()
        let gone = peers.values.filter { now.timeIntervalSince($0.lastSeen) > Discovery.peerTimeout }
        for p in gone { peers.removeValue(forKey: p.id) }
        gate.unlock()
        for p in gone { Log.info("Peer left: \(p)") }
        if !gone.isEmpty { peersChanged?() }
    }

    func stop() {
        running = false
        timer?.cancel()
        pathMonitor?.cancel()
        udp?.close()
    }
}

/// Accepts one request per TCP connection and hands it to the node's dispatcher.
final class PeerServer {
    /// The handler returns true if it took ownership of the connection (reverse connections).
    let handler: (TCPConn, JDict) -> Bool
    private var listener: TCPListener?
    private var running = false
    private(set) var port = 0

    init(handler: @escaping (TCPConn, JDict) -> Bool) { self.handler = handler }

    func start(preferredPort: Int) throws {
        do { listener = try TCPListener(port: preferredPort) }
        catch {
            // Port taken (e.g. a second instance) - any free port works, it's advertised in beacons.
            listener = try TCPListener(port: 0)
        }
        port = listener!.port
        running = true
        let t = Thread { [weak self] in self?.acceptLoop() }
        t.name = "WiFile-Server"
        t.start()
        Log.info("Listening on TCP \(port)")
    }

    private func acceptLoop() {
        while running, let listener {
            do {
                let c = try listener.accept()
                DispatchQueue.global().async { [weak self] in self?.serve(c) }
            } catch {
                if !running { break }
                Log.error("accept", error)
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
    }

    private func serve(_ c: TCPConn) {
        var owned = false
        defer { if !owned { c.close() } }
        do {
            let h = try Wire.receive(c)
            owned = handler(c, h)
        } catch { Log.error("serve", error) }
    }

    func stop() {
        running = false
        listener?.close()
    }
}

/// Opens a request connection to a peer. If the peer's firewall blocks incoming TCP, it falls
/// back to a "reverse" connection: we ask the peer over UDP to dial *us*, and the request then
/// runs over that socket. So two machines can talk as long as either one accepts connections.
public final class Connector {
    static let directRetry: TimeInterval = 60

    private var waiting: [String: (DispatchSemaphore, Box)] = [:]
    private let gate = NSLock()
    let discovery: () -> Discovery?
    let myPort: () -> Int
    let myId: String
    let dispatch: (TCPConn, JDict) -> Void

    final class Box { var conn: TCPConn? }

    /// Raised when a peer had to ask us for a reverse connection, i.e. our inbound TCP is blocked.
    public var inboundBlocked: (() -> Void)?

    init(myId: String, discovery: @escaping () -> Discovery?, myPort: @escaping () -> Int,
         dispatch: @escaping (TCPConn, JDict) -> Void) {
        self.myId = myId
        self.discovery = discovery
        self.myPort = myPort
        self.dispatch = dispatch
    }

    public func connect(_ p: Peer) throws -> TCPConn {
        let tryDirect = !p.useReverse || Date().timeIntervalSince(p.reverseSince) > Connector.directRetry
        var direct: Error?
        if tryDirect {
            do {
                let c = try TCPConn.connect(p.endpoint, timeoutMs: p.supportsReverse ? 2500 : 4000)
                if p.useReverse { Log.info("Direct connection to \(p.name) works again") }
                p.useReverse = false
                return c
            } catch {
                direct = error
                if !p.supportsReverse { throw error }
                if !p.useReverse { Log.info("Can't reach \(p.name) directly (\(error)); using reverse connections") }
                p.useReverse = true
                p.reverseSince = Date()
            }
        }
        if let c = connectReverse(p) { return c }
        throw WireError.remote("\(p.name) is unreachable" + (direct.map { " (\($0))" } ?? ""))
    }

    private func connectReverse(_ p: Peer) -> TCPConn? {
        guard let udpEp = p.udpEndpoint, let disc = discovery() else { return nil }
        let token = newId()
        let sem = DispatchSemaphore(value: 0)
        let box = Box()
        gate.lock(); waiting[token] = (sem, box); gate.unlock()
        defer { gate.lock(); waiting.removeValue(forKey: token); gate.unlock() }
        for _ in 0..<3 {
            disc.sendReverseRequest(to: udpEp, token: token, tcpPort: myPort())
            if sem.wait(timeout: .now() + 1.5) == .success { return box.conn }
        }
        return nil
    }

    /// Server side: a peer dialed back in answer to our reverse request. Returns true if we took the socket.
    func acceptReverse(_ c: TCPConn, token: String?) -> Bool {
        guard let token else { return false }
        gate.lock()
        let w = waiting.removeValue(forKey: token)
        gate.unlock()
        guard let (sem, box) = w else { return false }
        box.conn = c
        sem.signal()
        return true
    }

    /// A peer can't reach us: dial it and serve its request over our outgoing socket.
    func handleReverseRequest(peerId: String?, from: Endpoint, token: String?, port: Int) {
        guard let p = discovery()?.find(peerId), p.address == from.ip, port > 0, port <= 65535 else { return }
        inboundBlocked?()
        DispatchQueue.global().async { [self] in
            do {
                let c = try TCPConn.connect(Endpoint(ip: from.ip, port: UInt16(port)))
                defer { c.close() }
                try Wire.send(c, ["t": "reverse", "token": Json.opt(token), "id": myId])
                let request = try Wire.receive(c)
                dispatch(c, request)
            } catch { Log.error("reverse connection to \(p)", error) }
        }
    }
}
