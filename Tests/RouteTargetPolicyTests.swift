import Foundation

func checkRouteTargetPolicy() {
    typealias Target = RouteTargetPolicy.Target
    typealias Use = RouteTargetPolicy.Use
    func id(_ value: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", value))!
    }

    let live = id(1), gone = id(2), unsupported = id(3)
    let pool = id(4), pinned = id(5), nested = id(6), cycle = id(7), derived = id(8)
    let policy = RouteTargetPolicy(
        supported: [live: true, unsupported: false, derived: false],
        groups: [
            pool: .init(members: [gone, unsupported, live], pin: nil),
            pinned: .init(members: [live, gone], pin: gone),
            nested: .init(members: [cycle, pool], pin: live),
            cycle: .init(members: [cycle, unsupported], pin: nil),
            derived: .init(members: [derived, live], pin: nil)
        ]
    )
    precondition(policy.permits(.server(live)))
    precondition(policy.permits(.server(derived)))
    precondition(policy.permits(.group(pool)))
    precondition(policy.permits(.group(nested)))
    precondition(!policy.permits(.group(pinned)))
    precondition(!policy.permits(.group(cycle)))
    precondition(!policy.permits(.server(unsupported)))
    precondition(!policy.permits(.group(live)))
    precondition(!policy.permits(.server(gone)))

    let rule = Use.rule(1), resolver = Use.dns("test")
    let missing: [(Use, Target)] = [(rule, .server(gone)), (resolver, .group(pinned))]
    func rejection(_ targets: [(Use, Target)], rendered: Set<Use>) -> RouteTargetError? {
        do {
            try policy.validate(targets) { rendered }
            return nil
        } catch let error as RouteTargetError {
            return error
        } catch {
            preconditionFailure("Unexpected policy error")
        }
    }
    precondition(rejection(missing, rendered: [rule]) == .rule)
    precondition(rejection(missing, rendered: [resolver]) == .dns)
    precondition(rejection(missing, rendered: [.rule(0), .dns("other")]) == nil)
    precondition(rejection([(resolver, .malformed)], rendered: [resolver]) == .dns)
    precondition(rejection([(rule, .group(pool))], rendered: [rule]) == nil)

    do {
        try policy.validate([(rule, .server(live)), (resolver, .group(pool))]) {
            preconditionFailure("A healthy profile should not need a second render")
        }
    } catch {
        preconditionFailure("Healthy targets unexpectedly rejected")
    }
    print("PASS rule and DNS exits, skipped matchers, selectors and automatic groups")
}
