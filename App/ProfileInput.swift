import Foundation

/// Turns what the store knows into what the tunnel runs.
extension ServerStore {

    /// The Xray profile for connecting to `activeID` — a server or a group.
    func xrayProfile(activeID: UUID?) -> XrayProfile {
        var profile = XrayProfile()
        profile.servers = allServers
        profile.groups = OutboundGraph.allGroups(own: settings.serverGroups,
                                                 declared: declaredGroups)
        profile.activeID = activeID
        profile.rules = settings.effectiveRoutingRules
        profile.dns = settings.dns
        profile.inbound = .tun(name: "utun9", mtu: settings.tunnelMTU)
        profile.logLevel = settings.logLevel.rawValue
        profile.logFile = AppGroup.logURL.path
        profile.stats = true
        profile.ipv6 = settings.ipv6Enabled
        profile.hasGeoAssets = GeoAssetManager.shared.hasAssets
        return profile
    }

    /// Network parameters packaged with the engine configuration.
    func tunnelSession(for activeID: UUID?, profile: XrayProfile) -> TunnelSession {
        var session = TunnelSession()
        let picked = server(withID: activeID)
        // The builder expands balancers and resolves selectors, routing rules
        // and DNS detours. Never install a host route for an unrelated node.
        let referenced = RouteExclusions.referencedServers(profile)
        session.serverName = picked?.name ?? ""
        session.serverAddress = referenced.first?.address ?? "127.0.0.1"
        session.mtu = settings.tunnelMTU
        session.ipv6Enabled = settings.ipv6Enabled
        session.dnsServers = settings.effectiveDNSServers
        session.maxMemoryMB = 48
        session.excludedAddresses = RouteExclusions.ipv4Hosts(referenced.map(\.address))
        if settings.routingPreset.bypassesLAN {
            // Loopback never leaves the device, so there is nothing to exclude.
            let lan = RoutingPreset.privateCIDRs.filter { !$0.hasPrefix("127.") && $0 != "::1/128" }
            let overrides = settings.customRules.flatMap { rule -> [String] in
                // Only addressed user rules precede the preset's LAN guard.
                // Match the conditions Xray can actually render on iOS.
                guard rule.enabled, rule.target != .direct, rule.direction == .destination,
                      !rule.ips.isEmpty, !rule.needsProcessMatching, !rule.invert,
                      rule.clashMode.isEmpty, rule.ruleSets.isEmpty,
                      rule.protocols.isEmpty || rule.protocols.contains(where: {
                          XrayProfileBuilder.xrayProtocols.contains($0.lowercased())
                      }),
                      rule.domains.isEmpty || !XrayProfileBuilder.xrayDomains(
                          rule.domains, hasGeoAssets: profile.hasGeoAssets).isEmpty else { return [] }
                return XrayProfileBuilder.xrayIPs(rule.ips, hasGeoAssets: profile.hasGeoAssets)
            }
            session.excludedRanges = RouteExclusions.lanRanges(lan, overriding: overrides)
        }
        return session
    }

    /// Whether anything that will be built names the geo databases.
    var routingNeedsGeoAssets: Bool {
        let rules = settings.customRules + settings.routingPreset.builtInRules(blockAds: settings.blockAds)
        let dnsDomains = settings.dns.rules.flatMap(\.domains)
        return rules.contains { rule in
            rule.domains.contains { $0.lowercased().hasPrefix("geosite:") }
                || rule.ips.contains { $0.lowercased().hasPrefix("geoip:") }
        } || dnsDomains.contains { $0.lowercased().hasPrefix("geosite:") }
    }
}

extension RouteExclusions {
    static func referencedServers(_ input: XrayProfile) -> [ProxyConfig] {
        var profile = input
        if input.dns.enabled {
            // The upstream builder emits detour routes even for a resolver
            // that never appears in dns.servers. Ignore its detour only in
            // this analysis, without changing the saved or rendered profile.
            var dns = input.dns.sanitized()
            var used: Set<String> = [dns.finalTag]
            for rule in dns.rules where rule.enabled && !rule.reject && !rule.invert {
                if !XrayProfileBuilder.xrayDomains(rule.domains, hasGeoAssets: input.hasGeoAssets).isEmpty {
                    used.insert(rule.serverTag)
                }
            }
            for i in dns.servers.indices where !used.contains(dns.servers[i].tag) {
                dns.servers[i].detour = ""
            }
            profile.dns = dns
        }
        return XrayProfileBuilder.referencedServers(profile)
    }
}

// MARK: - Groups as the list sees them

extension ServerStore {

    /// The group with this id, the user's or a panel's.
    func group(withID id: UUID?) -> ServerGroup? {
        guard let id else { return nil }
        return allGroups.first { $0.id == id }
    }

    /// Whether the group belongs to the user, rather than to a panel that
    /// would bring it straight back on the next refresh.
    func isOwnGroup(_ id: UUID) -> Bool {
        settings.serverGroups.contains { $0.id == id }
    }

    /// A group's members, in its own order, as servers.
    func members(of group: ServerGroup) -> [ProxyConfig] {
        let servers = allServers
        return group.memberIDs.compactMap { id in servers.first { $0.id == id } }
    }

    /// Snapshot the member too, before a subscription replaces its groups.
    var launchSelection: LaunchSelection? { runnableSelection(for: selectedServerID) }

    func runnableSelection(for id: UUID?) -> LaunchSelection? {
        guard let id else { return nil }
        if let group = group(withID: id) {
            let ids = members(of: group).filter(\.xraySupported).map(\.id)
            return .group(id, automatic: group.kind == .urltest, selected: group.selectedID,
                          runnable: ids)
        }
        guard let server = server(withID: id),
              server.xraySupported || server.alternates?.contains(where: \.xraySupported) == true
        else { return nil }
        return .server(id)
    }

    func canRun(_ id: UUID?) -> Bool { runnableSelection(for: id) != nil }

    /// Called synchronously around a store update. The upstream reconciler can
    /// keep the group UUID but reset its selected member to nil or a new default.
    func reconcileSelection(after previous: LaunchSelection?) {
        guard let previous else { return }
        let repair = previous.afterUpdate(selectedID: selectedServerID, current: launchSelection) { member in
            guard let group = group(withID: previous.id), group.kind == .selector else { return false }
            return members(of: group).contains { $0.id == member && $0.xraySupported }
        }
        switch repair {
        case .keep: break
        case .restore(let member): setSelectedMember(member, groupID: previous.id)
        case .clear:
            selectedServerID = nil
            settings.lastSelectedServerID = nil
            save()
        }
    }
}

extension ServerStore {

    /// Points a manual group at one of its members, wherever the group lives.
    func setSelectedMember(_ memberID: UUID?, groupID: UUID) {
        if let index = settings.serverGroups.firstIndex(where: { $0.id == groupID }) {
            settings.serverGroups[index].selectedID = memberID
            save()
            return
        }
        guard let sub = subscriptions.first(where: { $0.declaredGroups.contains { $0.id == groupID } })
        else { return }
        mutateSubscription(id: sub.id) { sub in
            guard var groups = sub.groups,
                  let index = groups.firstIndex(where: { $0.id == groupID }) else { return }
            groups[index].selectedID = memberID
            sub.groups = groups
        }
    }
}
