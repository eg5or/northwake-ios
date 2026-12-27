import Foundation

private func expectProfileFailure(_ operation: () throws -> Void) {
    do {
        try operation()
        preconditionFailure("An invalid or superseded profile was accepted")
    } catch { }
}

func checkTunnelProfile() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    func make(_ name: String, _ address: String) -> TunnelProfile {
        var session = TunnelSession()
        session.serverID = UUID()
        session.revision = UUID()
        session.serverName = name
        session.dnsServers = [address]
        return TunnelProfile(session: session, configJSON: "{\"fixture\":\"\(name)\"}")
    }
    let a = make("A", "192.0.2.1")
    let b = make("B", "192.0.2.2")
    let c = make("C", "192.0.2.3")
    func expectActive(_ expected: TunnelProfile) throws {
        let loaded = try TunnelProfile.load(in: dir)
        precondition(loaded.session.serverID == expected.session.serverID)
        precondition(loaded.session.revision == expected.session.revision)
        precondition(loaded.session.dnsServers == expected.session.dnsServers)
        precondition(loaded.configJSON == expected.configJSON)
    }

    let legacyConfig = dir.appendingPathComponent("xray-config.json")
    let legacySession = dir.appendingPathComponent("session.json")
    try Data("fixture".utf8).write(to: legacyConfig)
    expectProfileFailure { _ = try TunnelProfile.load(in: dir) }
    try Data(#"{"serverName":"Legacy","mtu":1280}"#.utf8).write(to: legacySession)
    let old = try TunnelProfile.load(in: dir)
    precondition(old.session.serverName == "Legacy" && old.session.mtu == 1280)
    precondition(old.session.revision == nil && old.configJSON == "fixture")
    try a.commit(in: dir)
    try expectActive(a)
    precondition(!FileManager.default.fileExists(atPath: legacySession.path))
    precondition(!FileManager.default.fileExists(atPath: legacyConfig.path))
    print("PASS read a complete legacy session and migrate to one atomic profile")

    try b.stage(in: dir)
    let stagedB = try TunnelProfile.staged(for: b.session.revision, in: dir)
    expectProfileFailure { try b.stage(in: dir) }
    try expectActive(a)
    expectProfileFailure { _ = try TunnelProfile.staged(for: UUID(), in: dir) }
    expectProfileFailure { _ = try TunnelProfile.staged(for: nil, in: dir) }
    try c.stage(in: dir)
    expectProfileFailure { try stagedB.commit(in: dir) }
    TunnelProfile.discard(b.session.revision!, in: dir)
    let stagedC = try TunnelProfile.staged(for: c.session.revision, in: dir)
    try expectActive(a)
    try stagedC.commit(in: dir)
    expectProfileFailure { try stagedC.commit(in: dir) }
    expectProfileFailure { _ = try TunnelProfile.staged(for: c.session.revision, in: dir) }
    TunnelProfile.discard(c.session.revision!, in: dir)
    try expectActive(c)
    print("PASS staged switches never affect wake until acknowledged and obsolete replies cannot commit")

    try b.stage(in: dir)
    let cancelled = try TunnelProfile.staged(for: b.session.revision, in: dir)
    TunnelProfile.discard(b.session.revision!, in: dir)
    expectProfileFailure { try cancelled.commit(in: dir) }
    try expectActive(c)
    expectProfileFailure { try TunnelProfile(session: a.session, configJSON: "").commit(in: dir) }
    try expectActive(c)
    print("PASS cancelled and invalid profiles preserve the last complete configuration")

    let switchID = TunnelSwitch(serverID: a.session.serverID!, revision: a.session.revision!)
    let reload = TunnelRequest(.reload, revision: switchID.revision)
    precondition(TunnelRequest.decode(reload.encoded())?.revision == switchID.revision)
    precondition(TunnelRequest.decode(Data(#"{"command":"reload"}"#.utf8))?.revision == nil)
    var status = TunnelStatus(running: true, serverID: switchID.serverID, revision: switchID.revision)
    precondition(switchID.accepted(TunnelStatus.decode(status.encoded())))
    precondition(!switchID.accepted(nil))
    status.lastError = "fixture"
    precondition(!switchID.accepted(status))
    status.lastError = nil
    status.running = false
    precondition(!switchID.accepted(status))
    status.running = true
    status.revision = UUID()
    precondition(!switchID.accepted(status))
    status.revision = switchID.revision
    status.serverID = UUID()
    precondition(!switchID.accepted(status))
    let oldStatus = TunnelStatus.decode(Data(#"{"running":true,"coreVersion":"test","serverName":"","uplinkBytes":0,"downlinkBytes":0,"log":"","observation":[]}"#.utf8))
    precondition(oldStatus?.running == true && !switchID.accepted(oldStatus))
    print("PASS only a running provider with the exact server and revision confirms a switch")

    try Data("legacy".utf8).write(to: legacyConfig)
    try Data("{}".utf8).write(to: legacySession)
    try Data("invalid".utf8).write(to: dir.appendingPathComponent("tunnel-profile.json"))
    expectProfileFailure { _ = try TunnelProfile.load(in: dir) }
    print("PASS an unreadable new profile cannot fall back to stale legacy credentials")

    try a.stage(in: dir)
    for name in ["store.json", "xray.log", "last-error.txt"] {
        try Data("fixture".utf8).write(to: dir.appendingPathComponent(name))
    }
    try TunnelProfile.removeGenerated(in: dir)
    try TunnelProfile.removeGenerated(in: dir)
    let remaining = try FileManager.default.contentsOfDirectory(atPath: dir.path)
    precondition(remaining == ["store.json"])
    print("PASS profile removal cleans generated files and preserves subscriptions")
}
