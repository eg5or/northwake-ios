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
