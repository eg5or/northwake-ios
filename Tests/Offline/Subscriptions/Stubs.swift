import Foundation

#if !NORTHWAKE_OFFLINE_TESTS || !os(macOS)
#error("Build this fixture only with Scripts/test-offline.sh on macOS.")
#endif

// Shadows Foundation.UserDefaults for this executable only. Real
// PanelPermissions reads and writes its encoded grants entirely in memory.
@MainActor
final class UserDefaults {
    static var standard: UserDefaults { fatalError("Expected fixture preferences") }
    private var values: [String: Data] = [:]
    var isEmpty: Bool { values.isEmpty }
    func data(forKey key: String) -> Data? { values[key] }
    func set(_ value: Data, forKey key: String) { values[key] = value }
    func removeObject(forKey key: String) { values[key] = nil }
}

enum HWStatus { case notSupported, maxDevicesReached }

struct Subscription {
    var id = UUID()
    var name: String
    var url: String?
    var servers: [String]
    var sendHWID: Bool?
    var hwidStatus: HWStatus?
    var userAgentOverride: String?
    var autoUpdate = true
    var isManual = false
    var lastUpdated: Date?
    func refreshInterval(defaultHours: Int) -> Double { Double(defaultHours) * 3600 }
}

struct Settings {
    var autoUpdateSubscriptions = true
    var sendHwid = true
    var userAgentOverride: String?
    var autoUpdateIntervalHours = 2
}

@MainActor
final class ServerStore {
    var settings = Settings()
    var subscriptions = [Subscription]()
    let launchSelection = "node-a"
    private(set) var writes = 0
    private(set) var repairs = 0

    func addOrUpdateSubscription(name: String, url: String, servers: [String], groups: [String],
                                 metadata: SubscriptionMetadata, format: String, skipped: [String]) {
        precondition(servers == ["node-a", "node-b"])
        if let index = subscriptions.firstIndex(where: { $0.url == url }) {
            subscriptions[index].servers = servers
            subscriptions[index].name = name
        } else {
            subscriptions.append(Subscription(name: name, url: url, servers: servers))
        }
        writes += 1
    }

    func reconcileSelection(after selection: String) {
        precondition(selection == launchSelection)
        repairs += 1
    }

    func removeSubscription(id: UUID) { subscriptions.removeAll { $0.id == id } }
    func mutateSubscription(id: UUID, _ body: (inout Subscription) -> Void) {
        guard let index = subscriptions.firstIndex(where: { $0.id == id }) else {
            preconditionFailure("Missing fixture source")
        }
        body(&subscriptions[index])
    }
}

struct SubscriptionMetadata {
    var hwidStatus: HWStatus?
    var profileTitle: String?
}

struct SubscriptionPayload {
    var servers: [String]
    let groups = [String]()
    let skipped = [String]()
    let format = "fixture"
}

enum RemnawaveHeaders {
    static func parse(_ headers: [AnyHashable: Any]) -> SubscriptionMetadata { .init() }
}

enum DeviceInfo {
    static func userAgent(override: String?) -> String { override ?? "fixture-agent" }
    static let osName = "fixture-os", osVersion = "1", model = "fixture-device"
}

enum DeviceID {
    static func hwid(for id: UUID?) -> String { "fixture-id" }
}

enum BalancerGrouper {
    static func applied(to payload: SubscriptionPayload) -> SubscriptionPayload { payload }
}

enum SubscriptionPayloadParser {
    static func parse(_ body: String) -> SubscriptionPayload {
        .init(servers: body == "fixture-list" ? ["node-a", "node-b"] : [])
    }
}

enum SubscriptionFetcher {
    struct Result {
        var payload: SubscriptionPayload
        var metadata: SubscriptionMetadata
        var profileTitle: String? { metadata.profileTitle }
        var servers: [String] { payload.servers }
    }
}

@MainActor
final class TunnelController {
    var active = true
    func uses(_ source: Subscription, in store: ServerStore) -> Bool { active }
}

@MainActor
enum Fixture {
    static let preferences = UserDefaults()
    static let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    static let source = "https://one.invalid/source"
    static let target = "https://two.invalid"
    static var requests = [URLRequest]()
    static var reply = "fixture-list"
    static var hook: (() -> Void)?

    // PanelTransport reads the synthetic file and owns its cleanup at every hop.
    static func download(_ request: URLRequest) async throws -> (URL, URLResponse) {
        let destination = target + "/profile"
        guard let url = request.url, url.absoluteString == source || url.absoluteString == destination
        else { preconditionFailure("Unexpected fixture request") }
        requests.append(request)
        hook?()
        let redirect = url.absoluteString == source
        let response = HTTPURLResponse(url: url, statusCode: redirect ? 302 : 200,
                                       httpVersion: nil, headerFields: redirect ? ["Location": destination] : nil)!
        let file = directory.appendingPathComponent(UUID().uuidString)
        try Data(reply.utf8).write(to: file)
        return (file, response)
    }
}
