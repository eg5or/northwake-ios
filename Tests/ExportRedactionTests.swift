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

    check(#"""
        2026/12/27 07:54:41.198365 [Info] proxy/vless/outbound: dial tcp:[2001:db8::8]:8443/privateV6
        [07:54:42] lookup 2001:db8::91: no such host
        [Warning] udp6:[fe80::ab%en0]:53 timeout
        dial tcp:192.0.2.77:443/privateV4 read: connection reset by peer
        redirect panel.invalid.:8443%2FshortSecret
        login tinyUser:tinyPass@host.invalid:443 TLS handshake failed
        """#,
        remove: ["2001:", "fe80", "8443", "%en0", "192.0.2", "privateV4", "privateV6",
                 "panel.invalid", "shortSecret", "tinyUser", "tinyPass", "host.invalid"],
        keep: ["2026/12/27 07:54:41.198365 [Info]", "proxy/vless/outbound", "[07:54:42]",
               "no such host", "[Warning]", "timeout", "connection reset by peer", "TLS handshake failed"])
    print("PASS export masks Xray endpoints and HTTP targets without losing failure reasons")

    check(#"""
        HTTP 403 https%253A%252F%252Fprivate.invalid%252FtwiceEncoded
        HTTP 404 https:\u002f\u002fhost.invalid\u002fescapedLink
        X-Device-Model: iPhone99,7
        X-Device-OS: fixtureOS
        X-Ver-OS: 12.34.56
        X-Hwid: sampleDevice
        Subscription-Userinfo: upload=555; download=666; expire=777
        {"extra":"{\"password\":\"secret, with spaces\",\"serviceName\":\"privateRPC\"}"} unavailable
        xhttpPath=/privateTarget authority='hiddenHost' spiderX=tracker ws_path="private WS"
        peer_public_key=peerKey key material AAAAAAAA/BBBBBBBB/CCCCCCCC/DDDDDDDD/EEEEEEE=
        """#,
        remove: ["twiceEncoded", "escapedLink", "iPhone99", "fixtureOS", "12.34.56", "sampleDevice",
                 "upload=555", "expire=777", "secret", "spaces", "privateRPC", "privateTarget",
                 "hiddenHost", "tracker", "private WS", "peerKey", "BBBBBBBB", "EEEEEEE"],
        keep: ["HTTP 403", "HTTP 404", "unavailable", "key material"])
    let folded = "Authorization: Bearer\r\n  fragmentOnly\r\n\tanotherFragment\r\nHTTP 401"
    let protected = ExportRedaction.completeLines(folded)
    precondition(!protected.contains("fragmentOnly") && !protected.contains("anotherFragment"))
    precondition(protected.contains("HTTP 401"))
    print("PASS export masks nested JSON, device metadata, split keys and folded credentials before filtering")

    let values = ExportRedaction.linkSecrets("https://panel.invalid/sub/part%2Dtoken?invite=shortQuery")
    let compound = "alpha [host.invalid] suffix"
    check("diagnosis 🛰 \(compound) part-token part%2Dtoken shortQuery: timed out",
          remove: ["alpha", "host.invalid", "suffix", "part-token", "part%2Dtoken", "shortQuery"],
          keep: ["diagnosis 🛰", "timed out"], known: values + [compound, "host.invalid"])
    print("PASS export masks known values even when a shorter rule overlaps a credential")

    let extra = #"""
        {"headers":{"X-Panel":"tinySession"},"downloadSettings":{"extra":{"headers":{"X-Route":["otherSession"]}}},"mode":"packet-up"}
        """#
    check("packet-up tinySession otherSession reset by peer\n\"secretKey\":\"shortWireKey\"",
          remove: ["tinySession", "otherSession", "shortWireKey"], keep: ["packet-up", "reset by peer"],
          known: ExportRedaction.headerSecrets(extra))
    precondition(ExportRedaction.headerSecrets("{malformed").isEmpty)
    print("PASS export strips provider-specific XHTTP header values and WireGuard secret keys")

    let partial = String(repeating: "x", count: 16_000)
    precondition(ExportRedaction.completeLines(partial).isEmpty)
    precondition(ExportRedaction.completeLines(partial + "\n" + reason) == reason)
    precondition(ExportRedaction.completeLines(reason) == reason)
    precondition(ExportRedaction.text("").isEmpty)
    print("PASS export drops truncated leading credentials")
}
