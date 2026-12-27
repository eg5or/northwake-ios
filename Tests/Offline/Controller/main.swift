import Foundation

// No NetworkExtension or App Group. All profile writes use a private temporary directory.
let dir = AppGroup.supportDirectory
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
defer { try? FileManager.default.removeItem(at: dir) }

@MainActor
func waitUntil(_ condition: () -> Bool, line: UInt = #line) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while !condition() && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    precondition(condition(), "Timed out waiting for a test transition", line: line)
}

let a = UUID(), b = UUID(), c = UUID()
let controller = TunnelController()
let store = ServerStore()
let manager = NETunnelProviderManager.live
let provider = manager.connection as! NETunnelProviderSession
store.selectedServerID = a
manager.hook = { controller.disconnect() }
await controller.connect(to: a, store: store)
precondition(provider.started == nil && controller.state == .disconnected)
manager.hook = { store.selectedServerID = b }
await controller.connect(to: a, store: store)
precondition(provider.started == nil && controller.activeServerID == nil)
print("PASS cancellation or changed selection during system permission never starts A")

manager.hook = nil
store.selectedServerID = b
controller.requestConnection(to: a, store: store)
controller.disconnect()
await Task.yield()
precondition(provider.started == nil && store.selectedServerID == b)
print("PASS a manual stop retires a request before its first actor turn")

provider.overrideStatus = TunnelStatus(running: true, serverID: a, revision: UUID())
controller.requestConnection(to: a, store: store)
try await waitUntil { provider.started == a }
controller.syncState(from: .connected)
try await waitUntil { controller.configurationIssue != nil && !controller.switching }
precondition(store.selectedServerID == b && store.selections.isEmpty)
controller.disconnect()
controller.syncState(from: .disconnected)
provider.started = nil
provider.overrideStatus = nil
print("PASS a cold start with the correct server but another revision cannot change the saved choice")

controller.requestConnection(to: a, store: store)
try await waitUntil { provider.started == a }
let proto = manager.protocolConfiguration as! NETunnelProviderProtocol
precondition(proto.serverAddress == "Northwake" && proto.providerConfiguration == nil)
controller.syncState(from: .connected)
precondition(controller.switching && controller.activeServerID == nil && store.selectedServerID == b)
try await waitUntil { controller.activeServerID == a && !controller.switching }
precondition(!controller.hasUnappliedChanges(store: store) && store.selections == [a])
print("PASS cold launch waits for the matching provider status and keeps system metadata generic")

@MainActor
func request(_ target: UUID, member: UUID? = nil) async throws {
    let before = provider.transmitted
    controller.requestConnection(to: target, store: store, member: member)
    try await waitUntil { provider.transmitted == before + 1 }
    precondition(controller.switching && !controller.canChangeSelection)
}

@MainActor
func confirm(_ id: UUID) async throws {
    let p = try TunnelProfile.staged(for: provider.requestID)
    precondition(p.session.serverID == id)
    try p.commit()
    provider.reply?(TunnelStatus(running: true, serverName: "Confirmed",
                                 serverID: id, revision: provider.requestID).encoded())
    try await waitUntil { !controller.switching }
}

try await request(b)
precondition(controller.activeServerID == a && store.selectedServerID == a)
provider.reply?(nil)
try await waitUntil { !controller.switching }
precondition(controller.activeServerID == a && controller.configurationIssue != nil && store.selectedServerID == a)
print("PASS missing extension reply cannot confirm B or replace the saved server")

try await request(b)
let stale = provider.reply
provider.reply?(TunnelStatus(running: true, serverID: b, revision: UUID()).encoded())
try await waitUntil { !controller.switching }
precondition(controller.activeServerID == a && controller.configurationIssue != nil && store.selectedServerID == a)
try await request(b)
stale?(nil)
try await confirm(b)
precondition(controller.activeServerID == b && controller.configurationIssue == nil && store.selections == [a, b])
store.settings.effectiveDNSServers = ["192.0.2.2"]
precondition(controller.hasUnappliedChanges(store: store))
print("PASS only a matching successful reply changes server and applied DNS state")

try await request(c)
store.settings.tunnelMTU += 10
try await confirm(c)
precondition(controller.activeServerID == c && store.selectedServerID == b)
precondition(controller.hasUnappliedChanges(store: store))
print("PASS an edited profile cannot be remembered by a delayed acknowledgment")

