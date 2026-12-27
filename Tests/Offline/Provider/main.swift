import Foundation

let dir = AppGroup.supportDirectory
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
defer { try? FileManager.default.removeItem(at: dir) }
let provider = PacketTunnelProvider()

func profile(_ name: String, _ mtu: Int = 1400) -> TunnelProfile {
    var session = TunnelSession()
    session.revision = UUID()
    session.serverID = UUID()
    session.serverName = name
    session.mtu = mtu
    if mtu == 1200 {
        session.excludedAddresses = ["192.0.2.5"]
        session.dnsServers = ["192.0.2.6"]
    }
    return TunnelProfile(session: session, configJSON: name)
}

func expect(_ profile: TunnelProfile) throws {
    let saved = try TunnelProfile.load()
    precondition(saved.session.revision == profile.session.revision)
    precondition(FakeCore.config == profile.configJSON)
    precondition(provider.installed?.sameNetwork(as: profile.session) == true)
}

func message(_ request: TunnelRequest) async -> TunnelStatus? {
    await withCheckedContinuation { reply in
        provider.handleAppMessage(request.encoded()) { data in
            reply.resume(returning: data.flatMap(TunnelStatus.decode))
        }
    }
}

func switchTo(_ profile: TunnelProfile) async -> TunnelStatus? {
    await message(TunnelRequest(.reload, revision: profile.session.revision))
}

func start(_ candidate: TunnelProfile? = nil) async throws {
    let error: Error? = await withCheckedContinuation { reply in
        let options = candidate.map { [TunnelProfile.launchRevision: $0.session.revision!.uuidString as NSString] }
        provider.startTunnel(options: options) { reply.resume(returning: $0) }
    }
    if let error { throw error }
}

func rejectedStart(_ candidate: TunnelProfile? = nil) async -> Bool {
    do {
        try await start(candidate)
        return false
    } catch {
        return true
    }
}

let a = profile("one")
try a.stage()
try await start(a)
try expect(a)
provider.stopTunnel(with: .manual) {}
let rejectedLaunch = profile("bad-start")
try rejectedLaunch.stage()
let didFail = await rejectedStart(rejectedLaunch)
precondition(didFail)
let active = try TunnelProfile.load()
precondition(active.session.serverID == a.session.serverID)
print("PASS a rejected cold launch does not replace the previous working profile")

// Delay the real provider's asynchronous settings step. A Settings launch
// has no pending UUID, so even a same-ID change must invalidate the old read.
let beforeCold = FakeCore.starts
provider.delayStart = true
let deletedLaunch = Task { await rejectedStart() }
try await provider.waitForSettings()
try TunnelProfile.removeGenerated()
provider.respond(true)
let deleted = await deletedLaunch.value
precondition(deleted && FakeCore.starts == beforeCold)
try a.commit()
let replacedLaunch = Task { await rejectedStart() }
try await provider.waitForSettings()
try TunnelProfile(session: a.session, configJSON: "replaced").commit()
provider.respond(true)
let replaced = await replacedLaunch.value
precondition(replaced && FakeCore.starts == beforeCold)
try a.commit()
let stoppedLaunch = Task { await rejectedStart() }
try await provider.waitForSettings()
provider.stopTunnel(with: .manual) {}
provider.respond(true)
let stoppedEarly = await stoppedLaunch.value
precondition(stoppedEarly && FakeCore.starts == beforeCold)
provider.delayStart = false
try await start()
try expect(a)
print("PASS Settings launches recheck deleted, replaced and stopped profiles before starting")

let invalid = profile("bad-config")
try invalid.stage()
let rejection = await switchTo(invalid)
precondition(rejection?.running == false && rejection?.lastError != nil)
try expect(a)
print("PASS invalid replacement stopped before disturbing healthy engine")

let b = profile("two", 1300)
try b.stage()
let beforeWake = FakeCore.starts.count
provider.sleep {}
provider.wake()
let task = Task { await switchTo(b) }
try await provider.waitForSettings()
// Let the original wake timer fire while B's settings are still in flight.
// Neither engine may be restarted until the system answers.
try await Task.sleep(for: .milliseconds(1100))
precondition(FakeCore.starts.count == beforeWake)
try expect(a)
provider.respond(false)
let failed = await task.value
precondition(failed?.running == false && failed?.lastError != nil)
try await Task.sleep(for: .milliseconds(1400))
let woke = await message(TunnelRequest(.status))
precondition(woke?.recovery?.reason == .wake && woke?.recovery?.succeeded == true)
precondition(Array(FakeCore.starts.dropFirst(beforeWake)) == ["one"])
try expect(a)
print("PASS failed route update preserves the previous profile and exactly one pending wake")

provider.sleep {}
provider.wake()
let beforeSwitch = FakeCore.starts.count
let pending = Task { await switchTo(b) }
try await provider.waitForSettings()
let stale = await switchTo(a)
precondition(stale?.running == false)
try expect(a)
provider.respond(true)
let ok = await pending.value
precondition(ok?.running == true && ok?.revision == b.session.revision && ok?.serverID == b.session.serverID)
try await Task.sleep(for: .milliseconds(1200))
let switched = await message(TunnelRequest(.status))
precondition(switched?.recovery == nil && Array(FakeCore.starts.dropFirst(beforeSwitch)) == ["two"])
try expect(b)
print("PASS stale requests leave a switch alone and a committed switch consumes a pending wake")

