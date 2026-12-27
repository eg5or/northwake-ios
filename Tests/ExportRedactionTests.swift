import Foundation

func checkExportRedaction() {
    func check(_ input: String, remove: [String], keep: [String], known: [String] = []) {
        let output = ExportRedaction.text(input, knownSecrets: known)
        for value in remove { precondition(!output.contains(value), "Leaked fixture: \(value)") }
        for value in keep { precondition(output.contains(value), "Missing diagnostic: \(value)") }
    }

    let reason = "09:10:05.123Z Xray 0.1.1 TLS handshake failed (timeout)"
    check("""
        \(reason)
        dial edge.invalid:443 [2001:db8::8]:443 192.0.2.111:853 scoped fe80::9%en0
        fallback ::ffff:192.0.2.10 DNS 2001:0db8:abcd:0012:0001:0002:0003:0004
        dial tcp:2001:db8::8 from udp6:fe80::a%en0
        sni=privateName server_name: "secondName" fixtureAlias user@example.test
        """,
        remove: ["edge.invalid", "2001:", "fe80", "%en0", "192.0.2", "::ffff", "privateName",
                 "secondName", "fixtureAlias", "user@", "example.test"],
        keep: [reason, "dial", "fallback", "DNS"], known: ["fixtureAlias"])
    print("PASS export hides endpoints and leaves timestamps and failure reasons intact")

    for host in ["<redacted>", "<alias>:8443", "sub-1-host", "<Server 1>.invalid", "***"] {
        let input = "refresh https://\(host)/new-secret # failed"
        precondition(ExportRedaction.text(input) == "refresh <redacted> # failed")
    }
    check(#"""
        HTTP 403 https://sample:pw@panel.invalid/sub/pathToken?service=account
        vless://subscriber@node.invalid:443?sid=shortID#privateTag
        "url":"https:\/\/redirect.invalid\/rawCode" fallback ?id=unknown&owner=private
        GET /privatePath?access=restricted HTTP/1.1
        https%3A%2F%2Fencoded.invalid%2FlinkSecret
        https://fixture.invalid/token'WithApostrophe
        """#,
        remove: ["sample", "invalid", "pathToken", "account", "subscriber", "shortID", "privateTag",
                 "rawCode", "unknown", "private", "restricted", "linkSecret", "WithApostrophe"],
        keep: ["HTTP 403", "fallback", "GET", "HTTP/1.1"])
    print("PASS export strips full URLs, partial masks, query strings and request targets")

    check(#"""
        2026-03-19T09:10:05Z Authorization: Bearer abc.xyz HTTP 401
        Proxy-Authorization: Basic bXlzZWNyZXQ=
        Authorization: <redacted> exposedAfterMask
        Authorization: CustomAuth opaqueValue
        Bearer bareCredential
        user=ownerName server=hostAlias id=shortIdentity
        Cookie: a=cookieOne; b=cookieTwo
        {"password":"short phrase, with \"quotes\"","client_secret":"abc123","api_key":"key123"}
        pbk=publicValue sid=ab12 hwid=unit-test x-device-id: otherDevice private_key=shortKey
        00000000-0000-4000-8000-000000000001 AABBCCDDEEFF0011
        13:15:40 DNS lookup failed
        """#,
        remove: ["abc.xyz", "bXlzZWNyZXQ", "exposedAfterMask", "cookieOne", "cookieTwo",
                 "phrase", "quotes", "abc123", "key123", "publicValue", "ab12", "unit-test",
                 "otherDevice", "shortKey", "00000000", "AABBCCDD", "opaqueValue",
                 "bareCredential", "ownerName", "hostAlias", "shortIdentity"],
        keep: ["2026-03-19T09:10:05Z", "HTTP 401", "13:15:40 DNS lookup failed"])
    print("PASS export strips authorization, cookies, identifiers and quoted secrets")

    let partial = String(repeating: "x", count: 16_000)
    precondition(ExportRedaction.completeLines(partial).isEmpty)
    precondition(ExportRedaction.completeLines(partial + "\n" + reason) == reason)
    precondition(ExportRedaction.completeLines(reason) == reason)
    precondition(ExportRedaction.text("").isEmpty)
    print("PASS export drops truncated leading credentials")
}
