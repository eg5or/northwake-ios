import Foundation

try FileManager.default.createDirectory(at: Fixture.directory, withIntermediateDirectories: false)
defer { try? FileManager.default.removeItem(at: Fixture.directory) }

let updates = SubscriptionUpdates()
let store = ServerStore()
let url = Fixture.source
let target = Fixture.target
let input = updates.intent(url, in: store)

do {
    try await updates.add(input, name: "", approvals: [], store: store, unchanged: { true })
    preconditionFailure("An unapproved redirect must pause import")
} catch let redirect as SubscriptionUpdates.ImportRedirect {
    precondition(PanelPermissions.destination(for: redirect.issue, url: url) == target)
}
precondition(Fixture.requests.count == 1 && store.subscriptions.isEmpty)
Fixture.reply = "invalid"
do {
    try await updates.add(input, name: "", approvals: [target], store: store, unchanged: { true })
    preconditionFailure("An invalid list must not be imported")
} catch SubscriptionUpdates.Failure.noServers {}
precondition(Fixture.requests.count == 3 && store.subscriptions.isEmpty && Fixture.preferences.isEmpty)

Fixture.reply = "fixture-list"
try await updates.add(input, name: "", approvals: [target], store: store, unchanged: { true })
let source = store.subscriptions.first!
precondition(Fixture.requests.count == 5 && store.writes == 1 && store.repairs == 1)
precondition(Fixture.requests[3].value(forHTTPHeaderField: "X-Hwid") == "fixture-id")
precondition(Fixture.requests[4].value(forHTTPHeaderField: "X-Hwid") == nil)
precondition(Fixture.requests[4].value(forHTTPHeaderField: "X-Device-Model") == nil)
precondition(Fixture.requests[4].value(forHTTPHeaderField: "User-Agent") == "Northwake")
precondition(PanelPermissions(defaults: Fixture.preferences).approved(id: source.id, url: url) == [target])
print("PASS import pauses before the next host and remembers consent only after a valid full list")

updates.access.revoke(source.id)
await updates.refreshDue(store)
await updates.refreshDue(store)
precondition(Fixture.requests.count == 6 && store.writes == 1)
guard let issue = updates.access.issues[source.id],
      let request = updates.access.lastRequest(for: source.id) else {
    preconditionFailure("Expected a redirect decision")
}
updates.approveAndRetry(issue, request: request, source: source, into: store)
let retry = updates.access.requestID(for: source.id)!
updates.access.cancel(retry, id: source.id)
updates.approveAndRetry(issue, request: request, source: source, into: store)
precondition(updates.access.requestID(for: source.id) == nil)
precondition(updates.access.approved(id: source.id, url: url) == [target])
let ok = await updates.refresh(source, into: store)
precondition(ok && store.writes == 2 && store.repairs == 2 && Fixture.requests.count == 8)
print("PASS a pending redirect pauses background refresh and an old approval cannot revive a cancelled retry")

Fixture.reply = "invalid"
let failed = await updates.refresh(source, into: store)
precondition(!failed && store.writes == 2 && store.subscriptions.count == 1)
precondition(store.subscriptions[0].servers == source.servers)
Fixture.reply = "fixture-list"
let beforePolicyChange = Fixture.requests.count
Fixture.hook = { store.settings.sendHwid = false }
let stale = await updates.refresh(source, into: store)
precondition(!stale && store.writes == 2 && Fixture.requests.count == beforePolicyChange + 1)
print("PASS invalid responses and mid-request changes to device policy preserve the previous list")

let beforeCancellation = Fixture.requests.count
Fixture.hook = {
    let token = updates.access.requestID(for: source.id)!
    updates.access.cancel(token, id: source.id)
    Fixture.hook = nil
}
let cancelled = await updates.refresh(source, into: store)
precondition(!cancelled && store.writes == 2 && Fixture.requests.count == beforeCancellation + 1)
precondition(Fixture.requests.last?.value(forHTTPHeaderField: "X-Hwid") == nil)
precondition(updates.access.requestID(for: source.id) == nil)
print("PASS cancellation between redirect hops prevents another request and preserves the list")

let tunnel = TunnelController()
updates.forget(source.id, in: store, tunnel: tunnel)
precondition(store.subscriptions.count == 1)
tunnel.active = false
Fixture.hook = { updates.forget(source.id, in: store, tunnel: tunnel) }
let lost = await updates.refresh(source, into: store)
Fixture.hook = nil
precondition(!lost && store.writes == 2 && store.subscriptions.isEmpty && store.repairs == 3)
precondition(PanelPermissions(defaults: Fixture.preferences).approved(id: source.id, url: url).isEmpty)
let remaining = try FileManager.default.contentsOfDirectory(atPath: Fixture.directory.path)
precondition(remaining.isEmpty)
print("PASS active sources stay protected and a late response cannot restore deleted data or permissions")
