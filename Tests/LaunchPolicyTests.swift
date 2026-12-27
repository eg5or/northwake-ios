import Foundation

func checkLaunchPolicy() async {
    let a = UUID(), b = UUID(), group = UUID()
    let node = LaunchSelection.server(a)
    let other = LaunchSelection.server(b)

    var launch = LaunchPolicy()
    precondition(!launch.beginForegroundRefresh())
    precondition(launch.beginBootstrap(node))
    precondition(!launch.beginBootstrap(other))
    launch.enteredBackground()
    precondition(!launch.beginForegroundRefresh())
    launch.finishRefresh()
    precondition(!launch.beginForegroundRefresh())
    precondition(launch.takeAutomaticStart(current: node, idle: true) == node)
    launch.enteredBackground()
    precondition(launch.beginForegroundRefresh())
    precondition(!launch.beginForegroundRefresh())
    launch.finishRefresh()
    precondition(!launch.beginBootstrap(node))
    precondition(launch.takeAutomaticStart(current: node, idle: true) == nil)
    print("PASS one bootstrap and one refresh per real foreground transition")

    for action in 0...3 {
        var policy = LaunchPolicy()
        precondition(policy.beginBootstrap(node))
        switch action {
        case 0: policy.cancelAutomaticStart() // A tunnel was active during a refresh.
        case 1: policy.newOperation()         // Connect, then disconnect before the refresh finishes.
                policy.newOperation()
        case 2: precondition(policy.takeAutomaticStart(current: node, idle: false) == nil)
        default: precondition(policy.takeAutomaticStart(current: other, idle: true) == nil)
        }
        precondition(policy.takeAutomaticStart(current: node, idle: true) == nil)
    }
    var missing = LaunchPolicy()
    precondition(missing.beginBootstrap(node))
    precondition(missing.takeAutomaticStart(current: nil, idle: true) == nil)
    precondition(node.afterUpdate(selectedID: a, current: nil) { _ in false } == .clear)
    precondition(node.afterUpdate(selectedID: b, current: other) { _ in false } == .keep)
    print("PASS no delayed start after a manual action, active tunnel or missing node")

    let manual = LaunchSelection.selector(group, member: b)
    let reset = LaunchSelection.group(group, automatic: false, selected: nil, runnable: [a, b])
    precondition(reset == .selector(group, member: a))
    precondition(manual.afterUpdate(selectedID: group, current: reset) { $0 == b } == .restore(b))
    precondition(manual.afterUpdate(selectedID: group, current: reset) { _ in false } == .clear)
    precondition(LaunchSelection.group(group, automatic: false, selected: b, runnable: [a]) == nil)
    precondition(LaunchSelection.group(group, automatic: false, selected: b, runnable: [a, b]) == manual)
    var changed = LaunchPolicy()
    precondition(changed.beginBootstrap(manual))
    precondition(changed.takeAutomaticStart(current: reset, idle: true) == nil)
    print("PASS manual group member restored after reset or cleared when missing")

    let balanced = LaunchSelection.group(group, automatic: true, selected: b, runnable: [a])
    precondition(balanced == .automatic(group))
    precondition(LaunchSelection.group(group, automatic: true, selected: nil, runnable: []) == nil)
    var automatic = LaunchPolicy()
    precondition(automatic.beginBootstrap(balanced))
    precondition(automatic.takeAutomaticStart(current: balanced, idle: true) == .automatic(group))
    print("PASS automatic groups retain their dynamic choice")

    let nested = UUID()
    let edges = [group: [nested], nested: [group, a]]
    precondition(LaunchSelection.depends(on: [a], roots: [group]) { edges[$0] ?? [] })
    precondition(LaunchSelection.depends(on: [nested], roots: [b, group]) { edges[$0] ?? [] })
    precondition(!LaunchSelection.depends(on: [b], roots: [group]) { edges[$0] ?? [] })
    precondition(!LaunchSelection.depends(on: [a], roots: []) { edges[$0] ?? [] })
    print("PASS removal protects active and pending groups, including cycles")

    let stop = ShieldIntent(action: .stop, operation: 7)
    let start = ShieldIntent(action: .connect(node), operation: 7)
    let groupStart = ShieldIntent(action: .connect(manual), operation: 7)
    precondition(stop.confirmed(against: stop) == .stop) // Connecting became connected.
    precondition(stop.confirmed(against: start) == nil) // Connection ended during the hold.
    precondition(stop.confirmed(against: .init(action: .stop, operation: 8)) == nil)
    precondition(start.confirmed(against: start) == .connect(node))
    precondition(start.confirmed(against: nil) == nil)
    precondition(start.confirmed(against: stop) == nil)
    precondition(start.confirmed(against: .init(action: .connect(node), operation: 8)) == nil)
    precondition(start.confirmed(against: .init(action: .connect(other), operation: 7)) == nil)
    let replacement = LaunchSelection.selector(group, member: a)
    precondition(groupStart.confirmed(against: .init(action: .connect(replacement), operation: 7)) == nil)
    print("PASS shield holds reject a changed action, operation, server or manual group member")
}
