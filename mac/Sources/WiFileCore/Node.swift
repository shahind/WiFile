import Foundation

public final class NodeConfig {
    public var sharedDir: String
    public var dataDir: String
    public var receiveDir: String
    public var discoveryPort = 45877
    public var tcpPort = 45878
    public var useBroadcast = true
    /// Testing aid: advertise this TCP port instead of the real one (simulates a firewalled machine).
    public var advertisedPortOverride = 0
    public var extraBeaconTargets: [Endpoint] = []

    public init(sharedDir: String, dataDir: String, receiveDir: String) {
        self.sharedDir = sharedDir
        self.dataDir = dataDir
        self.receiveDir = receiveDir
    }

    public static func `default`(profile: String? = nil) -> NodeConfig {
        let home = NSHomeDirectory()
        let suffix = (profile ?? "").isEmpty ? "" : "-" + profile!
        let support = (home as NSString).appendingPathComponent("Library/Application Support/WiFile" + suffix)
        let c = NodeConfig(sharedDir: (home as NSString).appendingPathComponent("WiFile" + suffix),
                           dataDir: support,
                           receiveDir: (home as NSString).appendingPathComponent("Downloads/WiFile" + suffix))
        // Test profiles form their own separate network so they never mix with real devices.
        c.discoveryPort = suffix.isEmpty ? 45877 : 45977
        c.tcpPort = suffix.isEmpty ? 45878 : 0
        return c
    }
}

public final class Settings: Codable {
    public var deviceId: String?
    public var name: String?
    public var autoStartConfigured = false
    public var viewMode: String?
    var file: String = ""

    enum CodingKeys: String, CodingKey {
        case deviceId = "DeviceId", name = "Name", autoStartConfigured = "AutoStartConfigured", viewMode = "ViewMode"
    }

    init() {}

    public required init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        autoStartConfigured = try c.decodeIfPresent(Bool.self, forKey: .autoStartConfigured) ?? false
        viewMode = try c.decodeIfPresent(String.self, forKey: .viewMode)
    }

    static func load(_ file: String) -> Settings {
        var s: Settings?
        if let data = FileManager.default.contents(atPath: file) {
            do { s = try JSONDecoder().decode(Settings.self, from: data) } catch { Log.error("settings load", error) }
        }
        let st = s ?? Settings()
        st.file = file
        var save = false
        if (st.deviceId ?? "").isEmpty { st.deviceId = newId(); save = true }
        if (st.name ?? "").isEmpty { st.name = defaultName(); save = true }
        if save { st.save() }
        return st
    }

    static func defaultName() -> String {
        var user = NSFullUserName().split(separator: " ").first.map(String.init) ?? NSUserName()
        if user.isEmpty { user = "User" }
        user = user.prefix(1).uppercased() + user.dropFirst()
        let host = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        return "\(user) (\(host))"
    }

    public func save() {
        do { try JSONEncoder().encode(self).write(to: URL(fileURLWithPath: file), options: .atomic) }
        catch { Log.error("settings save", error) }
    }
}

/// One WiFile participant: discovery + server + folder sync + chat.
public final class WiFileNode {
    public let config: NodeConfig
    public let settings: Settings
    public private(set) var discovery: Discovery!
    private(set) var server: PeerServer!
    public private(set) var sync: SyncEngine!
    public private(set) var chat: ChatService!
    public private(set) var connector: Connector!

    public var id: String { settings.deviceId! }
    public var name: String { settings.name! }
    public var serverPort: Int { server?.port ?? 0 }
    public var peers: [Peer] { discovery?.allPeers ?? [] }

    public init(config: NodeConfig) throws {
        self.config = config
        try FileManager.default.createDirectory(atPath: config.dataDir, withIntermediateDirectories: true)
        Log.initialize(dir: config.dataDir)
        settings = Settings.load((config.dataDir as NSString).appendingPathComponent("settings.json"))
    }

    public func start() throws {
        Log.info("Starting WiFile node \(name) [\(id)] shared=\(config.sharedDir)")
        connector = Connector(myId: id, discovery: { [weak self] in self?.discovery },
                              myPort: { [weak self] in self?.server.port ?? 0 },
                              dispatch: { [weak self] c, h in self?.dispatch(c, h) })
        let connect: (Peer) throws -> TCPConn = { [weak self] p in
            guard let self else { throw WireError.closed }
            return try self.connector.connect(p)
        }
        sync = SyncEngine(root: config.sharedDir, dataDir: config.dataDir, myId: id,
                          peers: { [weak self] in self?.peers ?? [] },
                          findPeer: { [weak self] in self?.discovery.find($0) }, connect: connect)
        chat = ChatService(myId: { [weak self] in self?.id ?? "" }, myName: { [weak self] in self?.name ?? "" },
                           peers: { [weak self] in self?.peers ?? [] },
                           findPeer: { [weak self] in self?.discovery.find($0) },
                           receiveDir: config.receiveDir,
                           historyFile: (config.dataDir as NSString).appendingPathComponent("chat.jsonl"),
                           connect: connect)
        server = PeerServer { [weak self] c, h in self?.serve(c, h) ?? false }
        discovery = Discovery(cfg: config, myId: id) { [weak self] in self?.beacon() ?? [:] }
        discovery.reverseRequested = { [weak self] id, from, token, port in
            self?.connector.handleReverseRequest(peerId: id, from: from, token: token, port: port)
        }
        discovery.peerUpdated = { [weak self] _ in self?.sync.poke() }
        sync.indexAdvanced = { [weak self] in self?.discovery.announce() }

        try server.start(preferredPort: config.tcpPort)
        try sync.start()
        try discovery.start()
    }

    private func beacon() -> JDict {
        ["id": id, "name": name,
         "port": config.advertisedPortOverride > 0 ? config.advertisedPortOverride : server.port,
         "epoch": sync.index.epoch, "seq": sync.index.seq, "v": 2]
    }

    private func serve(_ c: TCPConn, _ h: JDict) -> Bool {
        if h.str("t") == "reverse" { return connector.acceptReverse(c, token: h.str("token")) }
        dispatch(c, h)
        return false
    }

    private func dispatch(_ c: TCPConn, _ h: JDict) {
        do {
            switch h.str("t") {
            case "index": try sync.serveIndex(c, h)
            case "get": try sync.serveFile(c, h)
            case "chat": try chat.receive(c, h)
            case "chatdel": try chat.receiveDelete(c, h)
            default: try Wire.send(c, Wire.error("unknown request"))
            }
        } catch { Log.error("request \(h.str("t") ?? "?")", error) }
    }

    public func rename(_ newName: String) {
        let n = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty || n == settings.name { return }
        settings.name = String(n.prefix(40))
        settings.save()
        discovery?.announce()
    }

    public func stop() {
        Log.info("Stopping")
        discovery?.stop()
        server?.stop()
        sync?.stop()
    }
}
