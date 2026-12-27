import Foundation
import Network

/// NetworkExtension exclusions apply to every app, including traffic that
/// Xray would otherwise send to a different exit or block altogether.
enum RouteExclusions {
    /// Input order is the order in which the graph emits its outbounds, with
    /// the active route first. Cap before sorting so it retains priority.
    static func ipv4Hosts(_ addresses: [String], limit: Int = 256) -> [String] {
        guard limit > 0 else { return [] }
        var hosts = Set<String>()
        for address in addresses {
            let host = address.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let ip = IPv4Address(host), ip != .any,
                  ip.rawValue.map({ String($0) }).joined(separator: ".") == host else { continue }
            hosts.insert(host)
            if hosts.count == limit { break }
        }
        // A different order alone should not cause the tunnel to reapply its routes.
        return hosts.sorted()
    }

    /// Keep a private range inside the tunnel when a rule explicitly targets
    /// part of it. Xray's lower-priority LAN rule still sends the rest direct.
    static func lanRanges(_ ranges: [String], overriding destinations: [String]) -> [String] {
        let overrides = destinations.compactMap(Prefix.init)
        return ranges.filter { cidr in
            guard let range = Prefix(cidr) else { return false }
            return !overrides.contains { range.overlaps($0) }
        }
    }

    private struct Prefix {
        let bytes: Data
        let bits: Int

        init?(_ text: String) {
            let fields = text.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(separator: "/", omittingEmptySubsequences: false)
            guard fields.count == 1 || fields.count == 2, !fields[0].isEmpty,
                  !fields[0].contains("%") else { return nil }
            let host = String(fields[0])
            guard let data = IPv4Address(host)?.rawValue ?? IPv6Address(host)?.rawValue else { return nil }
            let maximum = data.count * 8
            if fields.count == 2 {
                guard fields[1].allSatisfy({ $0.isASCII && $0.isNumber }),
                      let length = Int(fields[1]), length <= maximum else { return nil }
                bits = length
            } else {
                bits = maximum
            }
            bytes = data
        }

        func overlaps(_ other: Prefix) -> Bool {
            guard bytes.count == other.bytes.count else { return false }
            let common = min(bits, other.bits)
            let whole = common / 8
            guard bytes.prefix(whole) == other.bytes.prefix(whole) else { return false }
            let remaining = common % 8
            guard remaining != 0 else { return true }
            let mask = UInt8.max << (8 - remaining)
            return (bytes[whole] & mask) == (other.bytes[whole] & mask)
        }
    }
}