let group = UUID()
store.declaredGroups = [ServerGroup(id: group, memberIDs: [a, b], selectedID: a)]
try await request(group)
try await confirm(group)
try await request(group, member: b)
let proposed = try TunnelProfile.staged(for: provider.requestID)
precondition(proposed.configJSON == b.uuidString && store.declaredGroups[0].selectedID == a)
provider.reply?(nil)
try await waitUntil { !controller.switching }
precondition(store.declaredGroups[0].selectedID == a)
try await request(group, member: b)
try await confirm(group)
precondition(store.declaredGroups[0].selectedID == b && !controller.hasUnappliedChanges(store: store))
print("PASS active manual group member is proposed in memory and saved only on success")

try await request(b)
try await confirm(b)
let reopened = TunnelController()
store.selectedServerID = a
let loaded = await reopened.loadManager()
try await waitUntil { reopened.activeServerID == b }
precondition(loaded && reopened.hasUnappliedChanges(store: store))
print("PASS restored app observes the live ID instead of the selected list row")

provider.dropStatus = true
try await waitUntil { !reopened.hasProviderStatus && !controller.hasProviderStatus }
precondition(controller.isConnected && !controller.switching && store.selectedServerID == a)
provider.dropStatus = false
try await waitUntil { reopened.hasProviderStatus && controller.hasProviderStatus }
precondition(reopened.activeServerID == b)
print("PASS missing extension status invalidates the displayed confirmation until the next valid reply")

let current = try TunnelProfile.load()
provider.overrideStatus = TunnelStatus(running: false, serverID: b, revision: current.session.revision)
let stopped = TunnelController()
_ = await stopped.loadManager()
try await waitUntil { stopped.engineUnavailable && stopped.activeServerID == b }
store.selectedServerID = nil
await stopped.applyChanges(store: store)
precondition(stopped.switching)
let repair = try TunnelProfile.staged(for: provider.requestID)
precondition(repair.session.serverID == b)
try repair.commit()
provider.overrideStatus = nil
provider.reply?(TunnelStatus(running: true, serverID: b, revision: provider.requestID).encoded())
try await waitUntil { !stopped.switching && !stopped.engineUnavailable }
precondition(store.selectedServerID == nil)
print("PASS a stopped engine can be explicitly restarted from its known ID without a selected row")

try await waitUntil { controller.hasUnappliedChanges(store: store) }
print("PASS a new revision of the same server invalidates stale applied settings")
store.selectedServerID = b
try await request(a)
controller.disconnect()
provider.reply?(TunnelStatus(running: true, serverID: a, revision: provider.requestID).encoded())
controller.syncState(from: .connected)
precondition(!controller.isConnected)
controller.syncState(from: .disconnected)
await Task.yield()
precondition(controller.activeServerID == nil && controller.state == .disconnected && store.selectedServerID == b)
print("PASS no old reply or stale connected event can replace manual disconnect")

provider.status = .connected
controller.syncState(from: .connected)
try await waitUntil { controller.activeServerID == b }
try await request(a)
provider.status = .disconnecting
controller.syncState(from: .disconnecting)
precondition(!controller.switching && controller.stopping && !controller.canChangeSelection)
provider.reply?(TunnelStatus(running: true, serverID: a, revision: provider.requestID).encoded())
await Task.yield()
precondition(store.selectedServerID == b && controller.activeServerID != a)
provider.status = .disconnected
controller.syncState(from: .disconnected)
precondition(!controller.stopping && controller.canChangeSelection)
print("PASS a system disconnect retires a delayed provider confirmation")

provider.status = .connected
await controller.removeProfile()
precondition(controller.isInstalled)
provider.status = .disconnected
print("PASS stale UI cannot remove a profile that the system still reports active")
manager.removalFails = true
await controller.removeProfile()
let prior = try TunnelProfile.load()
precondition(controller.isInstalled && controller.removalIssue != nil && prior.session.serverID == b)
manager.removalFails = false
await controller.removeProfile()
let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
precondition(!controller.isInstalled && controller.removalIssue == nil && files.isEmpty)
print("PASS failed system removal keeps the confirmed profile and successful removal cleans generated files")
