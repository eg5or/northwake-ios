import Foundation
import Observation

#if NORTHWAKE_OFFLINE_TESTS && os(iOS)
#error("The offline subscription fixtures must not be used in an iOS build.")
#endif

/// Own iOS request policy while retaining the pinned Veil data model and parser.
/// One instance belongs to the store, including all of its windows.
@MainActor
@Observable
final class SubscriptionUpdates {
    #if NORTHWAKE_OFFLINE_TESTS
    let access = PanelPermissions(defaults: Fixture.preferences)
    #else
    let access = PanelPermissions()
    #endif

    enum Failure: Error {
        case deviceLimit, http(Int), noServers, changed, unreadable
    }

    struct ImportRedirect: Error {
        let issue: SubscriptionRedirectIssue
        let requestID: UUID?
    }

    /// The same intent is used for pasted links and existing sources. Changing
    /// the device policy or deleting and re-adding a source invalidates it.
    struct Intent: Equatable, Sendable {
        let link: String
        let id: UUID?
        let sendID: Bool
        let agent: String?
        let trusted: [String]
    }

    func intent(_ url: String, in store: ServerStore) -> Intent {
        let source = store.subscriptions.first { $0.url == url }
        let secure = PanelTransport.subscriptionURL(url)?.scheme?.lowercased() == "https"
        let sends = secure && (source?.sendHWID ?? store.settings.sendHwid) && source?.hwidStatus != .notSupported
        let trusted = source.map { access.approved(id: $0.id, url: url) } ?? []
        return Intent(link: url, id: source?.id, sendID: sends,
                      agent: secure ? (source?.userAgentOverride ?? store.settings.userAgentOverride) : nil,
                      trusted: trusted)
    }

    private func matches(_ intent: Intent, in store: ServerStore) -> Bool {
        guard self.intent(intent.link, in: store) == intent else { return false }
        guard let id = intent.id else { return true }
        return store.subscriptions.first { $0.id == id }?.url?.utf8.elementsEqual(intent.link.utf8) == true
    }

