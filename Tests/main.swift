import Foundation

typealias Step = (RecoveryPlan.Event, RecoveryPlan.Action)

func check(_ name: String, _ steps: [Step]) {
    var plan = RecoveryPlan()
    for (event, expected) in steps {
        let actual = plan.receive(event)
        precondition(actual == expected, "\(name), \(event) expected \(expected), got \(actual)")
    }
    print("PASS \(name)")
}

check("no restart on initial path or repeated deliveries", [
    (.path("en0"), .idle), (.path("en0"), .idle)
])
check("wait for a usable path after sleep", [
    (.path("en0"), .idle), (.sleep, .cancel), (.path(nil), .cancel),
    (.wake, .idle), (.path("en0"), .schedule(.wake)), (.path("en0"), .idle)
])
check("reassert even if Wi-Fi name does not change", [
    (.path("en0"), .idle), (.sleep, .cancel),
    (.wake, .schedule(.wake)), (.wake, .idle), (.path("en0"), .idle)
])
check("handover while sleeping only resumes once", [
    (.path("en0"), .idle), (.sleep, .cancel), (.path("pdp_ip0"), .idle),
    (.wake, .schedule(.wake)), (.path("pdp_ip0"), .idle)
])
check("network loss cancels a stale restart", [
    (.path("en0"), .idle), (.path("pdp_ip0"), .schedule(.handover)),
    (.path(nil), .cancel), (.path("en0"), .schedule(.handover)), (.path("en0"), .idle)
])
check("wake before first path", [
    (.sleep, .cancel), (.wake, .idle), (.path("en0"), .schedule(.wake))
])
check("manual switch wins over recovery", [
    (.path("en0"), .idle), (.sleep, .cancel), (.wake, .schedule(.wake)),
    (.reload, .cancel), (.path("en0"), .idle)
])
check("stop is terminal", [
    (.path("en0"), .idle), (.stop, .cancel), (.wake, .idle),
    (.path("pdp_ip0"), .idle), (.sleep, .idle), (.wake, .idle)
])

let notice = RecoveryNotice(reason: .wake, time: Date(timeIntervalSince1970: 12345), succeeded: true)
let data = try JSONEncoder().encode(notice)
let decoded = try JSONDecoder().decode(RecoveryNotice.self, from: data)
precondition(notice == decoded)
print("PASS recovery notice round trip")

@MainActor
func checkPolling() async {
    let polling = StatusPolling()
    var reads: [Bool] = []
    var counters: [UInt8] = []
    var logs: [UInt8] = []
    var missing: [Int] = []

    polling.start(interval: .zero, read: { includeLog in
        reads.append(includeLog)
        let tick = reads.count
        await Task.yield()
        switch tick {
        case 1: polling.wantsLog = true  // Sheet opened while counters were in flight.
        case 2: break
        case 3: polling.invalidate()      // Clear log while the old tail is in flight.
        case 4: polling.wantsLog = false
        case 5: return nil                // A missing reply does not kill future polls.
        case 6: polling.stop()            // No stale counters after disconnect.
        default: preconditionFailure("unexpected status request")
        }
        return Data([UInt8(tick)])
    }, deliver: { data, includeLog in
        counters.append(data[0])
        if includeLog { logs.append(data[0]) }
    }, missing: { missing.append(reads.count) })
    polling.start(interval: .zero, read: { _ in
        preconditionFailure("duplicate connected event created a second stream")
    }, deliver: { _, _ in preconditionFailure("unexpected duplicate delivery") })
    await polling.task?.value
    precondition(reads == [false, true, true, true, false, false])
    precondition(counters == [1, 2, 4] && missing == [5])
    precondition(logs == [2])
    precondition(polling.task == nil)
    print("PASS one stream, log visibility changes and stale replies")

    polling.wantsLog = true
    precondition(polling.task == nil, "opening a log must not start a disconnected poll")
    polling.start(interval: .zero, read: { includeLog in
        precondition(includeLog)
        return Data([7])
    }, deliver: { data, includeLog in
        precondition(includeLog)
        logs.append(data[0])
        polling.stop()
    })
    await polling.task?.value
    precondition(logs == [2, 7] && polling.task == nil)
    print("PASS polling resumes once after a new connection")
}

func checkPrivateClipboard() {
    let now = Date(timeIntervalSince1970: 12345)
    let fixture = "https://example.invalid/a%2Fb?sample=✓\n"
    var copies = 0
    PrivateClipboard.write(fixture, now: now) { text, localOnly, expires in
        copies += 1
        precondition(text == fixture && localOnly)
        precondition(expires.timeIntervalSince(now) == 60)
    }
    PrivateClipboard.write("", now: now) { _, _, _ in
        preconditionFailure("an empty copy must leave existing content untouched")
    }
    precondition(copies == 1)
    print("PASS local pasteboard, exact contents, expiry and empty input")
}

await checkPolling()
checkPrivateClipboard()

await checkLaunchPolicy()
checkExportRedaction()
checkRouteTargetPolicy()
checkPanelPermissions()
try await checkPanelTransport()

checkPathRecovery()
checkRouteExclusions()
try checkTunnelProfile()

await checkProviderReply()
