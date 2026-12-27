import Foundation
import Observation
#if NORTHWAKE_OFFLINE_TESTS
#if os(iOS)
#error("Offline doubles are only for macOS test processes")
#endif
#else
import NetworkExtension
import UserNotifications
#endif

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
    private(set) var hasProviderStatus = false
    private var notifyAfterStatus = false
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
    private(set) var pendingServerID: UUID?
    private struct Pending {
        let change: TunnelSwitch
        let operation: UInt
        let key: AppliedKey
        let store: ServerStore
        let selectionBefore: UUID?
        let remember: Bool
        let member: UUID?
        let cold: Bool
    }
    private var pending: Pending?
    private var activeRevision: UUID?
    private(set) var stopping = false
    var confirmingStart: Bool { pending?.cold == true }
    var canChangeSelection: Bool { !stopping && !editingProfile && !switching && state != .connecting }
    @ObservationIgnored private var switchDeadline: Task<Void, Never>?
    private(set) var editingProfile = false
    private(set) var removalIssue: (english: String, russian: String)?
    var switching: Bool { pending != nil }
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
    private func prepareManager(operation: UInt) async throws -> NETunnelProviderManager {
        let target = manager ?? NETunnelProviderManager()

        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = AppGroup.tunnelBundleIdentifier
        // System Settings can outlive a failed connection. Keep the display
        // label neutral and leave the actual node inside the shared profile.
        proto.serverAddress = "Northwake"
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

    /// Capture the user's request immediately, before the next main-actor
    /// turn. A later Stop or another tap supersedes even a not-yet-started Task.
    func requestConnection(to id: UUID, store: ServerStore, member: UUID? = nil) {
        guard canChangeSelection else { return }
        let operation = launch.newOperation()
        let previous = store.selectedServerID
        let active = activeServerID
        let connected = isConnected
        Task { [weak self] in
            guard let self, self.launch.operation == operation, self.canChangeSelection,
                  self.isConnected == connected, self.activeServerID == active,
                  store.selectedServerID == previous else { return }
            await self.connect(to: id, store: store, request: operation, member: member)
        }
    }

    /// The saved selection changes only after the extension confirms this
    /// exact server and profile revision. Applying edits does not select a row.
    func connect(to id: UUID, store: ServerStore, automatic: LaunchSelection? = nil,
                 request: UInt? = nil, member: UUID? = nil) async {
        guard canChangeSelection else { return }
        let originalSelection = store.selectedServerID
        let wasConnected = isConnected
        guard request != nil || id == originalSelection || (wasConnected && activeServerID == id) else { return }
        let operation = request ?? launch.newOperation()
        let loaded = await loadManager()
        guard operation == launch.operation, !Task.isCancelled, canChangeSelection,
              originalSelection == store.selectedServerID, isConnected == wasConnected else { return }
        configurationIssue = nil
        guard loaded else {
            rejectConfiguration("Could not read the iOS VPN settings. Try again.",
                                "Не удалось прочитать настройки VPN в iOS. Попробуй ещё раз.")
            return
        }
        if let automatic {
            guard idle, store.settings.autoConnectOnLaunch, store.launchSelection == automatic else { return }
        }
        let choice = store.runnableSelection(for: id)
        var profile = store.xrayProfile(activeID: id)
        if let member {
            guard isConnected, activeServerID == id,
                  let group = store.group(withID: id), group.kind == .selector,
                  store.members(of: group).contains(where: { $0.id == member && $0.xraySupported }),
                  let index = profile.groups.firstIndex(where: { $0.id == id }) else {
                rejectSwitch()
                return
            }
            // Only the proposed configuration sees this pick until the
            // provider replies. The stored group remains the user's last pick.
            profile.groups[index].selectedID = member
        } else if choice == nil {
            rejectConfiguration("Choose an available server or group member.",
                                "Выбери доступный сервер или участника группы.")
            return
        }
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
        let proposal = Pending(change: change, operation: operation, key: key, store: store,
                               selectionBefore: originalSelection, remember: request != nil && member == nil,
                               member: member, cold: !isConnected)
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
                pending = proposal
                armDeadline(for: proposal)
                let request = TunnelRequest(.reload, revision: change.revision)
                try provider.sendProviderMessage(request.encoded()) { [weak self] data in
                    Task { @MainActor in
                        self?.finishSwitch(change, reply: data)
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
            let target = try await prepareManager(operation: operation)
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
            pending = proposal
            pendingServerID = id
            applied = nil
            try target.connection.startVPNTunnel(options: [
                TunnelProfile.launchRevision: change.revision.uuidString as NSString
            ])
        } catch {
            // A cancelled save can still install the profile in iOS. Read it
            // again on the next attempt instead of creating a duplicate.
            managerLoad = nil
            guard launch.operation == operation else { return }
            clearPendingSwitch()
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

    private func armDeadline(for intent: Pending) {
        guard switchDeadline == nil else { return }
        let change = intent.change
        switchDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            self?.finishSwitch(change, reply: nil)
        }
    }

    private func clearPendingSwitch() {
        switchDeadline?.cancel()
        switchDeadline = nil
        guard let intent = pending else { return }
        pending = nil
        pendingServerID = nil
        polling.invalidate()
        TunnelProfile.discard(intent.change.revision)
    }

    private func finishSwitch(_ change: TunnelSwitch, reply: Data?) {
        guard let intent = pending, intent.change == change, intent.operation == launch.operation else { return }
        guard let status = reply.flatMap(TunnelStatus.decode), change.accepted(status),
              let live = manager?.connection, live.status == .connected || live.status == .reasserting else {
            clearPendingSwitch()
            if intent.cold { hasProviderStatus = false }
            rejectSwitch()
            return
        }
        apply(status)
    }

    private func confirm(_ intent: Pending, status: TunnelStatus) {
        let store = intent.store
        let id = intent.change.serverID
        clearPendingSwitch()
        activeServerID = id
        activeRevision = intent.change.revision
        activeServerName = status.serverName
        applied = intent.key
        // A refresh may preserve the UUID while changing credentials, a group,
        // or a rule. Never let a delayed confirmation persist that replacement.
        if store.selectedServerID == intent.selectionBefore, AppliedKey(store: store, activeID: id) == intent.key {
            if let member = intent.member {
                store.setSelectedMember(member, groupID: id)
                applied = AppliedKey(store: store, activeID: id)
            } else if intent.remember, store.runnableSelection(for: id) != nil {
                store.select(id)
            }
        } else if intent.remember || intent.member != nil {
            applied = nil
            configurationIssue = (
                "The tunnel changed, but your list or settings changed too. Check the current server before saving your choice.",
                "Туннель переключился, но список или настройки успели измениться. Проверь текущий сервер и повтори выбор."
            )
        }
        if intent.cold, notifyOnConnect {
            NotificationManager.notify(title: "Connected", body: activeServerName)
        }
    }

    /// Pushes edited settings into the running tunnel. The core restarts on
    /// the new config; the tunnel itself stays up.
    func applyChanges(store: ServerStore) async {
        guard isConnected, let id = activeServerID else { return }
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
    #if NORTHWAKE_OFFLINE_TESTS
    private static func describe(_ error: Error) -> String { "Test connection failed." }
    #else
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

    #endif

    func disconnect() {
        launch.newOperation()
        configurationIssue = nil
        clearPendingSwitch()
        polling.stop()
        pendingServerID = nil
        if let connection = manager?.connection,
           connection.status != .disconnected, connection.status != .invalid {
            stopping = true
            state = .connecting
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

    #if !NORTHWAKE_OFFLINE_TESTS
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
        let response = await ProviderReply.read(timeout: .seconds(10)) { receive in
            try session.sendProviderMessage(TunnelRequest(.check, config: json).encoded(), responseHandler: receive)
        }
        guard isConnected, manager?.connection === session, session.status == .connected else { return .unavailable }
        guard let response, let status = TunnelStatus.decode(response) else { return .unavailable }
        if let error = status.checkError { return .failed(error) }
        return .ok
    }

    #endif

    // MARK: - State

    func syncState(from status: NEVPNStatus) {
        if status != .disconnected { launch.cancelAutomaticStart() }
        switch status {
        case .connected:
            guard !stopping else { return }
            let wasConnected = isConnected
            state = .connected
            if connectedSince == nil { connectedSince = Date() }
            if let pending, pending.cold { armDeadline(for: pending) }
            startPolling()
            if !wasConnected {
                hasProviderStatus = false
                notifyAfterStatus = notifyOnConnect && !switching
            }
        case .reasserting where switching:
            break
        case .disconnecting:
            // Settings can stop the VPN while an acknowledgement is in flight.
            // Retire that request even if iOS starts another session right away.
            launch.newOperation()
            stopping = true
            clearPendingSwitch()
            pendingServerID = nil
            polling.stop()
            state = .connecting
        case .connecting, .reasserting:
            if status == .connecting { stopping = false }
            state = .connecting
        case .disconnected, .invalid:
            let wasActive = (state == .connected || state == .connecting)
            stopping = false
            clearPendingSwitch()
            pendingServerID = nil
            polling.stop()
            connectedSince = nil
            activeServerID = nil
            activeRevision = nil
            let previousName = activeServerName
            activeServerName = ""
            applied = nil
            uplinkBytes = 0
            downlinkBytes = 0
            observation = [:]
            recovery = nil
            engineUnavailable = false
            hasProviderStatus = false
            notifyAfterStatus = false
            if let reason = readLastError(), wasActive {
                state = .failed(reason)
            } else {
                state = .disconnected
                if notifyOnConnect && wasActive {
                    NotificationManager.notify(title: "Disconnected", body: previousName)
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
            guard let status = TunnelStatus.decode(response) else {
                self?.hasProviderStatus = false
                return
            }
            self?.apply(status, includeLog: includeLog)
        }, missing: { [weak self] in
            self?.hasProviderStatus = false
        })
    }

    private func readStatus(includeLog: Bool) async -> Data? {
        guard let session = manager?.connection as? NETunnelProviderSession,
              session.status == .connected else { return nil }
        let request = TunnelRequest(.status, includeLog: includeLog)
        let response = await ProviderReply.read(timeout: .seconds(4)) { receive in
            try session.sendProviderMessage(request.encoded(), responseHandler: receive)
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
        hasProviderStatus = true
        engineUnavailable = !status.running
        coreVersion = status.coreVersion
        uplinkBytes = status.uplinkBytes
        downlinkBytes = status.downlinkBytes
        if includeLog, logs != status.log { logs = status.log }
        if let intent = pending {
            // A plain .connected notification alone contains no profile ID.
            // A matching status poll also settles a switch whose direct reply
            // is still in transit. An older status must never commit a pick.
            if intent.operation == launch.operation, intent.change.accepted(status) {
                confirm(intent, status: status)
            } else if intent.cold, status.running, status.revision != nil {
                clearPendingSwitch()
                rejectSwitch()
            }
        }
        if !switching {
            // A stopped engine can still identify its installed profile.
            // Keep it available for an explicit restart after an app relaunch.
            if activeServerID != status.serverID || activeRevision != status.revision { applied = nil }
            activeServerID = status.serverID
            activeRevision = status.revision
            activeServerName = status.serverName
        }
        if notifyAfterStatus && !switching && status.running {
            notifyAfterStatus = false
            if notifyOnConnect { NotificationManager.notify(title: "Connected", body: activeServerName) }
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
