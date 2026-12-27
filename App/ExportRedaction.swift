import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Applies only to diagnostic exports. Profile links intentionally copied by the
/// user go through PrivateClipboard unchanged.
enum ExportRedaction {
    private static let mask = "<redacted>"

    /// PacketTunnelProvider.logTail reads the last 16,000 bytes. A cut through
    /// a URL or header can leave an unrecognizable token at the start of the log.
    /// Drop that fragment before filtering, which can move it to a new line.
    static func completeLines(_ log: String) -> String {
        let lines: String
        if log.utf8.count >= 16_000 {
            guard let newline = log.firstIndex(where: \.isNewline) else { return "" }
            lines = String(log[log.index(after: newline)...])
        } else {
            lines = log
        }
        // A text filter may keep only a continuation, losing the header name.
        // Remove folded credentials before narrowing the log to matching lines.
        return foldedHeader.stringByReplacingMatches(in: lines, range: NSRange(location: 0, length: lines.utf16.count),
                                                      withTemplate: "$1\(mask)")
    }

    static func text(_ input: String, knownSecrets: [String] = []) -> String {
        guard !input.isEmpty else { return "" }
        let plain = input.replacingOccurrences(of: #"\/"#, with: "/")
        let source = ansi.stringByReplacingMatches(in: plain, range: NSRange(location: 0, length: plain.utf16.count),
                                                   withTemplate: "")
        let raw = source as NSString
        let full = NSRange(location: 0, length: raw.length)
        // Match against one immutable string. Replacing a domain or UUID first
        // would split a longer known credential and leak its prefix or suffix.
        var hidden: [NSRange] = []
        func hide(_ expression: NSRegularExpression, keepingPrefix: Bool = false) {
            for match in expression.matches(in: source, range: full) {
                let start = keepingPrefix ? NSMaxRange(match.range(at: 1)) : match.range.location
                hidden.append(NSRange(location: start, length: NSMaxRange(match.range) - start))
            }
        }
        for expression in [url, query, email, uuid, deviceID, ipv4, domain, longToken, paddedKey] {
            hide(expression)
        }
        for expression in [requestPath, foldedHeader, header, authorization, bearer, field] {
            hide(expression, keepingPrefix: true)
        }

        // Keep timestamps intact, including bracketed ones. Go can append
        // a colon immediately after a bare address before the error message.
        for match in ipv6.matches(in: source, range: full) {
            let address = raw.substring(with: match.range(at: 2))
            var bytes = in6_addr()
            if inet_pton(AF_INET6, address, &bytes) == 1 ||
                (address.hasSuffix(":") && inet_pton(AF_INET6, String(address.dropLast()), &bytes) == 1) {
                hidden.append(match.range(at: 1))
            }
        }
        for value in Set(knownSecrets) where value.count >= 4 && value.utf16.count <= full.length {
            var search = full
            while search.length > 0 {
                let hit = raw.range(of: value, options: .literal, range: search)
                guard hit.location != NSNotFound else { break }
                hidden.append(hit)
                search = NSRange(location: NSMaxRange(hit), length: full.length - NSMaxRange(hit))
            }
        }
        guard !hidden.isEmpty else { return source }
        var result = ""
        var end = 0
        for range in hidden.sorted(by: { $0.location < $1.location }) {
            if range.location >= end {
                result += raw.substring(with: NSRange(location: end, length: range.location - end))
                result += mask
            }
            end = max(end, NSMaxRange(range))
        }
        return result + raw.substring(from: end)
    }

    /// Xray sometimes reports only the HTTP target or the final path segment.
    static func linkSecrets(_ value: String) -> [String] {
        guard let parts = URLComponents(string: value) else { return [value] }
        var secrets = [value, parts.percentEncodedPath, parts.path]
        for path in [parts.percentEncodedPath, parts.path] {
            if let last = path.split(separator: "/").last { secrets.append(String(last)) }
        }
        secrets += parts.queryItems?.compactMap(\.value) ?? []
        return secrets
    }

    /// XHTTP permits provider-defined header names, including on a separate
    /// downstream transport. Only treat strings inside header maps as secrets.
    static func headerSecrets(_ extra: String) -> [String] {
        guard let json = try? JSONSerialization.jsonObject(with: Data(extra.utf8)) else { return [] }
        var values: [String] = []
        var stack: [(Any, Bool)] = [(json, false)]
        while let (item, header) = stack.popLast() {
            if let object = item as? [String: Any] {
                for (key, value) in object { stack.append((value, header || key.lowercased() == "headers")) }
            } else if let list = item as? [Any] {
                for value in list { stack.append((value, header)) }
            } else if header, let value = item as? String {
                values.append(value)
            }
        }
        return values
    }

    private static let ansi = try! NSRegularExpression(pattern: #"\x1B\[[0-9;]*m"#)
    private static let url = try! NSRegularExpression(
        pattern: #"(?i)[a-z][a-z0-9+.-]{0,40}(?::|%(?:25)?3a|\\u003a)(?:/|\\/|%(?:25)?2f|\\u002f){2}(?:<[^<>\r\n]+>|[^\s"<>])+"#)
    private static let requestPath = try! NSRegularExpression(
        pattern: #"(?i)(\b(?:get|post|head|put|delete|patch|options)[ \t]+)/[^\s"']*"#)
    private static let query = try! NSRegularExpression(pattern: #"\?[^\s"'<>?]*=[^\s"'<>]+"#)
    // Redact the entire header, including auth schemes, multi-part cookies
    // and values containing spaces. Do not consume the next log line.
    private static let headerNames = #"(?:set-)?cookie|user-agent|x-device-(?:model|os|name)|x-ver-os|x-hwid|subscription-userinfo"#
    private static let foldedHeader = try! NSRegularExpression(
        pattern: #"(?i)(\b(?:\#(headerNames)|(?:proxy-)?authorization|x-api-key)[ \t]*:[ \t]*)[^\r\n]*(?:\r?\n[ \t]+[^\r\n]*)+"#)
    private static let header = try! NSRegularExpression(
        pattern: #"(?i)(\b(?:\#(headerNames))(?:\\?["'])?[ \t]*[:=][ \t]*)[^\r\n]+"#)
    private static let authorization = try! NSRegularExpression(
        pattern: #"(?i)(\b(?:proxy-)?auth(?:orization)?(?:\\?["'])?[ \t]*[:=][ \t]*)(?:["']?(?:bearer|basic|token|<redacted>)[ \t]+[^\s,;}]+|[^\r\n]+)"#)
    private static let bearer = try! NSRegularExpression(pattern: #"(?i)(\bbearer[ \t]+)[^\s,;}]+"#)
    private static let field = try! NSRegularExpression(
        pattern: #"(?i)(\b(?:sni|server(?:[-_]?name)?|endpoint|host(?:name)?|address|short[-_]?id|sid|pbk|spx|user(?:name)?|"#
            + #"(?:access[-_]?|refresh[-_]?|id[-_]?)?token|(?:client[-_]?)?secret|api[-_]?key|hwid|"#
            + #"(?:obfs[-_]?)?password|passwd|pass|device[-_]?id|uuid|user[-_]?id|id|key|psk|pre[-_]?shared[-_]?key|"#
            + #"(?:private|public|secret|peer[-_]?public)[-_]?key|seed|subscription[-_]?url|service[-_]?name|spider[-_]?x|"#
            + #"(?:ws[-_]?|xhttp[-_]?)?path|authority|uri|x[-_]?auth[-_]?token)(?:\\?["'])?[ \t]*[:=][ \t]*)"#
            + #"(?:\\"[^\r\n]*?(?:\\"(?=[ \t]*[,}\]])|(?=\r|\n|$))|"#
            + #""(?:\\[^\r\n]|[^"\\\r\n])*(?:"|(?=\r|\n|$))|'(?:\\[^\r\n]|[^'\\\r\n])*(?:'|(?=\r|\n|$))|[^\s"',;}]+)"#)
    private static let email = try! NSRegularExpression(
        pattern: #"(?<![\w.+%-])[\w.+%-]+(?::[^\s@/"]+)?@[\w.-]+"#)
    private static let uuid = try! NSRegularExpression(
        pattern: #"(?i)\b[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\b"#)
    private static let deviceID = try! NSRegularExpression(pattern: #"(?i)\b[a-f0-9]{16}\b"#)
    private static let ipv6 = try! NSRegularExpression(
        pattern: #"(?i)(?:\b(?:tcp|udp|quic)[46]?:|(?<![a-z0-9:]))(\[?([a-f0-9:]{0,39}:[a-f0-9:]{1,39}(?:\.\d{1,3}){0,3})(?:%[\w.-]+)?(?:\](?::\d+)?)?(?:/[^\s"'<>]*)?)"#)
    private static let ipv4 = try! NSRegularExpression(
        pattern: #"(?i)(?<![\w.])(?:\d{1,3}\.){3}\d{1,3}(?!\d)(?::\d+)?(?:(?:/|%2f)[^\s"'<>]*)?"#)
    private static let domain = try! NSRegularExpression(
        pattern: #"(?i)(?<![\w.-])(?:[\w-]+\.)+\p{L}[\w-]+(?![\w-])\.?(?::\d+)?(?:(?:/|%2f)[^\s"'<>]*)?"#)
    private static let paddedKey = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9+/_-])[A-Za-z0-9+/_-]{22,}={1,2}"#)
    private static let longToken = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_-])[A-Za-z0-9_+-]{28,}(?:[/A-Za-z0-9_+-]*={0,2})"#)
}
