import Foundation

@MainActor
func checkPanelPermissions() {
    let name = "test.northwake." + UUID().uuidString
    let prefs = UserDefaults(suiteName: name)!
    defer { prefs.removePersistentDomain(forName: name) }
    let access = PanelPermissions(defaults: prefs)
    let id = UUID()
    let source = "https://one.invalid/token/fixtureOnly?code=example"
    let destination = "https://two.invalid:8443"
    let issue = SubscriptionRedirectIssue.approvalRequired(origin: "https://one.invalid",
                                                             destination: destination)
    let now = ContinuousClock.now
    let first = access.begin(id, url: source, automatic: true, now: now)!
    precondition(access.begin(id, url: source, automatic: true, now: now + .seconds(80)) == nil)
    let automatic = Task { @MainActor in !Task.isCancelled }
    access.track(automatic, for: first, id: id)
    let newer = access.begin(id, url: source, automatic: false, now: now)!
    precondition(automatic.isCancelled && access.requestID(for: id) == newer)
    precondition(access.begin(id, url: source, automatic: true, now: now + .seconds(90)) == nil)
    access.cancel(first, id: id)
    access.finish(first, id: id, issue: issue)
    precondition(!access.active(first, id: id) && access.active(newer, id: id))
    precondition(access.issues[id] == nil)
    access.finish(newer, id: id)
    precondition(access.begin(id, url: source, automatic: true, now: now + .seconds(59)) == nil)
    let token = access.begin(id, url: source, automatic: true, now: now + .seconds(60))!
    print("PASS automatic refresh coalesces, manual wins, stale results ignored")
    access.finish(token, id: id, issue: issue)
    precondition(access.begin(id, url: source, automatic: true, now: now + .seconds(300)) == nil)
    precondition(!access.approve(issue, request: token, id: id, url: source + "2"))
    precondition(!access.approve(.blocked, request: token, id: id, url: source))
    precondition(!access.approve(issue, request: token, id: UUID(), url: source))
    precondition(prefs.persistentDomain(forName: name)?.isEmpty ?? true)
    precondition(access.approve(issue, request: token, id: id, url: source))
    precondition(access.issues[id] == nil && !access.approve(issue, request: token, id: id, url: source))
    print("PASS consent requires a live decision for this exact source and link")
    let other = UUID()
    let parallel = access.begin(other, url: source, automatic: false, now: now)!
    let parallelTask = Task { @MainActor in !Task.isCancelled }
    access.track(parallelTask, for: parallel, id: other)
    let manual = access.begin(id, url: source, automatic: false, now: now)!
    let work = Task { @MainActor in !Task.isCancelled }
    access.track(work, for: manual, id: id)
    access.cancel(manual, id: id, now: now + .seconds(10))
    precondition(work.isCancelled && !parallelTask.isCancelled)
    precondition(access.requestID(for: id) == nil && access.lastRequest(for: id) == nil)
    precondition(access.active(parallel, id: other))
    access.finish(manual, id: id, issue: issue)
    precondition(access.issues[id] == nil && access.approved(id: id, url: source) == [destination])
    precondition(access.begin(id, url: source, automatic: true, now: now + .seconds(69)) == nil)
    let retry = access.begin(id, url: source, automatic: false, now: now + .seconds(11))!
    access.cancel(manual, id: id)
    precondition(access.active(retry, id: id))
    access.finish(retry, id: id)
    access.finish(parallel, id: other)
    precondition(access.requestID(for: other) == nil && access.requestID(for: id) == nil)
    print("PASS cancellation stops only the selected update, retains grants and allows immediate manual retry")

    let old = access.begin(other, url: source, automatic: false)!
    access.finish(old, id: other, issue: issue)
    let abandoned = access.begin(other, url: source, automatic: false)!
    access.cancel(abandoned, id: other)
    precondition(!access.approve(issue, request: old, id: other, url: source))
    let fresh = access.begin(other, url: source, automatic: false)!
    access.finish(fresh, id: other, issue: issue)
    precondition(access.lastRequest(for: other) == fresh)
    precondition(!access.approve(issue, request: old, id: other, url: source))
    precondition(!access.approve(issue, request: abandoned, id: other, url: source))
    precondition(access.issues[other] == issue && access.approved(id: other, url: source).isEmpty)
    print("PASS an identical redirect cannot revive a stale confirmation after cancellation")

    let restored = PanelPermissions(defaults: prefs)
    precondition(restored.approved(id: id, url: source) == [destination])
    precondition(restored.approved(id: UUID(), url: source).isEmpty)
    precondition(restored.approved(id: id, url: source + "2").isEmpty)
    let saved = prefs.persistentDomain(forName: name)!.values.compactMap { $0 as? Data }
    precondition(saved.count == 1 && saved[0].range(of: Data("fixtureOnly".utf8)) == nil)
    precondition(saved[0].range(of: Data("one.invalid".utf8)) == nil)
    print("PASS scoped consent survives a relaunch without storing the source URL in preferences")
    let running = restored.begin(id, url: source, automatic: false)!
    let revoked = Task<Void, Never> { @MainActor in }
    restored.track(revoked, for: running, id: id)
    restored.revoke(id)
    precondition(revoked.isCancelled && restored.lastRequest(for: id) == nil)
    restored.finish(running, id: id, issue: issue)
    precondition(!restored.active(running, id: id) && restored.issues[id] == nil)
    precondition(PanelPermissions(defaults: prefs).approved(id: id, url: source).isEmpty)
    print("PASS revocation invalidates work and survives a relaunch")
    for value in ["http://two.invalid", "https://two.invalid:0", "https://two.invalid:65536",
                  "https://two.invalid:443", "https://user@two.invalid", "https://two.invalid/path",
                  "https://two.invalid?q", "https://two.invalid#x", "https://TWO.invalid"] {
        precondition(!PanelPermissions.valid(value))
    }
    precondition(PanelPermissions.valid("https://[::1]:8443"))
    precondition(PanelPermissions.destination(for: issue, url: "https://different.invalid") == nil)
    precondition(PanelPermissions.destination(for: .tooMany, url: source) == nil)
    print("PASS consent accepts canonical HTTPS origins only")
    for value in ["file:///tmp", "custom://account", "https://user@example.invalid",
                  "https://user:pw@example.invalid", "https://example.invalid:99999"] {
        precondition(PanelTransport.subscriptionURL(value) == nil)
        precondition(PanelTransport.providerPage(value) == nil)
    }
    precondition(PanelTransport.providerPage("http://one.invalid") == nil)
    precondition(PanelTransport.providerPage("https://one.invalid/support")?.path == "/support")
    print("PASS provider buttons allow only HTTPS pages without userinfo")
}
