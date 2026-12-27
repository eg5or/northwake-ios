import Foundation

/// A selector's ID alone is insufficient. A refresh can clear its selected
/// member and the Xray builder would then use the first remaining member.
enum LaunchSelection: Equatable {
    case server(UUID)
    case selector(UUID, member: UUID)
    case automatic(UUID)

    var id: UUID {
        switch self {
        case .server(let id), .selector(let id, _), .automatic(let id): return id
        }
    }

    static func group(_ id: UUID, automatic: Bool, selected: UUID?,
                      runnable: [UUID]) -> Self? {
        guard let first = runnable.first else { return nil }
        if automatic { return .automatic(id) }
        // A new manual group without a pick defaults to its first usable node.
        // An explicit choice that disappeared must never take that fallback.
        let member = selected ?? first
        guard runnable.contains(member) else { return nil }
        return .selector(id, member: member)
    }

    /// A source needed by an active selector or automatic pool is in use
    /// even if the group itself lives outside that subscription.
    static func depends(on source: Set<UUID>, roots: [UUID], members: (UUID) -> [UUID]) -> Bool {
        var seen = Set<UUID>()
        var queue = roots
        while let id = queue.popLast() {
            if source.contains(id) { return true }
            guard seen.insert(id).inserted else { continue }
            queue.append(contentsOf: members(id))
        }
        return false
    }

    enum Repair: Equatable { case keep, clear, restore(UUID) }

    func afterUpdate(selectedID: UUID?, current: Self?,
                     canRestore: (UUID) -> Bool) -> Repair {
        guard selectedID == id, current != self else { return .keep }
        if case .selector(_, let member) = self, canRestore(member) {
            return .restore(member)
        }
        return .clear
    }
}

/// A hold may outlast a connection attempt. Connect and stop never change
/// into one another, and a newer request from another window takes priority.
struct ShieldIntent: Equatable {
    enum Action: Equatable {
        case connect(LaunchSelection)
        case stop
    }

    let action: Action
    let operation: UInt

    func confirmed(against current: Self?) -> Action? {
        current == self ? action : nil
    }
}

/// Shared by all windows. A foreground transition can refresh data but never
/// grants a second automatic connection, even if a manual attempt has ended.
struct LaunchPolicy {
    private var started = false
    private var refreshing = false
    private var wasBackgrounded = false
    private var allowed = true
    private var initial: LaunchSelection?
    private(set) var operation: UInt = 0

    mutating func beginBootstrap(_ selection: LaunchSelection?) -> Bool {
        guard !started else { return false }
        started = true
        refreshing = true
        initial = selection
        return true
    }

    mutating func enteredBackground() { wasBackgrounded = true }

    mutating func beginForegroundRefresh() -> Bool {
        guard wasBackgrounded else { return false }
        wasBackgrounded = false
        guard started, !refreshing else { return false }
        refreshing = true
        return true
    }

    mutating func finishRefresh() { refreshing = false }

    /// Any connection the app observed during bootstrap, or a manual change
    /// of selection, permanently retires the launch request.
    mutating func cancelAutomaticStart() { allowed = false }

    @discardableResult
    mutating func newOperation() -> UInt {
        cancelAutomaticStart()
        operation &+= 1
        return operation
    }

    mutating func takeAutomaticStart(current: LaunchSelection?, idle: Bool) -> LaunchSelection? {
        defer { allowed = false }
        guard allowed, idle, let initial, current == initial else { return nil }
        return initial
    }
}
