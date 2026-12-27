import Foundation
import os

#if os(iOS) && NORTHWAKE_OFFLINE_TESTS
#error("Offline provider stubs must never be enabled in an iOS build")
#endif

#if !NORTHWAKE_OFFLINE_TESTS
import NetworkExtension
import Network
import XrayCore
#endif

/// The whole VPN. NetworkExtension creates a utun interface for us and hands
/// over its file descriptor; we give that descriptor to Xray-core, whose native
/// layer-3 `tun` inbound terminates TCP/UDP off the wire with its own gVisor
/// stack and dispatches every connection through the configured outbound.
///
/// There is no tun2socks, no local SOCKS hop and no second core: the packet
/// path is utun -> Xray -> server, entirely in this process.
///
/// Concurrency: NetworkExtension calls in on several queues, so every piece of
/// mutable state below is confined to `stateQueue`. Methods whose names end in
/// `Locked` must already be running on it.
final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {

    private let log = Logger(subsystem: "io.github.eg5or.northwake.ios", category: "tunnel")
    private let stateQueue = DispatchQueue(label: "io.github.eg5or.northwake.ios.tunnel.state")

    private var session = TunnelSession()
    private var startedAt: Date?
    private var lastError: String?
    /// Descriptor of the utun NetworkExtension gave us. Owned by the system —
    /// we hand it to Xray but never close it.
    private var tunFileDescriptor: Int32 = -1

    private var lifetime: UUID?
    private struct Reload {
        let session: TunnelSession
        let reply: (Data?) -> Void
    }
    private var pendingReload: Reload?
    private var routes = RouteApplication()
    private var installedNetwork = TunnelSession()
    private var restoreCore = false
    private var pathMonitor: NWPathMonitor?
    private var restartWorkItem: DispatchWorkItem?
    private var recovery = RecoveryPlan()
    private var notice: RecoveryNotice?

    // MARK: - Lifecycle

    override func startTunnel(options: [String: NSObject]?,
                              completionHandler: @escaping (Error?) -> Void) {
        let completion = UncheckedSendable(completionHandler)
        let id = UUID()
        stateQueue.sync {
            lifetime = id
            try? FileManager.default.removeItem(at: AppGroup.lastErrorURL)
            recovery = RecoveryPlan()
            notice = nil
        }
        let option = options?[TunnelProfile.launchRevision]
        let requested = (option as? String).flatMap(UUID.init(uuidString:))
        let invalid = option != nil && requested == nil
        Task {
            do {
                guard !invalid else { throw TunnelError.profile }
                let profile: TunnelProfile
                if let requested {
                    // On cold start XrayStart sets the asset directory before
                    // parsing geodata rules. The live check API cannot do that.
                    guard let next = try? TunnelProfile.staged(for: requested) else { throw TunnelError.profile }
                    profile = next
                } else {
                    // A launch from iOS Settings uses the last confirmed profile.
                    guard let saved = try? TunnelProfile.load() else { throw TunnelError.profile }
                    profile = saved
                }
                guard stateQueue.sync(execute: { lifetime == id }) else { throw CancellationError() }
                do {
                    try await setTunnelNetworkSettings(Self.makeNetworkSettings(profile.session))
                } catch {
                    throw TunnelError.settings
                }
                try stateQueue.sync {
                    guard lifetime == id else { throw CancellationError() }
                    guard let fd = Self.findUtunDescriptor() else { throw TunnelError.noTunDescriptor }
                    guard requested != nil ? profile.stillPending : profile.stillConfirmed() else {
                        throw TunnelError.profile
                    }
                    tunFileDescriptor = fd
                    try startCoreLocked(profile: profile, truncateLog: true)
                    if requested != nil {
                        do { try profile.commit() }
                        catch {
                            stopCoreLocked()
                            throw TunnelError.profile
                        }
                    }
                    session = profile.session
                    installedNetwork = session
                    startedAt = Date()
                    startPathMonitorLocked()
                }
                completion.value(nil)
            } catch {
                let failure = error as? TunnelError ?? .profile
                let current = stateQueue.sync {
                    guard lifetime == id else { return false }
                    let message = failure.localizedDescription
                    lastError = message
                    tunFileDescriptor = -1
                    lifetime = nil
                    try? Data(message.utf8).write(to: AppGroup.lastErrorURL, options: .atomic)
                    log.error("startTunnel: \(message, privacy: .public)")
                    return true
                }
                if let requested { TunnelProfile.discard(requested) }
                if current { completion.value(failure) }
                else { completion.value(CancellationError()) }
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason,
                             completionHandler: @escaping () -> Void) {
        log.info("stopTunnel: \(reason.rawValue, privacy: .public)")
        stateQueue.sync {
            lifetime = nil
            handleRecoveryLocked(.stop)
            pathMonitor?.cancel()
            pathMonitor = nil
            routes = RouteApplication()
            pendingReload?.reply(nil)
            pendingReload = nil
            restoreCore = false
            stopCoreLocked()
            startedAt = nil
            tunFileDescriptor = -1
        }
        completionHandler()
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        stateQueue.sync { handleRecoveryLocked(.sleep) }
        completionHandler()
    }

    override func wake() {
        stateQueue.async { [weak self] in self?.handleRecoveryLocked(.wake) }
    }

    // MARK: - Core control

    /// - Parameter truncateLog: only true for a fresh tunnel. A restart caused
    ///   by a network change would otherwise wipe the very lines explaining why
    ///   it happened.
    private func startCoreLocked(profile: TunnelProfile, truncateLog: Bool) throws {
        var error: NSError?
        if truncateLog {
            XrayPrepareLog(AppGroup.logURL.path, &error)
        }

        error = nil
        let started = XrayStart(profile.configJSON,
                                Int(tunFileDescriptor),
                                AppGroup.geoDirectory.path,
                                profile.session.maxMemoryMB,
                                &error)
        guard started else {
            throw TunnelError.core
        }
        lastError = nil
        log.info("xray \(XrayVersion(), privacy: .public) running")
    }

    private func stopCoreLocked() {
        var error: NSError?
        XrayStop(&error)
        if error != nil {
            log.error("Xray reported an error while stopping.")
        }
    }

    /// Never pick up an unconfirmed server switch during automatic recovery.
    /// Read and validate before touching a running engine.
    private func recoverCoreLocked() {
        guard let profile = try? TunnelProfile.load(),
              profile.session.revision == session.revision,
              profile.session.serverID == session.serverID,
              profile.session.sameNetwork(as: installedNetwork),
              Self.accepts(profile.configJSON) else {
            lastError = TunnelError.profile.localizedDescription
            return
        }
        reasserting = true
        defer { reasserting = false }
        stopCoreLocked()
        do {
            try startCoreLocked(profile: profile, truncateLog: false)
        } catch {
            lastError = TunnelError.core.localizedDescription
        }
    }

    private static func accepts(_ config: String) -> Bool {
        var error: NSError?
        return XrayCheckConfig(config, &error)
    }

    // MARK: - Network settings

    #if NORTHWAKE_OFFLINE_TESTS
    private static func makeNetworkSettings(_ session: TunnelSession) -> TunnelSession { session }
    #else
    private static func makeNetworkSettings(_ session: TunnelSession) -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: session.serverAddress)
        settings.mtu = NSNumber(value: session.mtu)

        // Benchmark/test-network range: no home or carrier network uses it, so
        // the interface address can never collide with the physical one.
        let ipv4 = NEIPv4Settings(addresses: ["198.18.0.1"], subnetMasks: ["255.255.255.0"])
        ipv4.includedRoutes = [NEIPv4Route.default()]
        // Keep only IPv4 literals from the active outbound graph outside
        // the tunnel. Unrelated subscription nodes get no device-wide route.
        ipv4.excludedRoutes = session.excludedAddresses
            .filter { !$0.contains(":") }
            .map { NEIPv4Route(destinationAddress: $0, subnetMask: "255.255.255.255") }
            + session.excludedRanges.compactMap(Self.ipv4Route)
        settings.ipv4Settings = ipv4

        if session.ipv6Enabled {
            let ipv6 = NEIPv6Settings(addresses: ["fd6e:a81b:704f:1211::1"],
                                      networkPrefixLengths: [64])
            ipv6.includedRoutes = [NEIPv6Route.default()]
            ipv6.excludedRoutes = session.excludedRanges.compactMap(Self.ipv6Route)
            settings.ipv6Settings = ipv6
        }

        let dns = NEDNSSettings(servers: session.dnsServers)
        // Empty match domain = "resolve everything through us", which is what
        // sends the queries into the tunnel where Xray's DNS outbound answers.
        dns.matchDomains = [""]
        settings.dnsSettings = dns

        return settings
    }
    #endif

    /// Serialize system changes. A superseded call can still install its
    /// settings, so remember that result and reconcile with the newest request.
    private func reconcileLocked(verified: TunnelProfile? = nil) {
        guard tunFileDescriptor >= 0, !routes.busy, !routes.exhausted else { return }
        let target = pendingReload?.session ?? session
        if !target.sameNetwork(as: installedNetwork) {
            guard let token = routes.begin() else { return }
            setTunnelNetworkSettings(Self.makeNetworkSettings(target)) { [weak self] error in
                let succeeded = error == nil
                self?.stateQueue.async { [weak self] in
                    guard let self, self.tunFileDescriptor >= 0 else { return }
                    switch self.routes.finish(token, succeeded: succeeded) {
                    case .stale:
                        return
                    case .applied:
                        self.installedNetwork = target
                    case .supersededFailure:
                        break
                    case .failed:
                        guard let pending = self.pendingReload else {
                            // Routes for a rejected or withdrawn profile are
                            // still installed. Never start the old engine on them.
                            guard let retry = self.routes.scheduleRestoreRetry() else {
                                self.lastError = TunnelError.settings.localizedDescription
                                self.handleRecoveryLocked(.reload)
                                self.notice = nil
                                return
                            }
                            self.stateQueue.asyncAfter(deadline: .now() + .milliseconds(500)) { [weak self] in
                                guard let self, self.routes.claimRestoreRetry(retry) else { return }
                                self.reconcileLocked()
                            }
                            return
                        }
                        self.pendingReload = nil
                        pending.reply(self.failureStatusLocked(.settings))
                    }
                    self.reconcileLocked()
                }
            }
            return
        }

        guard let pending = pendingReload else {
            if restoreCore {
                restoreCore = false
                recoverCoreLocked()
                handleRecoveryLocked(.reload)
            } else if let work = restartWorkItem {
                stateQueue.asyncAfter(deadline: .now() + 1, execute: work)
            }
            return
        }
        pendingReload = nil
        // A switch can be withdrawn from the app group before its cancellation
        // reaches this queue. Never stop the live core for an obsolete profile.
        let profile: TunnelProfile
        if let verified {
            profile = verified
        } else {
            guard let staged = try? TunnelProfile.staged(for: target.revision),
                  staged.session.serverID == target.serverID,
                  staged.session.sameNetwork(as: target), Self.accepts(staged.configJSON) else {
                pending.reply(failureStatusLocked(.profile))
                reconcileLocked()
                return
            }
            profile = staged
        }
        guard profile.stillPending else {
            pending.reply(failureStatusLocked(.profile))
            reconcileLocked()
            return
        }
        reasserting = true
        defer { reasserting = false }
        stopCoreLocked()
        do {
            try startCoreLocked(profile: profile, truncateLog: false)
            do { try profile.commit() }
            catch { throw TunnelError.profile }
            session = profile.session
            restoreCore = false
            handleRecoveryLocked(.reload)
            notice = nil
            pending.reply(currentStatusLocked(includeLog: false).encoded())
        } catch {
            stopCoreLocked()
            restoreCore = true
            pending.reply(failureStatusLocked(error as? TunnelError ?? .core))
            // The committed profile remains authoritative, even if a new
            // engine started successfully but could not be committed.
            reconcileLocked()
        }
    }

    private func failureStatusLocked(_ failure: TunnelError) -> Data {
        var status = currentStatusLocked(includeLog: false)
        status.running = false
        status.lastError = failure.localizedDescription
        return status.encoded()
    }

    #if NORTHWAKE_OFFLINE_TESTS
    private static func findUtunDescriptor() -> Int32? { 1 }
    private func startPathMonitorLocked() { handleRecoveryLocked(.path("fake-wifi")) }
    #else
    /// `a.b.c.d/len` as a route; nil for v6 or anything malformed.
    private static func ipv4Route(_ cidr: String) -> NEIPv4Route? {
        let parts = cidr.split(separator: "/")
        guard parts.count == 2, !cidr.contains(":"),
              let length = Int(parts[1]), (0...32).contains(length) else { return nil }
        let bits: UInt32 = length == 0 ? 0 : ~UInt32(0) << (32 - length)
        let mask = [24, 16, 8, 0].map { String((bits >> UInt32($0)) & 0xff) }.joined(separator: ".")
        return NEIPv4Route(destinationAddress: String(parts[0]), subnetMask: mask)
    }

    /// `prefix/len` as a route; nil for v4 or anything malformed.
    private static func ipv6Route(_ cidr: String) -> NEIPv6Route? {
        let parts = cidr.split(separator: "/")
        guard parts.count == 2, cidr.contains(":"),
              let length = Int(parts[1]), (0...128).contains(length) else { return nil }
        return NEIPv6Route(destinationAddress: String(parts[0]),
                           networkPrefixLength: NSNumber(value: length))
    }

    // MARK: - utun discovery

    /// Finds the descriptor of the utun socket NetworkExtension opened for this
    /// provider. There is no API for it, but that socket answers
    /// `getsockopt(SYSPROTO_CONTROL, UTUN_OPT_IFNAME)` with its interface name,
    /// which nothing else in the process does.
    private static func findUtunDescriptor() -> Int32? {
        let sysprotoControl: Int32 = 2
        let utunOptIfname: Int32 = 2
        var name = [CChar](repeating: 0, count: Int(IFNAMSIZ))

        for fd in Int32(0)...1024 {
            var length = socklen_t(name.count)
            guard getsockopt(fd, sysprotoControl, utunOptIfname, &name, &length) == 0 else {
                continue
            }
            let bytes = name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            if String(decoding: bytes, as: UTF8.self).hasPrefix("utun") { return fd }
        }
        return nil
    }

    // MARK: - Path monitoring

    private func startPathMonitorLocked() {
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            guard let self, let monitor, monitor === self.pathMonitor else { return }
            // Exclude the virtual interface: reapplying a route can itself
            // generate path callbacks. Never use an SSID as an identifier.
            let links = path.availableInterfaces.filter {
                ($0.type == .wifi || $0.type == .cellular || $0.type == .wiredEthernet)
                    && path.usesInterfaceType($0.type)
            }.map(\.name).sorted().joined(separator: ",")
            self.handleRecoveryLocked(.path(path.status == .satisfied ? links : nil))
        }
        monitor.start(queue: stateQueue)
    }
    #endif

    private func handleRecoveryLocked(_ event: RecoveryPlan.Event) {
        let action = recovery.receive(event)
        guard action != .idle else { return }
        restartWorkItem?.cancel()
        restartWorkItem = nil
        guard case let .schedule(reason) = action, let ticket = recovery.scheduledID else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.tunFileDescriptor >= 0, !self.routes.busy, !self.routes.exhausted,
                  self.pendingReload == nil,
                  self.recovery.claim(ticket) else { return }
            self.restartWorkItem = nil
            self.recoverCoreLocked()
            self.notice = RecoveryNotice(reason: reason, time: Date(),
                                         succeeded: self.lastError == nil && XrayIsRunning())
        }
        restartWorkItem = work
        // If a system call is outstanding its completion will resume this
        // work, unless the successful manual switch makes it unnecessary.
        reconcileLocked()
    }

    // MARK: - App messages

    override func handleAppMessage(_ messageData: Data,
                                   completionHandler: ((Data?) -> Void)?) {
        guard let request = TunnelRequest.decode(messageData) else {
            completionHandler?(nil)
            return
        }

        let completion = UncheckedSendable(completionHandler)
        stateQueue.async { [self] in
            var checkError: String?
            switch request.command {
            case .status:
                break
            case .reload:
                guard tunFileDescriptor >= 0 else { completion.value?(nil); return }
                // Reject late requests before replacing a newer in-flight
                // switch or cancelling a pending wake.
                guard let profile = try? TunnelProfile.staged(for: request.revision) else {
                    completion.value?(failureStatusLocked(.profile))
                    return
                }
                guard Self.accepts(profile.configJSON) else {
                    completion.value?(failureStatusLocked(.core))
                    return
                }
                // While network settings are in flight, a pending wake waits
                // behind them. Only committing the new profile consumes it.
                routes.supersede()
                pendingReload?.reply(nil)
                pendingReload = Reload(session: profile.session) { completion.value?($0) }
                reconcileLocked(verified: profile)
                return
            case .clearLog:
                var error: NSError?
                XrayPrepareLog(AppGroup.logURL.path, &error)
            case .check:
                if !Self.accepts(request.config ?? "") {
                    checkError = "The core refused this configuration. Check the protocol and transport settings."
                }
            }
            Self.capLog()
            var status = currentStatusLocked(includeLog: request.includeLog)
            status.checkError = checkError
            completion.value?(status.encoded())
        }
    }

    private func currentStatusLocked(includeLog: Bool) -> TunnelStatus {
        TunnelStatus(recovery: notice, running: XrayIsRunning() && session.sameNetwork(as: installedNetwork),
                     coreVersion: XrayVersion(),
                     serverName: session.serverName,
                     serverID: session.serverID, revision: session.revision,
                     uplinkBytes: XrayUplinkTotal(),
                     downlinkBytes: XrayDownlinkTotal(),
                     startedAt: startedAt,
                     lastError: lastError,
                     log: includeLog ? Self.logTail() : "",
                     observation: Self.observation())
    }

    /// The observatory's probe results, decoded from the bridge's JSON.
    private static func observation() -> [ObservedOutbound] {
        let json = XrayObservation()
        return (try? JSONDecoder().decode([ObservedOutbound].self, from: Data(json.utf8))) ?? []
    }

    /// Keeps the log from growing without bound at debug level. The core
    /// appends, so truncating under it simply starts the file over.
    private static func capLog(maxBytes: UInt64 = 4 << 20) {
        let attributes = try? FileManager.default.attributesOfItem(atPath: AppGroup.logURL.path)
        guard let size = attributes?[.size] as? UInt64, size > maxBytes else { return }
        var error: NSError?
        XrayPrepareLog(AppGroup.logURL.path, &error)
    }

    /// Last few KB of the core log. Provider messages travel over XPC, so we
    /// keep the payload small rather than shipping the whole file.
    private static func logTail(maxBytes: Int = 16_000) -> String {
        guard let handle = try? FileHandle(forReadingFrom: AppGroup.logURL) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let offset = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        try? handle.seek(toOffset: offset)
        let data = (try? handle.readToEnd()) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

/// Escape hatch for NetworkExtension's completion handlers: they are plain
/// non-`@Sendable` closures, but Apple documents them as callable from any
/// thread, so boxing them is the honest way to move them across a queue hop.
private struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

private enum TunnelError: LocalizedError {
    case noTunDescriptor, settings, profile, core

    var errorDescription: String? {
        switch self {
        case .noTunDescriptor: return "Could not find the tunnel interface descriptor."
        case .settings: return "Could not apply VPN network settings."
        case .profile: return "Could not apply VPN profile."
        case .core: return "Could not restart the VPN engine."
        }
    }
}
