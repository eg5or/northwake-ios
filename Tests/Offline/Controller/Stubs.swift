#if !NORTHWAKE_OFFLINE_TESTS || !os(macOS)
#error("These stand-ins are for the isolated macOS test process only.")
#endif
import Foundation
enum AppGroup {
    static let supportDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    static let lastErrorURL = supportDirectory.appendingPathComponent("last-error.txt")
    static let tunnelBundleIdentifier = "mock"
}
enum ConnectionState: Equatable { case connected, disconnected, connecting, failed(String) }
enum NEVPNStatus { case invalid, disconnected, connecting, connected, reasserting, disconnecting }
enum NotificationManager { static func notify(title:String, body:String) {} }
extension Notification.Name { static let NEVPNStatusDidChange = Notification.Name("fake.status") }
@MainActor class NEVPNConnection: NSObject {
    var status = NEVPNStatus.disconnected
    var started: UUID?
    func startVPNTunnel(options: [String: NSObject]) throws {
        let id = (options[TunnelProfile.launchRevision] as? String).flatMap(UUID.init(uuidString:))
        let candidate = try TunnelProfile.staged(for:id)
        try candidate.commit()
        started = candidate.session.serverID
        status = .connected
    }
    func stopVPNTunnel() { status = .disconnected }
}
@MainActor class NETunnelProviderProtocol {
    var serverAddress: String?
    var providerBundleIdentifier: String? = "mock"
    var providerConfiguration: [String:Any]?
    var disconnectOnSleep = false
}
@MainActor class NETunnelProviderSession: NEVPNConnection {
    var reply: ((Data?)->Void)?
    var requestID: UUID?
    var dropStatus = false
    var overrideStatus: TunnelStatus?
    var transmitted = 0
    func sendProviderMessage(_ data:Data, responseHandler: ((Data?)->Void)?) throws {
        let r = TunnelRequest.decode(data)!
        if r.command == .reload {
            transmitted += 1
            reply = responseHandler
            requestID = r.revision
        } else if dropStatus {
            responseHandler?(nil)
        } else if let overrideStatus {
            responseHandler?(overrideStatus.encoded())
        } else if let p = try? TunnelProfile.load() {
            responseHandler?(TunnelStatus(running:true,serverName:p.session.serverName,serverID:p.session.serverID,revision:p.session.revision).encoded())
        } else { responseHandler?(nil) }
    }
}
@MainActor class NETunnelProviderManager {
    static let live = NETunnelProviderManager()
    static func loadAllFromPreferences() async throws -> [NETunnelProviderManager] { [live] }
    var protocolConfiguration: Any? = NETunnelProviderProtocol()
    var connection: NEVPNConnection = NETunnelProviderSession()
    var localizedDescription: String?
    var isEnabled = true
    var hook: (() -> Void)?
    var removalFails = false
    func saveToPreferences() async throws { hook?(); await Task.yield() }
    func loadFromPreferences() async throws {}
    func removeFromPreferences() async throws { if removalFails { throw URLError(.noPermissionsToReadFile) } }
}
typealias RoutingFingerprint = String
typealias LogLevel = Int
struct ProxyConfig: Equatable {
    let id: UUID
    var xraySupported = true
}
struct XrayProfile {
    let activeID: UUID
    var groups: [ServerGroup]
}
struct ServerGroup: Equatable {
    enum Kind { case selector, urltest }
    let id: UUID
    var kind: Kind = .selector
    var memberIDs: [UUID] = []
    var selectedID: UUID?
}
struct Subscription { var servers = [ProxyConfig](); var declaredGroups = [ServerGroup]() }
enum ProfileTags { static func server(_ id:UUID) -> String { id.uuidString } }
struct Settings {
    var autoConnectOnLaunch = true, ipv6Enabled = true
    var tunnelMTU = 1400, logLevel = 0
    var routingFingerprint = "unchanged"
    var effectiveDNSServers = ["192.0.2.1"]
}
struct GeoAssetManager: Sendable { static let shared = GeoAssetManager(); var hasAssets = true }
@MainActor final class ServerStore {
    var selectedServerID: UUID?
    var settings = Settings()
    var subscriptions = [Subscription]()
    var declaredGroups = [ServerGroup]()
    var selections = [UUID]()
    func select(_ id: UUID) {
        selectedServerID = id
        selections.append(id)
    }
    func group(withID id: UUID) -> ServerGroup? { declaredGroups.first { $0.id == id } }
    func members(of group: ServerGroup) -> [ProxyConfig] { group.memberIDs.map { ProxyConfig(id: $0) } }
    func setSelectedMember(_ member: UUID?, groupID id: UUID) {
        let index = declaredGroups.firstIndex { $0.id == id }!
        declaredGroups[index].selectedID = member
    }
    var launchSelection: LaunchSelection? { selectedServerID.map(LaunchSelection.server) }
    func runnableSelection(for id:UUID)->LaunchSelection? { .server(id) }
    func xrayProfile(activeID id: UUID) -> XrayProfile {
        XrayProfile(activeID: id, groups: declaredGroups)
    }
    func tunnelSession(for id:UUID, profile:XrayProfile) -> TunnelSession {
        var s = TunnelSession()
        s.serverName = id.uuidString
        return s
    }
}
enum TunnelConfigWriter {
    static func prepare(profile: XrayProfile, session:TunnelSession) throws -> TunnelProfile {
        TunnelProfile(session:session, configJSON:profile.groups.first?.selectedID?.uuidString ?? "fixture")
    }
}
