import Foundation

/// Deliberately carries no node names, URLs, credentials or profile data.
enum RouteTargetError: LocalizedError, Equatable, Sendable {
    case rule, dns

    var english: String {
        switch self {
        case .rule:
            return "A routing rule points to an unavailable exit. Choose another server or group in Rules."
        case .dns:
            return "A DNS server uses an unavailable exit. Choose another route in DNS settings."
        }
    }

    var russian: String {
        switch self {
        case .rule:
            return "Сервер или группа для правила маршрутизации недоступны. Выбери другой выход в правилах."
        case .dns:
            return "Для DNS выбран недоступный выход. Измени маршрут в настройках DNS."
        }
    }

    var errorDescription: String? {
        Locale.preferredLanguages.first?.hasPrefix("ru") == true ? russian : english
    }
}

/// Check an explicit exit against the same expanded graph used by the renderer.
/// Missing destinations must never silently use the default VPN server.
struct RouteTargetPolicy {
    enum Target {
        case server(UUID), group(UUID), malformed
    }

    enum Use: Hashable {
        case rule(Int), dns(String)
    }

    struct Group {
        let members: [UUID]
        /// Only manual selectors pin a member. An automatic pool may lose nodes.
        let pin: UUID?
    }

    let supported: [UUID: Bool]
    let groups: [UUID: Group]

    func permits(_ target: Target) -> Bool {
        let id: UUID
        switch target {
        case .malformed: return false
        case .server(let key):
            if supported[key] == true { return true }
            // A balancer's server ID may resolve to its derived group.
            id = key
        case .group(let key): id = key
        }
        guard let group = groups[id] else { return false }

        // Xray flattens nested groups, applying only the outer selector.
        // An existing server shadows a nested group even if unsupported.
        var pending = group.members
        var visited = Set<UUID>()
        while let member = pending.popLast() {
            guard visited.insert(member).inserted else { continue }
            if let runnable = supported[member] {
                if runnable && (group.pin == nil || group.pin == member) { return true }
            } else if let nested = groups[member] {
                pending.append(contentsOf: nested.members)
            }
        }
        return false
    }

    /// Check only destinations actually used in this build. A disabled rule,
    /// unsupported matcher or unused DNS entry must not break a good tunnel.
    func validate(_ targets: [(Use, Target)], rendered: () throws -> Set<Use>) throws {
        let missing = targets.compactMap { permits($0.1) ? nil : $0.0 }
        guard !missing.isEmpty else { return }
        let used = try rendered()
        for use in missing where used.contains(use) {
            switch use {
            case .rule: throw RouteTargetError.rule
            case .dns: throw RouteTargetError.dns
            }
        }
    }
}