    /// Construct the initial request once. The transport builds a new request
    /// with no identifying headers on every approved change of origin.
    private func load(_ intent: Intent, additional: [String] = [],
                      current: @escaping PanelTransport.CurrentCheck) async throws -> SubscriptionFetcher.Result {
        guard let url = PanelTransport.subscriptionURL(intent.link), PanelTransport.origin(url) != nil
        else { throw PanelTransport.Failure.invalidLink }
        try Task.checkCancellation()
        guard current() else { throw Failure.changed }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: 20)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("no-cache", forHTTPHeaderField: "Pragma")
        if url.scheme?.lowercased() == "https" {
            request.setValue(DeviceInfo.userAgent(override: intent.agent), forHTTPHeaderField: "User-Agent")
            request.setValue(DeviceInfo.osName, forHTTPHeaderField: "X-Device-OS")
            request.setValue(DeviceInfo.osVersion, forHTTPHeaderField: "X-Ver-OS")
            request.setValue(DeviceInfo.model, forHTTPHeaderField: "X-Device-Model")
            if intent.sendID { request.setValue(DeviceID.hwid(for: intent.id), forHTTPHeaderField: "X-Hwid") }
        } else {
            request.setValue("Northwake", forHTTPHeaderField: "User-Agent")
        }
        #if NORTHWAKE_OFFLINE_TESTS
        let (data, response) = try await PanelTransport.read(request, trusted: intent.trusted + additional,
                                                             isCurrent: current,
                                                             transport: { try await Fixture.download($0) })
        #else
        let (data, response) = try await PanelTransport.read(request, trusted: intent.trusted + additional,
                                                             isCurrent: current)
        #endif
        let metadata = RemnawaveHeaders.parse(response.allHeaderFields)
        if metadata.hwidStatus == .maxDevicesReached { throw Failure.deviceLimit }
        guard (200..<300).contains(response.statusCode) else { throw Failure.http(response.statusCode) }
        let payload = try await Self.decode(data)
        guard !payload.servers.isEmpty else { throw Failure.noServers }
        return .init(payload: payload, metadata: metadata)
    }

    // Parsing large lists should not occupy the main actor during a refresh.
    private nonisolated static func decode(_ data: Data) async throws -> SubscriptionPayload {
        try Task.checkCancellation()
        guard let body = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
        else { throw Failure.unreadable }
        return BalancerGrouper.applied(to: SubscriptionPayloadParser.parse(body))
    }

    private func apply(_ result: SubscriptionFetcher.Result, intent: Intent, name: String,
                       in store: ServerStore) {
        let previousSelection = store.launchSelection
        store.addOrUpdateSubscription(name: name, url: intent.link,
                                      servers: result.servers, groups: result.payload.groups,
                                      metadata: result.metadata, format: result.payload.format,
                                      skipped: result.payload.skipped)
        store.reconcileSelection(after: previousSelection)
        if result.metadata.hwidStatus == .notSupported,
           let id = store.subscriptions.first(where: { $0.url == intent.link })?.id {
            store.mutateSubscription(id: id) { $0.sendHWID = false }
        }
    }

    func add(_ intent: Intent, name: String, approvals: [String], retryOf: UUID? = nil,
             importTask: Task<Void, Never>? = nil, store: ServerStore,
             unchanged: @escaping PanelTransport.CurrentCheck) async throws {
        guard !Task.isCancelled, unchanged(), matches(intent, in: store) else { throw Failure.changed }
        if !approvals.isEmpty, let id = intent.id {
            guard let retryOf, access.lastRequest(for: id) == retryOf else { throw Failure.changed }
        }
        let token = intent.id.flatMap { access.begin($0, url: intent.link, automatic: false) }
        if let id = intent.id, let token, let importTask {
            access.track(importTask, for: token, id: id)
        }
        defer {
            if let id = intent.id, let token { access.finish(token, id: id) }
        }
        let current: PanelTransport.CurrentCheck = { [weak self, weak store] in
            guard let self, let store, unchanged(), self.matches(intent, in: store) else { return false }
            guard let id = intent.id, let token else { return intent.id == nil }
            return self.access.active(token, id: id)
        }
        let result: SubscriptionFetcher.Result
        do {
            result = try await load(intent, additional: approvals, current: current)
        } catch let issue as SubscriptionRedirectIssue {
            guard !Task.isCancelled, current() else { throw Failure.changed }
            throw ImportRedirect(issue: issue, requestID: token)
        }
        try Task.checkCancellation()
        guard current() else { throw Failure.changed }
        let fallback = URL(string: intent.link)?.host ?? ""
        apply(result, intent: intent, name: name.isEmpty ? (result.profileTitle ?? fallback) : name, in: store)
        if !approvals.isEmpty, let id = store.subscriptions.first(where: { $0.url == intent.link })?.id {
            access.remember(intent.trusted + approvals, id: id, url: intent.link)
        }
    }

    /// Reserve the operation synchronously. A stop, revoke or later refresh
    /// cannot fall into a gap between approving a destination and retrying it.
    func approveAndRetry(_ issue: SubscriptionRedirectIssue, request: UUID,
                         source: Subscription, into store: ServerStore) {
        guard let link = source.url,
              store.subscriptions.contains(where: {
                  $0.id == source.id && $0.url?.utf8.elementsEqual(link.utf8) == true
              }),
              access.approve(issue, request: request, id: source.id, url: link) else { return }
        startRefresh(source, into: store)
    }

    @discardableResult
    func startRefresh(_ source: Subscription, into store: ServerStore,
                      automatic: Bool = false) -> Task<Bool, Never>? {
        guard !Task.isCancelled, !source.isManual, let url = source.url,
              let live = store.subscriptions.first(where: {
                  $0.id == source.id && $0.url?.utf8.elementsEqual(url.utf8) == true
              }),
              !automatic || (store.settings.autoUpdateSubscriptions && live.autoUpdate),
              let token = access.begin(live.id, url: url, automatic: automatic) else { return nil }
        let intent = intent(url, in: store)
        let task = Task { @MainActor in
            await self.performRefresh(live, intent: intent, token: token, into: store, automatic: automatic)
        }
        access.track(task, for: token, id: live.id)
        return task
    }

    @discardableResult
    func refresh(_ source: Subscription, into store: ServerStore, automatic: Bool = false) async -> Bool {
        guard let task = startRefresh(source, into: store, automatic: automatic) else { return false }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: { task.cancel() }
    }

    private func performRefresh(_ live: Subscription, intent: Intent, token: UUID,
                                into store: ServerStore, automatic: Bool) async -> Bool {
        let id = live.id
        defer { access.finish(token, id: id) }
        let current: PanelTransport.CurrentCheck = { [weak self, weak store] in
            guard let self, let store, self.access.active(token, id: id), intent.id == id,
                  self.matches(intent, in: store) else { return false }
            return !automatic || (store.settings.autoUpdateSubscriptions &&
                                  store.subscriptions.first(where: { $0.id == id })?.autoUpdate == true)
        }
        do {
            let result = try await load(intent, current: current)
            guard !Task.isCancelled, current() else { return false }
            let name = result.profileTitle ?? store.subscriptions.first(where: { $0.id == id })?.name ?? live.name
            apply(result, intent: intent, name: name, in: store)
            return true
        } catch {
            guard !Task.isCancelled, current() else { return false }
            if let issue = error as? SubscriptionRedirectIssue {
                access.finish(token, id: id, issue: issue)
            } else if case Failure.deviceLimit = error {
                store.mutateSubscription(id: id) { $0.hwidStatus = .maxDevicesReached }
            }
            return false
        }
    }

    func refreshDue(_ store: ServerStore) async {
        guard store.settings.autoUpdateSubscriptions else { return }
        for id in store.subscriptions.map(\.id) {
            guard !Task.isCancelled, store.settings.autoUpdateSubscriptions else { return }
            guard let source = store.subscriptions.first(where: { $0.id == id }),
                  source.autoUpdate, !source.isManual else { continue }
            let interval = source.refreshInterval(defaultHours: store.settings.autoUpdateIntervalHours)
            if let last = source.lastUpdated, Date().timeIntervalSince(last) < interval { continue }
            await refresh(source, into: store, automatic: true)
        }
    }

    func refreshAll(_ store: ServerStore) async {
        let tasks = store.subscriptions.compactMap { startRefresh($0, into: store) }
        await withTaskCancellationHandler {
            for task in tasks { _ = await task.value }
        } onCancel: {
            for task in tasks { task.cancel() }
        }
    }

    func forget(_ id: UUID, in store: ServerStore, tunnel: TunnelController) {
        guard let source = store.subscriptions.first(where: { $0.id == id }),
              !tunnel.uses(source, in: store) else { return }
        let previousSelection = store.launchSelection
        access.revoke(id)
        store.removeSubscription(id: id)
        store.reconcileSelection(after: previousSelection)
    }
}