let c = profile("bad-start", 1200)
try c.stage()
let bad = Task { await switchTo(c) }
try await provider.waitForSettings()
provider.respond(true)
let badStatus = await bad.value
precondition(badStatus?.running == false)
try await provider.waitForSettings()
precondition(provider.pending?.sameNetwork(as: b.session) == true)
provider.respond(false)
try await provider.waitForSettings()
precondition(FakeCore.config.isEmpty && provider.pending?.sameNetwork(as: b.session) == true)
provider.respond(true)
let restored = await message(TunnelRequest(.status))
precondition(restored?.running == true && restored?.revision == b.session.revision)
try expect(b)
print("PASS failed engine restart waits for successful route restoration before restarting the confirmed profile")

let d = profile("cancelled", 1500)
try d.stage()
let cancelTask = Task { await switchTo(d) }
try await provider.waitForSettings()
TunnelProfile.discard(d.session.revision!)
provider.respond(true)
let cancelled = await cancelTask.value
precondition(cancelled?.running == false)
try await provider.waitForSettings()
provider.respond(true)
let status = await message(TunnelRequest(.status))
precondition(status?.revision == b.session.revision && status?.running == true)
try expect(b)
print("PASS withdrawn staging cannot take over after a delayed system call")

let abandoned = profile("abandoned", 1200)
let winner = profile("winner", 1450)
try abandoned.stage()
let old = Task { await switchTo(abandoned) }
try await provider.waitForSettings()
try winner.stage()
let newest = Task { await switchTo(winner) }
let superseded = await old.value
precondition(superseded == nil)
let prior = FakeCore.starts.count
// Even a successful callback from the older switch changed system routes.
provider.respond(true)
try await provider.waitForSettings()
precondition(provider.pending?.revision == winner.session.revision)
provider.respond(true)
let winningReply = await newest.value
precondition(winningReply?.revision == winner.session.revision && winningReply?.running == true)
precondition(Array(FakeCore.starts.dropFirst(prior)) == ["winner"])
try expect(winner)
print("PASS a superseded settings callback cannot start the old profile or confirm the newer one")

let attempts = provider.submitted
let broken = profile("bad-start", 1200)
try broken.stage()
let brokenTask = Task { await switchTo(broken) }
try await provider.waitForSettings()
provider.respond(true)
let failure = await brokenTask.value
precondition(failure?.running == false)
for _ in 0..<2 {
    try await provider.waitForSettings()
    precondition(provider.pending?.sameNetwork(as: winner.session) == true)
    provider.respond(false)
}
let exhausted = await message(TunnelRequest(.status))
precondition(exhausted?.running == false && exhausted?.lastError != nil)
provider.sleep {}
provider.wake()
try await Task.sleep(for: .milliseconds(1200))
precondition(provider.submitted == attempts + 3 && provider.pending == nil)
precondition(FakeCore.config.isEmpty && provider.installed?.sameNetwork(as: broken.session) == true)
let saved = try TunnelProfile.load()
precondition(saved.session.revision == winner.session.revision)
print("PASS route restoration stops after one retry and cannot report a working tunnel on mismatched routes")

let rescue = profile("rescue")
try rescue.stage()
let rescueTask = Task { await switchTo(rescue) }
try await provider.waitForSettings()
provider.respond(true)
let rescued = await rescueTask.value
precondition(rescued?.running == true && rescued?.lastError == nil)
try expect(rescue)
print("PASS a fresh manual switch is possible after the restoration budget is exhausted")

let withdrawing = profile("withdrawn", 1500)
try withdrawing.stage()
let withdrawn = Task { await switchTo(withdrawing) }
try await provider.waitForSettings()
TunnelProfile.discard(withdrawing.session.revision!)
provider.respond(true)
let refused = await withdrawn.value
precondition(refused?.running == false)
try await provider.waitForSettings()
provider.respond(false)
let substitute = profile("substitute", 1500)
try substitute.stage()
let accepted = await switchTo(substitute)
precondition(accepted?.running == true)
try await Task.sleep(for: .milliseconds(700))
precondition(provider.pending == nil)
try expect(substitute)
print("PASS a new request cancels delayed route restoration from the previous switch")

provider.sleep {}
provider.wake()
try await Task.sleep(for: .milliseconds(1400))
let verified = await message(TunnelRequest(.status))
precondition(verified?.recovery?.reason == .wake && verified?.recovery?.succeeded == true)
try expect(substitute)
print("PASS wake restarts only the confirmed profile")

try a.stage()
let stopped = Task { await switchTo(a) }
try await provider.waitForSettings()
provider.stopTunnel(with: .manual) {}
provider.respond(true)
let stop = await stopped.value
precondition(stop == nil)
let last = await message(TunnelRequest(.status))
precondition(last?.running == false && FakeCore.config.isEmpty)
print("PASS manual stop wins over a late settings callback")
