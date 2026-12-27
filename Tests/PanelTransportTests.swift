import Foundation
import os

/// The only transport used here writes scripted responses to a private test
/// directory. A request past the end of a script is always a failure.
@MainActor
private final class PanelScript {
    struct Reply: Sendable {
        var status = 200
        var location: String?
        var responseURL: URL?
        var nonHTTP = false
        var advertised: Int64?
        var size: Int64?
    }

    let directory: URL
    let origin = "https://panel.invalid"
    let privateHeaders = ["X-Hwid", "X-Device-OS", "X-Ver-OS", "X-Device-Model",
                          "Authorization", "Cookie", "Referer", "X-Test-Profile"]
    private(set) var requests: [URLRequest] = []

    init(directory: URL) { self.directory = directory }

    private func send(_ request: URLRequest, replies: [Reply]) throws -> (URL, URLResponse) {
        let index = requests.count
        precondition(replies.indices.contains(index), "Unexpected extra panel request")
        requests.append(request)
        let reply = replies[index]
        let url = reply.responseURL ?? request.url!
        let file = directory.appendingPathComponent(UUID().uuidString)
        try Data("fixture".utf8).write(to: file)
        if let size = reply.size {
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.truncate(atOffset: UInt64(size))
        }
        if reply.nonHTTP {
            return (file, URLResponse(url: url, mimeType: nil, expectedContentLength: 7,
                                      textEncodingName: nil))
        }
        var headers = [String: String]()
        headers["Location"] = reply.location
        if let size = reply.advertised { headers["Content-Length"] = String(size) }
        return (file, HTTPURLResponse(url: url, statusCode: reply.status,
                                      httpVersion: "HTTP/1.1", headerFields: headers)!)
    }

    func read(_ replies: [Reply], from source: String? = nil, trusted: [String] = [],
              current: @escaping PanelTransport.CurrentCheck = { true }) async throws -> (Data, HTTPURLResponse) {
        requests = []
        var initial = URLRequest(url: URL(string: source ?? (origin + "/sub/fixture"))!)
        for key in privateHeaders + ["User-Agent"] {
            initial.setValue("fixture", forHTTPHeaderField: key)
        }
        defer {
            let files = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
            precondition(files?.isEmpty == true, "Temporary panel response survived the request")
        }
        return try await PanelTransport.read(initial, trusted: trusted, isCurrent: current,
                                             transport: { try await self.send($0, replies: replies) })
    }

    func assertAnonymous(_ request: URLRequest) {
        precondition(request.value(forHTTPHeaderField: "User-Agent") == "Northwake")
        precondition(request.value(forHTTPHeaderField: "Cache-Control") == "no-cache")
        precondition(request.value(forHTTPHeaderField: "Pragma") == "no-cache")
        for key in privateHeaders { precondition(request.value(forHTTPHeaderField: key) == nil) }
    }

    func reject(_ replies: [Reply], trusted: [String] = [],
                expecting issue: SubscriptionRedirectIssue) async throws {
        do {
            _ = try await read(replies, trusted: trusted)
            preconditionFailure("Redirect unexpectedly accepted")
        } catch let actual as SubscriptionRedirectIssue {
            precondition(actual == issue)
            precondition(!actual.localizedDescription.contains("private-path"))
            precondition(!actual.localizedDescription.contains("hidden-query"))
        }
        precondition(requests.count == replies.count)
    }
}

