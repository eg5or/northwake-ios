import CryptoKit
import Foundation
import Observation

/// An approval belongs to a particular subscription and URL. Only a digest of
/// the source URL and the approved HTTPS origins are saved in local preferences.
/// The redirect path, query and pending decisions stay out of preferences.
@MainActor
@Observable
final class PanelPermissions {
    private struct Grant: Codable {
        let source: Data
        var origins: [String]
    }

    private static let key = "northwake.subscriptionOrigins.v1"
    private let defaults: UserDefaults
    private var grants: [UUID: Grant]
    private(set) var issues: [UUID: SubscriptionRedirectIssue] = [:]
    // Every window observes the same request. Retain the identity of the
    // last response so an old Allow button cannot approve a later redirect.
    private var current: [UUID: UUID] = [:]
    private var latest: [UUID: UUID] = [:]
    @ObservationIgnored private var stopWork: [UUID: @Sendable () -> Void] = [:]
    @ObservationIgnored private var pendingSource: [UUID: Data] = [:]
    @ObservationIgnored private var recent: [UUID: ContinuousClock.Instant] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        grants = defaults.data(forKey: Self.key).flatMap {
            try? JSONDecoder().decode([UUID: Grant].self, from: $0)
        } ?? [:]
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(grants) {
            defaults.set(data, forKey: Self.key)
        } else {
            defaults.removeObject(forKey: Self.key)
        }
    }

    static func valid(_ destination: String) -> Bool {
        guard let url = URL(string: destination, encodingInvalidCharacters: false),
              url.scheme == "https", let canonical = PanelTransport.origin(url) else { return false }
        return canonical.utf8.elementsEqual(destination.utf8)
    }

    static func destination(for issue: SubscriptionRedirectIssue, url: String) -> String? {
        guard case .approvalRequired(let origin, let target) = issue,
              let source = PanelTransport.subscriptionURL(url),
              PanelTransport.origin(source) == origin, origin != target, valid(target)
        else { return nil }
        return target
    }

    func approved(id: UUID, url: String) -> [String] {
        guard let grant = grants[id], grant.source == Data(SHA256.hash(data: Data(url.utf8))) else { return [] }
        return grant.origins.filter { Self.valid($0) }
    }

    /// Imports remember choices only after a working profile has been parsed.
    func remember(_ approved: [String], id: UUID, url: String) {
        let allowed = approved.filter { Self.valid($0) }
        guard !allowed.isEmpty else { return }
        grants[id] = Grant(source: Data(SHA256.hash(data: Data(url.utf8))), origins: allowed)
        issues[id] = nil
        pendingSource[id] = nil
        persist()
    }

    func approve(_ issue: SubscriptionRedirectIssue, request: UUID, id: UUID, url: String) -> Bool {
        guard latest[id] == request, current[id] == nil, issues[id] == issue,
              pendingSource[id] == Data(SHA256.hash(data: Data(url.utf8))),
              let target = Self.destination(for: issue, url: url) else { return false }
        var allowed = approved(id: id, url: url)
        if !allowed.contains(target) { allowed.append(target) }
        remember(allowed, id: id, url: url)
        return true
    }

    func revoke(_ id: UUID) {
        if let token = current[id] { cancel(token, id: id) }
        latest[id] = nil
        pendingSource[id] = nil
        issues[id] = nil
        grants[id] = nil
        persist()
    }

    /// A manual request supersedes older work. Foreground refreshes must
    /// neither compete with it nor repeatedly attempt a pending redirect.
    func begin(_ id: UUID, url: String, automatic: Bool, now: ContinuousClock.Instant = .now) -> UUID? {
        if automatic {
            guard current[id] == nil, issues[id] == nil else { return nil }
            if let last = recent[id], last.duration(to: now) < .seconds(60) { return nil }
        }
        stopWork.removeValue(forKey: id)?()
        let request = UUID()
        recent[id] = now
        latest[id] = request
        current[id] = request
        pendingSource[id] = Data(SHA256.hash(data: Data(url.utf8)))
        issues[id] = nil
        return request
    }

    func requestID(for id: UUID) -> UUID? { current[id] }
    func lastRequest(for id: UUID) -> UUID? { latest[id] }
    func active(_ token: UUID, id: UUID) -> Bool { current[id] == token }

    func track<Value: Sendable>(_ task: Task<Value, Never>, for token: UUID, id: UUID) {
        guard active(token, id: id) else { task.cancel(); return }
        stopWork[id] = { task.cancel() }
    }

    /// The caller must pass the request shown by its button. A stale menu
    /// must never cancel a newer operation or revoke standing permissions.
    func cancel(_ token: UUID, id: UUID, now: ContinuousClock.Instant = .now) {
        guard active(token, id: id) else { return }
        current[id] = nil
        latest[id] = nil
        pendingSource[id] = nil
        issues[id] = nil
        recent[id] = now
        stopWork.removeValue(forKey: id)?()
    }

    func finish(_ token: UUID, id: UUID, issue: SubscriptionRedirectIssue? = nil) {
        guard active(token, id: id) else { return }
        current[id] = nil
        stopWork[id] = nil
        issues[id] = issue
        if issue == nil { pendingSource[id] = nil }
    }
}
