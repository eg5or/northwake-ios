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
    private var pendingSwitch: TunnelSwitch?
    private var pendingLaunch: UUID?
    var canChangeSelection: Bool { !editingProfile && !switching && state != .connecting }
    @ObservationIgnored private var switchDeadline: Task<Void, Never>?
    private(set) var editingProfile = false
    private(set) var removalIssue: (english: String, russian: String)?
    var switching: Bool { pendingSwitch != nil }
    /// What the running core was built from. Compared against the settings to
    /// say whether a routing edit is waiting for a reload.
    private var applied: AppliedKey?

    var isConnected: Bool { state == .connected }

    deinit {
        switchDeadline?.cancel()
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
            let identity = ObjectIdentifier(connection)
            Task { @MainActor in
                guard let self, let live = self.manager?.connection,
                      ObjectIdentifier(live) == identity else { return }
                self.syncState(from: live.status)
            }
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
        guard canChangeSelection else { return }
        let originalSelection = store.selectedServerID
        guard id == originalSelection || (isConnected && activeServerID == id) else { return }
        let operation = launch.newOperation()
        let loaded = await loadManager()
        guard operation == launch.operation, !Task.isCancelled, state != .connecting,
              originalSelection == store.selectedServerID else { return }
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
        var session = store.tunnelSession(for: id, profile: profile)
        let change = TunnelSwitch(serverID: id, revision: UUID())
        session.serverID = change.serverID
        session.revision = change.revision
        let prepared: TunnelProfile
        do {
            prepared = try TunnelConfigWriter.prepare(profile: profile, session: session)
        } catch let reason as RouteTargetError {
            rejectConfiguration(reason.english, reason.russian)
            return
        } catch {
            rejectConfiguration("Could not prepare the VPN configuration. Check the server and routing settings.",
                                "Не удалось подготовить конфигурацию VPN. Проверь сервер и правила маршрутизации.")
            return
        }

        let key = AppliedKey(store: store, activeID: id)
        if isConnected {
            guard let provider = manager?.connection as? NETunnelProviderSession,
                  provider.status == .connected else {
                rejectSwitch()
                return
            }
            do {
                try prepared.stage()
                polling.invalidate()
                pendingServerID = id
                pendingSwitch = change
                switchDeadline = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(20)) } catch { return }
                    self?.finishSwitch(change, operation: operation, key: key, reply: nil)
                }
                let request = TunnelRequest(.reload, revision: change.revision)
                try provider.sendProviderMessage(request.encoded()) { [weak self] data in
                    Task { @MainActor in
                        self?.finishSwitch(change, operation: operation, key: key, reply: data)
                    }
                }
            } catch {
                clearPendingSwitch()
                rejectSwitch()
            }
            // An unconfirmed live switch must never fall through to a forced
            // restart or silently replace the profile used for recovery.
            return
        }

        editingProfile = true
        defer { editingProfile = false }
        state = .connecting
        pendingServerID = id
        do {
            let target = try await prepareManager(serverName: session.serverName,
                                                  address: session.serverAddress,
                                                  operation: operation)
            guard launch.operation == operation else { return }
            // A system prompt may take minutes. Verify the entire profile
            // snapshot, not just a UUID that survived a subscription refresh.
            let status = target.connection.status
            guard !Task.isCancelled, status == .disconnected,
                  store.selectedServerID == originalSelection, store.runnableSelection(for: id) == choice,
                  AppliedKey(store: store, activeID: id) == key,
                  automatic == nil || (store.settings.autoConnectOnLaunch && store.launchSelection == automatic)
            else {
                pendingServerID = nil
                syncState(from: status)
                if !Task.isCancelled, status == .disconnected, automatic == nil {
                    rejectConfiguration("Settings changed while connecting. Check your selection and retry.",
                                        "Настройки изменились при подключении. Проверь выбор и повтори попытку.")
                }
                return
            }
            try prepared.stage()
            pendingLaunch = change.revision
            activeServerName = session.serverName
            pendingServerID = id
            applied = key
            try target.connection.startVPNTunnel(options: [
                TunnelProfile.launchRevision: change.revision.uuidString as NSString
            ])
        } catch {
            // A cancelled save can still install the profile in iOS. Read it
            // again on the next attempt instead of creating a duplicate.
            managerLoad = nil
            guard launch.operation == operation else { return }
            clearPendingLaunch()
            pendingServerID = nil
            applied = nil
            fail(Self.describe(error))
        }
    }

    private func rejectSwitch() {
        configurationIssue = (
            "The provider did not confirm the new VPN profile. Check the current server before retrying.",
            "Расширение не подтвердило смену профиля VPN. Проверь текущий сервер перед новой попыткой."
        )
    }

    private func clearPendingLaunch() {
        if let pendingLaunch { TunnelProfile.discard(pendingLaunch) }
        pendingLaunch = nil
    }

    private func clearPendingSwitch() {
        switchDeadline?.cancel()
        switchDeadline = nil
        guard let change = pendingSwitch else { return }
        pendingSwitch = nil
        pendingServerID = nil
        polling.invalidate()
        TunnelProfile.discard(change.revision)
    }

    private func finishSwitch(_ change: TunnelSwitch, operation: UInt, key: AppliedKey, reply: Data?) {
        guard pendingSwitch == change, launch.operation == operation else { return }
        clearPendingSwitch()
        guard let status = reply.flatMap(TunnelStatus.decode), change.accepted(status) else {
            rejectSwitch()
            return
        }
        activeServerID = change.serverID
        applied = key
        apply(status)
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
        guard isConnected, !switching, let id = activeServerID ?? pendingServerID else { return false }
        // On an app relaunch the extension can confirm its server but the
        // previous process's settings snapshot is no longer available.
        guard let applied else { return true }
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
        clearPendingLaunch()
        clearPendingSwitch()
        polling.stop()
        pendingServerID = nil
        if let connection = manager?.connection,
           connection.status != .disconnected, connection.status != .invalid {
            connection.stopVPNTunnel()
        } else {
            syncState(from: .disconnected)
        }
    }

    /// Keep the system profile and its files intact if removal fails.
    func removeProfile() async {
        guard !editingProfile, !switching, state != .connecting, !isConnected, let manager,
              manager.connection.status == .disconnected || manager.connection.status == .invalid else { return }
        let operation = launch.newOperation()
        editingProfile = true
        removalIssue = nil
        defer { editingProfile = false }
        do {
            try await manager.removeFromPreferences()
        } catch {
            removalIssue = ("iOS could not remove the VPN profile. Try again.",
                            "iOS не удалось удалить профиль VPN. Повтори попытку.")
            return
        }
        guard launch.operation == operation else { return }
        statusObserver.clear()
        managerLoad = nil
        polling.stop()
        self.manager = nil
        isInstalled = false
        activeServerName = ""
        activeServerID = nil
        pendingServerID = nil
        applied = nil
        logs = ""
        state = .disconnected
        do { try TunnelProfile.removeGenerated() }
        catch {
            removalIssue = ("The VPN profile was removed, but some generated files could not be deleted.",
                            "Профиль VPN удалён, но часть созданных файлов не удалось удалить.")
        }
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
            if !switching {
                clearPendingLaunch()
                activeServerID = pendingServerID ?? activeServerID
                pendingServerID = nil
            }
            state = .connected
            if connectedSince == nil { connectedSince = Date() }
            startPolling()
            if notifyOnConnect && !wasConnected {
                NotificationManager.notify(title: "Connected", body: activeServerName)
            }
        case .reasserting where switching:
            break
        case .connecting, .reasserting, .disconnecting:
            state = .connecting
        case .disconnected, .invalid:
            let wasActive = (state == .connected || state == .connecting)
            clearPendingLaunch()
            clearPendingSwitch()
            pendingServerID = nil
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

    private func fail(_ message: String) {
        state = .failed(message)
    }

    private func readLastError() -> String? {
        guard let data = try? Data(contentsOf: AppGroup.lastErrorURL),
              let text = String(data: data, encoding: .utf8),
              !text.isEmpty else { return nil }
        try? FileManager.default.removeItem(at: AppGroup.lastErrorURL)
        let known = ["Could not find the tunnel interface descriptor.", "Could not apply VPN network settings.",
                     "Could not apply VPN profile.", "Could not restart the VPN engine."]
        return known.contains(text) ? text : "Could not start the VPN. Check the VPN settings and try again."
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
        if !switching, status.running, status.lastError == nil {
            if let confirmed = status.serverID {
                if activeServerID != confirmed { applied = nil }
                activeServerID = confirmed
            }
            if !status.serverName.isEmpty { activeServerName = status.serverName }
        }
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
    var dnsServers: [String]
    var declared: [ServerGroup]
    var servers: [[ProxyConfig]]
    var hasGeoAssets: Bool

    @MainActor
    init(store: ServerStore, activeID: UUID) {
        routing = store.settings.routingFingerprint
        logLevel = store.settings.logLevel
        ipv6 = store.settings.ipv6Enabled
        mtu = store.settings.tunnelMTU
        self.activeID = activeID
        dnsServers = store.settings.effectiveDNSServers
        declared = store.declaredGroups
        servers = store.subscriptions.map(\.servers)
        hasGeoAssets = GeoAssetManager.shared.hasAssets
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
