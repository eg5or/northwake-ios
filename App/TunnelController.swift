import Foundation
import Observation
import NetworkExtension
import UserNotifications

/// Drives the VPN from the app side.
///
/// The app owns no networking of its own: it renders the Xray config into the
/// shared container, installs/updates the tunnel profile, and then asks
/// NetworkExtension to start it. Everything after that happens in the provider
/// process; state and counters come back over `sendProviderMessage`.
@MainActor
@Observable
final class TunnelController {

    private(set) var state: ConnectionState = .disconnected
    /// What the tunnel was started for: a server or a group.
    private(set) var activeServerID: UUID?
    private(set) var activeServerName: String = ""
    private(set) var coreVersion: String = ""
    private(set) var uplinkBytes: Int64 = 0
    private(set) var downlinkBytes: Int64 = 0
    private(set) var logs: String = ""
    private(set) var recovery: RecoveryNotice?
    private(set) var engineUnavailable = false
    /// When the current session began. The uptime clock is drawn from this
    /// by the system, so nothing has to tick once a second to keep it fresh.
    private(set) var connectedSince: Date?
    private(set) var isInstalled: Bool = false
    /// The observatory's latest reading, by outbound tag.
    private(set) var observation: [String: ObservedOutbound] = [:]

    /// Post a local notification on connect / disconnect.
    var notifyOnConnect: Bool = false
    /// Set while the log screen is open, so the poll ships the log tail back
    /// only when somebody is reading it.
    var wantsLog: Bool {
        get { polling.wantsLog }
        set { polling.wantsLog = newValue }
    }

    @ObservationIgnored var launch = LaunchPolicy()
    @ObservationIgnored private var managerLoad: Task<Bool, Never>?
    var configurationIssue: (english: String, russian: String)?

    private var manager: NETunnelProviderManager?
    /// Held in a box so `deinit` — which is never main-actor isolated — can
    /// still unregister the observer.
    private let statusObserver = ObserverToken()
    private let polling = StatusPolling()
    /// Selection the user asked for, kept so a switch can reuse the live tunnel.
    private var pendingServerID: UUID?
    /// What the running core was built from. Compared against the settings to
    /// say whether a routing edit is waiting for a reload.
    private var applied: AppliedKey?

    var isConnected: Bool { state == .connected }

    deinit {
        statusObserver.clear()
    }

    // MARK: - Profile

    /// A manual connect can arrive before bootstrap finishes reading preferences.
    /// Both actions must share that lookup to avoid creating a second profile.
    func loadManager() async -> Bool {
        if let managerLoad { return await managerLoad.value }
        let load = Task { [weak self] in await self?.readManager() ?? false }
        managerLoad = load
        let success = await load.value
        if !success { managerLoad = nil }
        return success
    }

    private func readManager() async -> Bool {
        guard let managers = try? await NETunnelProviderManager.loadAllFromPreferences() else {
            return false
        }
        let existing = managers.first {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?
                .providerBundleIdentifier == AppGroup.tunnelBundleIdentifier
        }
        manager = existing
        isInstalled = existing != nil
        if let existing {
            observe(existing)
            syncState(from: existing.connection.status)
        }
        return true
    }

    /// Creates the profile if needed and points it at the current server. iOS
    /// asks the user to allow the VPN configuration the first time this runs.
    private func prepareManager(serverName: String, address: String,
                                operation: UInt) async throws -> NETunnelProviderManager {
        let target = manager ?? NETunnelProviderManager()

        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = AppGroup.tunnelBundleIdentifier
        // Shown in Settings > VPN. Routing is Xray's job, this is cosmetic.
        proto.serverAddress = address
        proto.providerConfiguration = ["server": serverName]
        // Bring the tunnel back automatically if the provider is ever killed.
        proto.disconnectOnSleep = false

        target.protocolConfiguration = proto
        target.localizedDescription = "Northwake"
        target.isEnabled = true

        try await target.saveToPreferences()
        // A save invalidates the in-memory object; NE requires a reload before
        // the connection can be started.
        try await target.loadFromPreferences()
        guard launch.operation == operation else { throw CancellationError() }

        manager = target
        isInstalled = true
        observe(target)
        return target
    }

