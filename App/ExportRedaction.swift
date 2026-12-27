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
        guard log.utf8.count >= 16_000 else { return log }
        guard let newline = log.firstIndex(where: \.isNewline) else { return "" }
        return String(log[log.index(after: newline)...])
    }

    static func text(_ input: String, knownSecrets: [String] = []) -> String {
        guard !input.isEmpty else { return "" }
        let output = NSMutableString(string: input.replacingOccurrences(of: #"\/"#, with: "/"))
        func replace(_ expression: NSRegularExpression, with template: String = mask) {
            _ = expression.replaceMatches(in: output, range: NSRange(location: 0, length: output.length),
                                          withTemplate: template)
        }
        // Remove whole URLs first. Splitting a link with a partial mask can
        // otherwise expose a short path, query, userinfo or fragment.
        replace(ansi, with: "")
        replace(url)
        replace(requestPath, with: "$1\(mask)")
        replace(query)
        replace(header, with: "$1\(mask)")
        replace(authorization, with: "$1\(mask)")
        replace(bearer, with: "$1\(mask)")
        replace(field, with: "$1\(mask)")
        replace(email)
        replace(uuid)
        replace(deviceID)

        // Check real IPv6 literals locally. Colons alone also match timestamps.
        let source = output as String
        for match in ipv6.matches(in: source, range: NSRange(location: 0, length: output.length)).reversed() {
            guard let range = Range(match.range(at: 1), in: source) else { continue }
            var bytes = in6_addr()
            if inet_pton(AF_INET6, String(source[range]), &bytes) == 1 {
                let start = match.range(at: 1).location
                let literal = NSRange(location: start, length: NSMaxRange(match.range) - start)
                output.replaceCharacters(in: literal, with: mask)
            }
        }
        replace(ipv4)
        replace(domain)
        replace(longToken)

        // Literal in-memory labels and credentials also occur without a field
        // name in Xray messages. Longer strings take precedence over prefixes.
        let known = Set(knownSecrets.filter { $0.count >= 4 && $0.utf16.count <= output.length })
        for value in known.sorted(by: { $0.utf8.count > $1.utf8.count }) {
            _ = output.replaceOccurrences(of: value, with: mask, options: .literal,
                                          range: NSRange(location: 0, length: output.length))
        }
        return output as String
    }

    private static let ansi = try! NSRegularExpression(pattern: #"\x1B\[[0-9;]*m"#)
    private static let url = try! NSRegularExpression(
        pattern: #"(?i)[a-z][a-z0-9+.-]{0,40}(?:://|%3a%2f%2f)(?:<[^<>\r\n]+>|[^\s"<>])+"#)
    private static let requestPath = try! NSRegularExpression(
        pattern: #"(?i)(\b(?:get|post|head|put|delete|patch|options)[ \t]+)/[^\s"']*"#)
    private static let query = try! NSRegularExpression(pattern: #"\?[^\s"'<>?]*=[^\s"'<>]+"#)
    // Redact the entire header, including auth schemes, multi-part cookies
    // and values containing spaces. Do not consume the next log line.
    private static let header = try! NSRegularExpression(
        pattern: #"(?i)(\b(?:(?:set-)?cookie|user-agent)["']?[ \t]*[:=][ \t]*)[^\r\n]+"#)
    private static let authorization = try! NSRegularExpression(
        pattern: #"(?i)(\b(?:proxy-)?auth(?:orization)?["']?[ \t]*[:=][ \t]*)(?:["']?(?:bearer|basic|token|<redacted>)[ \t]+[^\s,;}]+|[^\r\n]+)"#)
    private static let bearer = try! NSRegularExpression(pattern: #"(?i)(\bbearer[ \t]+)[^\s,;}]+"#)
    private static let field = try! NSRegularExpression(
        pattern: #"(?i)(\b(?:sni|server(?:[-_]?name)?|endpoint|host(?:name)?|address|short[-_]?id|sid|pbk|spx|user(?:name)?|"#
            + #"(?:access[-_]?|refresh[-_]?|id[-_]?)?token|(?:client[-_]?)?secret|api[-_]?key|hwid|"#
            + #"(?:obfs[-_]?)?password|passwd|pass|device[-_]?id|uuid|user[-_]?id|id|key|psk|pre[-_]?shared[-_]?key|"#
            + #"(?:private|public)[-_]?key|seed|subscription[-_]?url)["']?[ \t]*[:=][ \t]*)"#
            + #"(?:"(?:\\[^\r\n]|[^"\\\r\n])*(?:"|(?=\r|\n|$))|'(?:\\[^\r\n]|[^'\\\r\n])*(?:'|(?=\r|\n|$))|[^\s"',;}]+)"#)
    private static let email = try! NSRegularExpression(pattern: #"[\w.+%-]+@[\w.-]+"#)
    private static let uuid = try! NSRegularExpression(
        pattern: #"(?i)\b[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\b"#)
    private static let deviceID = try! NSRegularExpression(pattern: #"(?i)\b[a-f0-9]{16}\b"#)
    private static let ipv6 = try! NSRegularExpression(
        pattern: #"(?i)(?:\b(?:tcp|udp|quic)[46]?:|(?<![a-z0-9:]))([a-f0-9:]{0,39}:[a-f0-9:]{1,39}(?:\.\d{1,3}){0,3})(?:%[\w.-]+)?"#)
    private static let ipv4 = try! NSRegularExpression(
        pattern: #"(?<![\w.])(?:\d{1,3}\.){3}\d{1,3}(?!\d)(?::\d+)?"#)
    private static let domain = try! NSRegularExpression(
        pattern: #"(?i)(?<![\w.-])(?:[\w-]+\.)+\p{L}[\w-]+(?![\w-])(?::\d+)?(?:/[^\s"'<>]*)?"#)
    private static let longToken = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_-])[A-Za-z0-9_+-]{28,}(?:[/A-Za-z0-9_+-]*={0,2})"#)
}
