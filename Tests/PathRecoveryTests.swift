import Foundation

func checkPathRecovery() {
    var plan = RecoveryPlan()
    precondition(plan.receive(.path("en0")) == .idle)
    precondition(plan.receive(.sleep) == .cancel)
    precondition(plan.receive(.wake) == .schedule(.wake))
    let staleWiFi = plan.scheduledID!
    precondition(plan.receive(.wake) == .idle)
    precondition(plan.scheduledID == staleWiFi)
    precondition(plan.receive(.path("")) == .cancel)
    precondition(!plan.claim(staleWiFi))
    precondition(plan.receive(.path(nil)) == .cancel)
    precondition(plan.receive(.path("pdp_ip0")) == .schedule(.wake))
    let cellular = plan.scheduledID!
    precondition(plan.receive(.path("en0")) == .schedule(.wake))
    let readyWiFi = plan.scheduledID!
    precondition(!plan.claim(cellular))
    precondition(plan.claim(readyWiFi))
    precondition(!plan.claim(readyWiFi))
    precondition(plan.receive(.path("en0")) == .idle)
    precondition(plan.receive(.path("pdp_ip0")) == .schedule(.handover))
    let switched = plan.scheduledID!
    precondition(plan.receive(.path("pdp_ip0")) == .idle)
    precondition(plan.claim(switched))
    print("PASS delayed Wi-Fi, virtual-only paths, repeated wake and handover")

    precondition(plan.receive(.sleep) == .cancel)
    precondition(plan.receive(.wake) == .schedule(.wake))
    let beforeSleep = plan.scheduledID!
    precondition(plan.receive(.sleep) == .cancel)
    precondition(!plan.claim(beforeSleep))
    precondition(plan.receive(.wake) == .schedule(.wake))
    let beforeSwitch = plan.scheduledID!
    precondition(plan.receive(.reload) == .cancel)
    precondition(!plan.claim(beforeSwitch))
    precondition(plan.receive(.path("en0")) == .schedule(.handover))
    let beforeStop = plan.scheduledID!
    precondition(plan.receive(.stop) == .cancel)
    precondition(!plan.claim(beforeStop))
    precondition(plan.receive(.path("pdp_ip0")) == .idle)
    precondition(plan.receive(.wake) == .idle)
    print("PASS cancelled work cannot restart a sleeping, switched or stopped tunnel")

    var changes = RouteApplication()
    let obsolete = changes.begin()!
    changes.supersede()
    precondition(changes.begin() == nil)
    precondition(changes.finish(obsolete, succeeded: false) == .supersededFailure)
    let latest = changes.begin()!
    precondition(changes.finish(obsolete, succeeded: true) == .stale && changes.busy)
    precondition(changes.finish(latest, succeeded: false) == .failed)
    precondition(changes.finish(latest, succeeded: true) == .stale && !changes.busy)
    let replaced = changes.begin()!
    changes.supersede()
    precondition(changes.finish(replaced, succeeded: true) == .applied)
    let retired = changes.begin()!
    changes = RouteApplication()
    let nextSession = changes.begin()!
    precondition(changes.finish(retired, succeeded: true) == .stale && changes.busy)
    precondition(changes.finish(nextSession, succeeded: true) == .applied)
    print("PASS one route change at a time, late callbacks cannot finish a newer reload")

    var restoration = RouteApplication()
    let failed = restoration.begin()!
    precondition(restoration.finish(failed, succeeded: false) == .failed)
    let retry = restoration.scheduleRestoreRetry()!
    precondition(restoration.busy && restoration.begin() == nil)
    precondition(restoration.scheduleRestoreRetry() == nil)
    precondition(restoration.claimRestoreRetry(retry))
    precondition(!restoration.claimRestoreRetry(retry))
    let retried = restoration.begin()!
    precondition(restoration.finish(retried, succeeded: false) == .failed)
    precondition(restoration.scheduleRestoreRetry() == nil && restoration.exhausted)
    precondition(restoration.begin() == nil && !restoration.busy)
    restoration.supersede()
    precondition(!restoration.exhausted)
    let staleRetry = restoration.scheduleRestoreRetry()!
    restoration.supersede()
    precondition(!restoration.claimRestoreRetry(staleRetry))
    let stoppedRetry = restoration.scheduleRestoreRetry()!
    restoration = RouteApplication()
    precondition(!restoration.claimRestoreRetry(stoppedRetry))
    precondition(restoration.begin() != nil)
    print("PASS route restoration has one retry, superseded and stopped retries are harmless")
}
