import Foundation

/// Renders the outbound graph into the Xray configuration the tunnel provider
/// boots from, and drops it in the shared container.
///
/// The iOS config differs from the desktop one in its inbound: instead of local
/// SOCKS/HTTP listeners it uses Xray's native layer-3 `tun` inbound, which reads
/// the descriptor NetworkExtension handed us. The outbounds, the transports and
/// Reality are built by the same code as on the Mac.
enum TunnelConfigWriter {

    /// Builds the config + session sidecar and writes both to the app group.
    @discardableResult
    static func write(profile: XrayProfile, session: TunnelSession) throws -> String {
        try validateRouteTargets(profile)
        let json = try XrayProfileBuilder.jsonString(profile)
        try Data(json.utf8).write(to: AppGroup.configURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try session.write()
        return json
    }

    /// Runs before either app-group file is touched. Only build a diagnostic
    /// copy if a named target is missing, never on a healthy configuration.
    static func validateRouteTargets(_ profile: XrayProfile) throws {
        typealias Target = RouteTargetPolicy.Target
        typealias Use = RouteTargetPolicy.Use

        func explicit(_ target: RuleTarget) -> Target? {
            switch target {
            case .server(let id): return .server(id)
            case .group(let id): return .group(id)
            case .proxy, .direct, .block: return nil
            }
        }

        var targets: [(Use, Target)] = []
        for (index, rule) in profile.rules.enumerated() where rule.enabled {
            if let target = explicit(rule.target) { targets.append((.rule(index), target)) }
        }
        if profile.dns.enabled {
            for entry in profile.dns.sanitized().servers {
                guard entry.tag != DNSSettings.Builtin.bootstrap, entry.kind.needsServer,
                      entry.kind != .tls else { continue }
                if let route = OutboundGraph.target(forTag: entry.detour) {
                    if let target = explicit(route) { targets.append((.dns(entry.tag), target)) }
                } else if entry.detour.hasPrefix("srv-") || entry.detour.hasPrefix("grp-") {
                    targets.append((.dns(entry.tag), .malformed))
                }
            }
        }
        guard !targets.isEmpty else { return }

        let graph = OutboundGraph.expand(profile.servers, groups: profile.groups)
        let policy = RouteTargetPolicy(
            supported: Dictionary(graph.servers.map { ($0.id, $0.xraySupported) },
                                  uniquingKeysWith: { first, _ in first }),
            groups: Dictionary(graph.groups.map { group in
                let pin = group.kind == .selector ? group.selectedID : nil
                return (group.id, RouteTargetPolicy.Group(members: group.memberIDs, pin: pin))
            }, uniquingKeysWith: { first, _ in first })
        )
        try policy.validate(targets) {
            // Let XrayProfileBuilder decide which matchers and resolvers survive.
            // Temporary numeric tags distinguish unnamed or duplicate rules.
            var probe = profile
            for index in probe.rules.indices { probe.rules[index].name = String(index) }
            let config = try XrayProfileBuilder.build(probe)
            let routing = config["routing"] as? [String: Any]
            let rules = routing?["rules"] as? [[String: Any]] ?? []
            var used = Set<Use>()
            for rule in rules {
                if let tag = rule["ruleTag"] as? String, let index = Int(tag) {
                    used.insert(.rule(index))
                }
            }
            // The builder can emit a routing entry for a resolver that is not
            // in dns.servers. Only the latter can actually receive a query.
            let dns = config["dns"] as? [String: Any]
            for case let resolver as [String: Any] in dns?["servers"] as? [Any] ?? [] {
                if let tag = resolver["tag"] as? String, tag.hasPrefix("dns-") {
                    used.insert(.dns(String(tag.dropFirst(4))))
                }
            }
            return used
        }
    }

    /// Reads back the config the extension should boot.
    static func loadConfig() throws -> String {
        let data = try Data(contentsOf: AppGroup.configURL)
        return String(decoding: data, as: UTF8.self)
    }
}
