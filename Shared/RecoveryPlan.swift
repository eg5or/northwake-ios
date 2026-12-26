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

    mutating func receive(_ event: Event) -> Action {
        guard !stopped else { return .idle }
        switch event {
        case .stop:
            stopped = true
            return .cancel
        case .sleep:
            asleep = true
            wakePending = true
            return .cancel
        case .wake:
            guard asleep else { return .idle }
            asleep = false
        case .reload:
            // A user-selected server supersedes any pending automatic recovery.
            wakePending = asleep
            return .cancel
        case .path(let newRoute):
            let changed = route != newRoute
            route = newRoute
            defer { firstPath = false }
            guard newRoute != nil else { return .cancel }
            guard changed, !asleep, !firstPath || wakePending else { return .idle }
        }
        guard route != nil else { return .idle }
        if wakePending {
            wakePending = false
            return .schedule(.wake)
        }
        return .schedule(.handover)
    }
}
