import Foundation

func checkRouteExclusions() {
    let a = "192.0.2.1"
    let b = "203.0.113.8"
    let literals = RouteExclusions.ipv4Hosts([
        b, "", " ", "name.invalid", "/", "0.0.0.0", "999.1.1.1", "127.1",
        "192.0.2.1/24", "192.0.2.1/32", "192.0.2.1:443", "192.0.2.1%en0",
        "2001:db8::1", "[::1]", "::ffff:192.0.2.1", " 192.0.2.1 ", a, b
    ])
    precondition(literals == [a, b])
    precondition(RouteExclusions.ipv4Hosts([a, b, b]) == literals)
    precondition(RouteExclusions.ipv4Hosts([b, a], limit: 0).isEmpty)
    precondition(RouteExclusions.ipv4Hosts([b, b, a], limit: 1) == [b])
    let large = (0...255).map { "198.51.100.\($0)" }
    let capped = RouteExclusions.ipv4Hosts([b] + large + [a])
    precondition(capped.count == 256 && capped.contains(b) && !capped.contains(a))
    print("PASS IPv4 host exclusions, strict literals, stable order and active route priority")

    let lan = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "fc00::/7", "fe80::/10"]
    func kept(_ overrides: [String]) -> [String] {
        RouteExclusions.lanRanges(lan, overriding: overrides)
    }
    precondition(kept([]) == lan)
    precondition(kept(["", "/", "10.0.0.1/", "10.0.0.1/33", "10.0.0.1/8/16",
                       "fc00::/129", "geoip:private", "name.invalid", "172.32.0.1", "fe00::1"]) == lan)
    precondition(kept(["192.168.10.0/24", "172.31.255.255"]) == [lan[0], lan[3], lan[4]])
    precondition(kept(["172.15.255.255", "172.32.0.0/13"]) == lan)
    precondition(kept(["172.0.0.0/8"]) == [lan[0], lan[2], lan[3], lan[4]])
    precondition(kept(["fd12::1", "febf::/16"]) == Array(lan.prefix(3)))
    precondition(kept(["0.0.0.0/0"]) == [lan[3], lan[4]])
    precondition(kept(["::/0"]) == Array(lan.prefix(3)))
    print("PASS explicit LAN overrides, CIDR overlap, malformed ranges and address family isolation")
}