    private func observe(_ manager: NETunnelProviderManager) {
        statusObserver.clear()
        statusObserver.value = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: manager.connection,
            queue: .main
        ) { [weak self] notification in
            guard let connection = notification.object as? NEVPNConnection else { return }
            let status = connection.status
            Task { @MainActor in self?.syncState(from: status) }
        }
    }

    // MARK: - Connect / disconnect

    func uses(_ source: Subscription, in store: ServerStore) -> Bool {
        guard isConnected || state == .connecting else { return false }
        let roots = [activeServerID, pendingServerID].compactMap { $0 }
        guard !roots.isEmpty else { return true }
        let ids = Set(source.servers.map(\.id) + source.declaredGroups.map(\.id))
        return LaunchSelection.depends(on: ids, roots: roots) { store.group(withID: $0)?.memberIDs ?? [] }
    }

    private var idle: Bool {
        state == .disconnected && (manager == nil || manager?.connection.status == .disconnected)
    }

    func connectOnLaunch(store: ServerStore) async {
        let current = store.settings.autoConnectOnLaunch ? store.launchSelection : nil
        guard let target = launch.takeAutomaticStart(current: current, idle: idle) else { return }
        await connect(to: target.id, store: store, automatic: target)
    }

    /// A stale selection or rejected configuration must leave a live tunnel
    /// under the user's control. Do not expose raw parser errors or file paths.
    private func rejectConfiguration(_ english: String, _ russian: String) {
        configurationIssue = (english, russian)
        if !isConnected { fail(english) }
    }

    /// Connects to a server or group. A manual switch can reuse the live tunnel.
    func connect(to id: UUID, store: ServerStore, automatic: LaunchSelection? = nil) async {
        let operation = launch.newOperation()
        let loaded = await loadManager()
        guard operation == launch.operation, !Task.isCancelled else { return }
        configurationIssue = nil
        guard loaded else {
            rejectConfiguration("Could not read the iOS VPN settings. Try again.",
                                "Не удалось прочитать настройки VPN в iOS. Попробуй ещё раз.")
            return
        }
        if let automatic {
            guard idle, store.settings.autoConnectOnLaunch, store.launchSelection == automatic else { return }
        }
        guard let choice = store.runnableSelection(for: id) else {
            rejectConfiguration("Choose an available server or group member.",
                                "Выбери доступный сервер или участника группы.")
            return
        }
        let profile = store.xrayProfile(activeID: id)
        let session = store.tunnelSession(for: id)
        do {
            try TunnelConfigWriter.write(profile: profile, session: session)
        } catch let reason as RouteTargetError {
            rejectConfiguration(reason.english, reason.russian)
            return
        } catch {
            rejectConfiguration("Could not prepare the VPN configuration. Check the server and routing settings.",
                                "Не удалось подготовить конфигурацию VPN. Проверь сервер и правила маршрутизации.")
            return
        }

        polling.invalidate()
        pendingServerID = id
        activeServerName = session.serverName
        applied = AppliedKey(store: store, activeID: id)

        // Live tunnel: just tell the provider to reload. The utun stays up, iOS
        // never sees a reconnect, and the switch takes well under a second.
        if state == .connected, let session = manager?.connection as? NETunnelProviderSession {
            do {
                try session.sendProviderMessage(TunnelRequest(.reload).encoded()) { [weak self] data in
                    Task { @MainActor in
                        guard let self, self.launch.operation == operation else { return }
                        self.activeServerID = id
                        if let data, let status = TunnelStatus.decode(data) {
                            self.apply(status)
                        }
                    }
                }
                return
            } catch {
                // Provider not reachable — fall through to a full restart.
            }
        }

        state = .connecting
        do {
            let target = try await prepareManager(serverName: session.serverName,
                                                  address: session.serverAddress,
                                                  operation: operation)
            guard launch.operation == operation else { return }
            // Saving the profile can show a system prompt. Recheck the choice
            // and live status after that suspension before starting a tunnel.
            let status = target.connection.status
            guard !Task.isCancelled, store.runnableSelection(for: id) == choice,
                  automatic == nil || (status == .disconnected && store.settings.autoConnectOnLaunch
                                       && store.launchSelection == automatic) else {
                pendingServerID = nil
                syncState(from: status)
                return
            }
            try target.connection.startVPNTunnel()
        } catch {
            guard launch.operation == operation else { return }
            fail(Self.describe(error))
        }
    }

    /// Pushes edited settings into the running tunnel. The core restarts on
    /// the new config; the tunnel itself stays up.
    func applyChanges(store: ServerStore) async {
        guard isConnected, let id = activeServerID ?? pendingServerID else { return }
        guard store.selectedServerID != nil else {
            rejectConfiguration("Choose a server before applying changes.",
                                "Перед применением изменений выбери сервер.")
            return
        }
        await connect(to: id, store: store)
    }

    /// Whether the settings now differ from what the running core was built
    /// from, in a way a reload would change.
    func hasUnappliedChanges(store: ServerStore) -> Bool {
        guard isConnected, let applied, let id = activeServerID ?? pendingServerID else {
            return false
        }
        return AppliedKey(store: store, activeID: id) != applied
    }

    /// NetworkExtension reports its problems as bare `NEVPNError`s whose
    /// `localizedDescription` is developer-speak ("IPC failed"). Translate the
    /// ones a user can actually act on.
    private static func describe(_ error: Error) -> String {
        let nsError = error as NSError
        guard nsError.domain == NEVPNErrorDomain,
              let code = NEVPNError.Code(rawValue: nsError.code) else {
            return "Could not start the VPN. Check the VPN settings and try again."
        }
        switch code {
        case .configurationInvalid:
            return "The VPN configuration was rejected by the system."
        case .configurationDisabled:
            return "The VPN configuration is turned off in Settings."
        case .connectionFailed:
            return "The tunnel could not start. Check the log for details."
        case .configurationStale:
            return "The VPN configuration changed — try again."
        case .configurationReadWriteFailed:
            // Also what the Simulator returns: it has no VPN stack at all.
            return "Could not talk to the VPN service. "
                 + "NetworkExtension does not run in the Simulator — use a real device."
        case .configurationUnknown:
            return "No VPN configuration is installed yet."
        @unknown default:
            return "Could not start the VPN. Check the VPN settings and try again."
        }
    }

    func disconnect() {
        launch.newOperation()
        configurationIssue = nil
        polling.stop()
        manager?.connection.stopVPNTunnel()
        pendingServerID = nil
    }

    /// Removes the VPN profile from system settings.
    func removeProfile() async {
        let operation = launch.newOperation()
        guard let manager else { return }
        try? await manager.removeFromPreferences()
        guard launch.operation == operation else { return }
        managerLoad = nil
        polling.stop()
        self.manager = nil
        isInstalled = false
        state = .disconnected
    }

    // MARK: - Checking a node

    enum CheckOutcome: Equatable {
        case ok
        case failed(String)
        /// The core lives in the extension, which only runs while connected.
        case unavailable
    }

    /// Runs one node past the core that will execute it.
    func check(_ server: ProxyConfig) async -> CheckOutcome {
        if let missing = ConfigValidator.missingCredential(server) { return .failed(missing) }
        guard server.xraySupported else {
            return .failed(XrayProfileBuilder.BuildError.unsupported(server.name).localizedDescription)
        }
        var profile = XrayProfile()
        profile.servers = [server]
        profile.activeID = server.id
        profile.dns.enabled = false
        profile.stats = false
        let json: String
        do {
            json = try XrayProfileBuilder.jsonString(profile)
        } catch {
            return .failed(error.localizedDescription)
        }
        guard isConnected, let session = manager?.connection as? NETunnelProviderSession else {
            return .unavailable
        }
        let response: Data? = await withCheckedContinuation { continuation in
            do {
                try session.sendProviderMessage(TunnelRequest(.check, config: json).encoded()) { data in
                    continuation.resume(returning: data)
                }
            } catch {
                continuation.resume(returning: nil)
            }
        }
        guard let response, let status = TunnelStatus.decode(response) else { return .unavailable }
        if let error = status.checkError { return .failed(error) }
        return .ok
    }

    // MARK: - State

    private func syncState(from status: NEVPNStatus) {
        if status != .disconnected { launch.cancelAutomaticStart() }
        switch status {
        case .connected:
            let wasConnected = (state == .connected)
            activeServerID = pendingServerID ?? activeServerID ?? Self.lastActiveID
            state = .connected
            if connectedSince == nil { connectedSince = Date() }
            startPolling()
            if notifyOnConnect && !wasConnected {
                NotificationManager.notify(title: "Connected", body: activeServerName)
            }
        case .connecting, .reasserting, .disconnecting:
            state = .connecting
        case .disconnected, .invalid:
            let wasActive = (state == .connected || state == .connecting)
            polling.stop()
            connectedSince = nil
            activeServerID = nil
            applied = nil
            observation = [:]
            recovery = nil
            engineUnavailable = false
            if let reason = readLastError(), wasActive {
                state = .failed(reason)
            } else {
                state = .disconnected
                if notifyOnConnect && wasActive {
                    NotificationManager.notify(title: "Disconnected", body: activeServerName)
                }
            }
        @unknown default:
            state = .disconnected
        }
    }

    /// The selection a tunnel that was already up when the app launched was
    /// started for. The store remembers it as the last pick.
    static var lastActiveID: UUID?

    private func fail(_ message: String) {
        state = .failed(message)
    }

    private func readLastError() -> String? {
        guard let data = try? Data(contentsOf: AppGroup.lastErrorURL),
              let text = String(data: data, encoding: .utf8),
              !text.isEmpty else { return nil }
        try? FileManager.default.removeItem(at: AppGroup.lastErrorURL)
        return text
    }

    // MARK: - Live status

    /// Polls the provider once a second for counters and probe results, and
    /// for the log while it is on screen. Only runs while connected, so an
    /// idle app costs nothing.
    private func startPolling() {
        polling.start(read: { [weak self] includeLog in
            await self?.readStatus(includeLog: includeLog)
        }, deliver: { [weak self] response, includeLog in
            guard let status = TunnelStatus.decode(response) else { return }
            self?.apply(status, includeLog: includeLog)
        })
    }

    private func readStatus(includeLog: Bool) async -> Data? {
        guard let session = manager?.connection as? NETunnelProviderSession,
              session.status == .connected else { return nil }
        let request = TunnelRequest(.status, includeLog: includeLog)
        let response: Data? = await withCheckedContinuation { continuation in
            do {
                try session.sendProviderMessage(request.encoded()) { data in
                    continuation.resume(returning: data)
                }
            } catch {
                continuation.resume(returning: nil)
            }
        }
        guard manager?.connection === session, session.status == .connected else { return nil }
        return response
    }

    func clearLogs() {
        polling.invalidate()
        logs = ""
        guard let session = manager?.connection as? NETunnelProviderSession else { return }
        try? session.sendProviderMessage(TunnelRequest(.clearLog).encoded(), responseHandler: nil)
    }

    private func apply(_ status: TunnelStatus, includeLog: Bool = false) {
        recovery = status.recovery
        engineUnavailable = !status.running
        coreVersion = status.coreVersion
        uplinkBytes = status.uplinkBytes
        downlinkBytes = status.downlinkBytes
        if includeLog, logs != status.log { logs = status.log }
        if !status.serverName.isEmpty { activeServerName = status.serverName }
        if let startedAt = status.startedAt, connectedSince == nil {
            connectedSince = startedAt
        }
        let byTag = Dictionary(status.observation.map { ($0.tag, $0) },
                               uniquingKeysWith: { a, _ in a })
        if byTag != observation { observation = byTag }
    }

    /// What the observatory says about one server, if it measured it.
    func observed(_ serverID: UUID) -> ObservedOutbound? {
        observation[ProfileTags.server(serverID)]
    }
}

/// The parts of the store a running core was built from.
private struct AppliedKey: Equatable {
    var routing: RoutingFingerprint
    var logLevel: LogLevel
    var ipv6: Bool
    var mtu: Int
    var activeID: UUID
    var selections: [UUID?]

    @MainActor
    init(store: ServerStore, activeID: UUID) {
        routing = store.settings.routingFingerprint
        logLevel = store.settings.logLevel
        ipv6 = store.settings.ipv6Enabled
        mtu = store.settings.tunnelMTU
        self.activeID = activeID
        selections = store.declaredGroups.map(\.selectedID)
    }
}

/// Holds a NotificationCenter observer token outside of any actor, so both the
/// main-actor code that installs it and `deinit` can reach it.
private final class ObserverToken: @unchecked Sendable {
    var value: NSObjectProtocol?

    func clear() {
        guard let value else { return }
        NotificationCenter.default.removeObserver(value)
        self.value = nil
    }
}
