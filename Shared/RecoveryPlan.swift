import Foundation

/// Only aggregate session data crosses IPC. Never send SSIDs or addresses.
enum RecoveryReason: String, Codable {
    case wake, handover
}

struct RecoveryNotice: Codable, Equatable {
    let reason: RecoveryReason
    let time: Date
    let succeeded: Bool
}

// Northwake • only driven from PacketTunnelProvider's serial queue.
// No timers, URLs, credentials or state survive a disconnected tunnel.
struct RecoveryPlan {
    enum Event {
        case path(String?) // nil means iOS has no usable path
        case sleep
        case wake
        case reload
        case stop
    }

    enum Action: Equatable {
        case idle
        case cancel
        case schedule(RecoveryReason)
    }

    private var firstPath = true
    private var route: String?
    private var asleep = false
    private var wakePending = false
    private var stopped = false
    private(set) var scheduledID: UUID?

    // DispatchWorkItem cancellation is best effort. A cancelled callback must
    // neither restart the tunnel nor consume the next wake notification.
    mutating func claim(_ id: UUID) -> Bool {
        guard scheduledID == id else { return false }
        scheduledID = nil
        wakePending = false
        return true
    }

    mutating func receive(_ event: Event) -> Action {
        guard !stopped else { return .idle }
        switch event {
        case .stop:
            stopped = true
            scheduledID = nil
            return .cancel
        case .sleep:
            asleep = true
            wakePending = true
            scheduledID = nil
            return .cancel
        case .wake:
            guard asleep else { return .idle }
            asleep = false
        case .reload:
            // A user-selected server supersedes any pending automatic recovery.
            wakePending = asleep
            scheduledID = nil
            return .cancel
        case .path(let links):
            // A satisfied path listing only the tunnel has no physical link yet.
            let newRoute = links.flatMap { $0.isEmpty ? nil : $0 }
            let changed = route != newRoute
            route = newRoute
            defer { firstPath = false }
            guard newRoute != nil else {
                scheduledID = nil
                return .cancel
            }
            guard changed, !asleep, !firstPath || wakePending else { return .idle }
        }
        guard route != nil else { return .idle }
        // Preserve the wake reason until the delayed restart actually runs.
        scheduledID = UUID()
        return .schedule(wakePending ? .wake : .handover)
    }
}

/// NetworkExtension cannot cancel a submitted settings change. Keep at most
/// one call in flight and reconcile the latest request when it returns.
struct RouteApplication {
    enum Result: Equatable {
        case stale                 // Already completed or another tunnel.
        case applied               // Even a superseded call changed the OS.
        case supersededFailure     // Leave the newer request alone.
        case failed
    }

    private var desired = UUID()
    private var submitted: UUID?
    var busy: Bool { submitted != nil }

    mutating func supersede() { desired = UUID() }

    mutating func begin() -> UUID? {
        guard !busy else { return nil }
        desired = UUID()
        submitted = desired
        return desired
    }

    mutating func finish(_ id: UUID, succeeded: Bool) -> Result {
        guard submitted == id else { return .stale }
        submitted = nil
        if succeeded { return .applied }
        return desired == id ? .failed : .supersededFailure
    }
}