@MainActor
func checkPanelTransport() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let script = PanelScript(directory: directory)
    let origin = script.origin
    let mirror = "https://mirror.invalid"
    let alternate = origin + ":8443"

    for (link, expected) in [
        ("https://[2001:DB8::1]:8443/private", "https://[2001:db8::1]:8443"),
        ("https://[::1]:443/?next=:8443", "https://[::1]"),
        ("http://[::1]/:8443", "http://[::1]"),
        ("HTTPS://BÜCHER.invalid:443/path?x=1", "https://xn--bcher-kva.invalid"),
        ("http://PANEL.invalid:80/", "http://panel.invalid"),
        ("https://panel.invalid:65535#", "https://panel.invalid:65535"),
    ] {
        precondition(PanelTransport.subscriptionURL(link).flatMap(PanelTransport.origin) == expected)
        precondition(URL(string: expected).flatMap(PanelTransport.origin) == expected)
    }
    for host in ["panel.invalid:", "panel.invalid:0", "panel.invalid:65536",
                 "panel.invalid:999999999999999999999999", "panel.invalid:-1",
                 "panel.invalid:abc", "[::1]:", "[::1]:65536", "user@panel.invalid",
                 "user:pass@panel.invalid", ":pass@panel.invalid", "@panel.invalid"] {
        let link = "https://\(host)/private-path"
        precondition(PanelTransport.subscriptionURL(link) == nil)
        precondition(PanelTransport.providerPage(link) == nil)
        precondition(URL(string: link).flatMap(PanelTransport.origin) == nil)
    }
    for invalid in ["https://user:pass@panel.invalid/private-path", "file:///test", "ftp://panel.invalid/"] {
        do {
            _ = try await script.read([], from: invalid)
            preconditionFailure("An invalid initial URL reached the transport")
        } catch SubscriptionRedirectIssue.blocked {
            precondition(script.requests.isEmpty)
        }
    }
    print("PASS IPv6 and IDNA origins, exact valid ports and no initial user info")

    let plain = "http://panel.invalid/subscription"
    _ = try await script.read([
        .init(status: 301, location: "/next"),
        .init(status: 302, location: origin + "/upgraded"), .init()
    ], from: plain, trusted: [origin])
    precondition(script.requests.count == 3)
    for request in script.requests { script.assertAnonymous(request) }
    let (_, denied) = try await script.read([.init(status: 403)], from: plain)
    precondition(denied.statusCode == 403 && script.requests.count == 1)
    script.assertAnonymous(script.requests[0])
    do {
        _ = try await script.read([.init(status: 302, location: "http://mirror.invalid/")],
                                  from: plain, trusted: ["http://mirror.invalid"])
        preconditionFailure("An HTTP origin change was allowed")
    } catch SubscriptionRedirectIssue.blocked {
        precondition(script.requests.count == 1)
    }
    print("PASS plain HTTP is anonymous from the first request, including approved HTTPS upgrades")

    for code in [URLError.Code.cannotConnectToHost, .cancelled] {
        do {
            let request = URLRequest(url: URL(string: origin + "/private-path")!)
            _ = try await PanelTransport.read(request, trusted: [], isCurrent: { true }) { request in
                throw URLError(code, userInfo: [
                    "legacy-failing-url-string": request.url!.absoluteString,
                    NSURLErrorFailingURLErrorKey: request.url!,
                    NSLocalizedDescriptionKey: "Failure at private-path",
                ])
            }
            preconditionFailure("A failed network request succeeded")
        } catch let error as URLError {
            precondition(error.code == code && error.failingURL == nil)
            precondition((error as NSError).userInfo["legacy-failing-url-string"] == nil)
            precondition(!error.localizedDescription.contains("private-path"))
        }
    }
    print("PASS network and cancellation codes survive without the private URL")

    let config = PanelTransport.configuration()
    precondition(config.urlCache == nil && config.urlCredentialStorage == nil)
    precondition(config.httpCookieStorage == nil && !config.httpShouldSetCookies)
    precondition(config.requestCachePolicy == .reloadIgnoringLocalAndRemoteCacheData)
    // Invoke the delegate directly with a suspended task. Never resume it.
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let initial = URL(string: origin)!
    let task = session.downloadTask(with: initial)
    let redirect = HTTPURLResponse(url: initial, statusCode: 302, httpVersion: nil,
                                   headerFields: ["Location": mirror])!
    let decisions = OSAllocatedUnfairLock(initialState: [Bool]())
    PanelTransport.NoAutomaticRedirect().urlSession(
        session, task: task, willPerformHTTPRedirection: redirect,
        newRequest: URLRequest(url: URL(string: mirror)!)
    ) { next in decisions.withLock { $0.append(next == nil) } }
    precondition(task.state == .suspended && decisions.withLock { $0 } == [true])

    let (data, response) = try await script.read([
        .init(status: 301, location: "../v2/path"),
        .init(status: 303, location: "https://PANEL.invalid:443/finish"), .init()
    ])
    precondition(response.statusCode == 200 && data == Data("fixture".utf8))
    precondition(script.requests.count == 3 && script.requests[1].url?.path == "/v2/path")
    for request in script.requests {
        for header in script.privateHeaders + ["User-Agent"] {
            precondition(request.value(forHTTPHeaderField: header) == "fixture")
        }
    }
    print("PASS no automatic follow, no cached state and same-origin profile preservation")

    for destination in [alternate, mirror, "https://branch.panel.invalid", "https://[2001:db8::1]:8443"] {
        try await script.reject([.init(status: 307, location: destination + "/private-path?id=hidden-query")],
                                trusted: [origin + ":9443", mirror + ":8443"],
                                expecting: .approvalRequired(origin: origin, destination: destination))
    }
    _ = try await script.read([
        .init(status: 308, location: "//mirror.invalid/first"),
        .init(status: 302, location: "./more"),
        .init(status: 307, location: alternate + "/new-port"),
        .init(status: 301, location: origin + "/back"), .init()
    ], trusted: [mirror, alternate])
    precondition(script.requests.count == 5)
    precondition(script.requests[2].url?.absoluteString == mirror + "/more")
    precondition(script.requests[3].url?.port == 8443)
    precondition(script.requests.last?.url?.absoluteString == origin + "/back")
    for request in script.requests.dropFirst() { script.assertAnonymous(request) }
    try await script.reject([.init(status: 301, location: mirror), .init(status: 302, location: alternate)],
                            trusted: [mirror], expecting: .approvalRequired(origin: origin, destination: alternate))
    print("PASS exact origin and port approval, stripped headers through every subsequent hop")

    let unsafe: [String?] = [nil, "", "http://panel.invalid/path", "http://mirror.invalid/path",
                             "https://fixture@panel.invalid/path", "file:///test", "data:text/plain,test",
                             "//user:pass@panel.invalid/path", "//panel.invalid:65536/path",
                             "https://[::1]:999999999999999999999999/path"]
    for value in unsafe {
        try await script.reject([.init(status: 302, location: value)],
                                trusted: ["http://panel.invalid", "http://mirror.invalid"], expecting: .blocked)
    }
    try await script.reject([.init(nonHTTP: true)], expecting: .blocked)
    try await script.reject([.init(responseURL: URL(string: mirror))], trusted: [mirror], expecting: .blocked)
    // HTTP errors are passed up for the subscription layer to interpret.
    let (_, failure) = try await script.read([.init(status: 503, location: mirror)])
    precondition(failure.statusCode == 503 && script.requests.count == 1)
    let hop = PanelScript.Reply(status: 302, location: "/next")
    _ = try await script.read(Array(repeating: hop, count: 5) + [.init()])
    precondition(script.requests.count == 6)
    try await script.reject(Array(repeating: hop, count: 6), expecting: .tooMany)
    print("PASS downgrade and response checks, exactly five redirects allowed")

    do {
        _ = try await script.read([hop], current: { script.requests.isEmpty })
        preconditionFailure("A superseded refresh followed another hop")
    } catch is CancellationError {
        precondition(script.requests.count == 1)
    }
    let cancelled = Task { @MainActor in
        _ = try await script.read([])
    }
    cancelled.cancel()
    do {
        try await cancelled.value
        preconditionFailure("A cancelled refresh started")
    } catch is CancellationError {
        precondition(script.requests.isEmpty)
    }
    print("PASS cancellation before sending and invalidation during a redirect")

    let limit = PanelTransport.maxBodyBytes
    precondition(limit == 16 * 1024 * 1024)
    for reply in [PanelScript.Reply(advertised: limit + 1),
                  PanelScript.Reply(advertised: 7, size: limit + 1)] {
        do {
            _ = try await script.read([reply])
            preconditionFailure("Oversized subscription accepted")
        } catch PanelTransport.Failure.tooLarge {}
    }
    let (exact, _) = try await script.read([.init(advertised: limit, size: limit)])
    precondition(exact.count == Int(limit))
    print("PASS advertised and actual size limits, all temporary responses cleaned up")
}
