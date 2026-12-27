import Foundation

/// Only canonical origins may be shown or retained. The rest of a redirected
/// link can grant access to the subscription, including its path and query.
enum SubscriptionRedirectIssue: LocalizedError, Equatable, Sendable {
    case approvalRequired(origin: String, destination: String)
    case blocked
    case tooMany

    var errorDescription: String? {
        switch self {
        case .approvalRequired: "Review the new subscription destination before continuing."
        case .blocked: "The subscription returned an unsafe redirect."
        case .tooMany: "The subscription redirected too many times."
        }
    }
}

/// Redirect handling shared in behavior with Northwake for Mac 0.1.2.
/// This layer never emits the URL, profile, identifiers or headers to logs.
enum PanelTransport {
    /// A session that never caches. `URLSession.shared` keeps responses in the
    /// on-disk `URLCache` and serves them back whenever a panel or the CDN in
    /// front of it sends `Cache-Control: max-age` — so "refresh" kept returning
    /// the node list from hours ago, with the hosts the provider had already
    /// moved. The transfer uses a short-lived file which the caller removes.
    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return config
    }

    // Always return the original 3xx. Never send Foundation's proposed
    // request, which can inherit device headers and a custom user agent.
    final class NoAutomaticRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session = URLSession(configuration: configuration(),
                                            delegate: NoAutomaticRedirect(), delegateQueue: nil)

    /// Bound both the advertised size and the bytes accepted from disk.
    static let maxBodyBytes: Int64 = 16 * 1024 * 1024

    /// Only the schemes a panel actually serves, and only with a host.
    /// `file://localhost/…` is otherwise a valid URL that `URLSession` will
    /// happily read.
    static func subscriptionURL(_ urlString: String) -> URL? {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.user == nil, url.password == nil, origin(url) != nil else { return nil }
        return url
    }

    /// Provider-supplied support links must never dispatch arbitrary URL schemes.
    static func providerPage(_ value: String) -> URL? {
        guard let url = subscriptionURL(value), url.scheme?.lowercased() == "https" else { return nil }
        return url
    }

    /// Match the exact scheme, ASCII host and effective port. Keep IP
    /// literals bracketed. No URL path, userinfo, fragment or query survives.
    static func origin(_ url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = URLComponents(url: url, resolvingAgainstBaseURL: false)?.encodedHost?.lowercased(),
              !host.isEmpty,
              host.utf8.count <= 255,
              host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-._[]:".contains($0)) })
        else { return nil }
        let defaultPort = scheme == "https" ? 443 : 80
        let port = url.port ?? defaultPort
        guard (1...65535).contains(port) else { return nil }
        let suffix = port == defaultPort ? "" : ":\(port)"
        return "\(scheme)://\(host)\(suffix)"
    }

    static let maxRedirects = 5

    typealias CurrentCheck = @MainActor @Sendable () -> Bool
    typealias Transport = @Sendable (URLRequest) async throws -> (URL, URLResponse)

    /// Follow a limited number of explicitly checked GETs. Same-origin hops
    /// preserve the provider's request profile. Leaving the original origin
    /// drops custom headers for the remainder of this chain, even on return.
    static func download(_ initial: URLRequest, trustedRedirectOrigins: [String],
                         isCurrent: @escaping CurrentCheck,
                         transport: Transport) async throws -> (URL, HTTPURLResponse) {
        guard let startURL = initial.url, let start = origin(startURL) else {
            throw SubscriptionRedirectIssue.blocked
        }
        var request = initial
        var leftOriginal = false
        for hop in 0...maxRedirects {
            try Task.checkCancellation()
            guard await isCurrent() else { throw CancellationError() }
            let (file, response) = try await transport(request)
            var handingOffFile = false
            defer { if !handingOffFile { try? FileManager.default.removeItem(at: file) } }
            try Task.checkCancellation()
            guard await isCurrent() else { throw CancellationError() }
            guard let http = response as? HTTPURLResponse, let currentURL = request.url,
                  let current = origin(currentURL), let responseURL = http.url,
                  origin(responseURL) == current else { throw SubscriptionRedirectIssue.blocked }
            guard [301, 302, 303, 307, 308].contains(http.statusCode) else {
                handingOffFile = true
                return (file, http)
            }
            guard hop < maxRedirects else { throw SubscriptionRedirectIssue.tooMany }
            guard let value = http.value(forHTTPHeaderField: "Location"), !value.isEmpty,
                  let next = URL(string: value, relativeTo: responseURL)?.absoluteURL,
                  next.user == nil, next.password == nil, let target = origin(next),
                  next.scheme?.lowercased() == "https" || current == target else {
                throw SubscriptionRedirectIssue.blocked
            }
            if target != start {
                guard trustedRedirectOrigins.contains(target) else {
                    throw SubscriptionRedirectIssue.approvalRequired(origin: start, destination: target)
                }
                leftOriginal = true
            }
            if leftOriginal {
                request = URLRequest(url: next, cachePolicy: initial.cachePolicy,
                                     timeoutInterval: initial.timeoutInterval)
                request.setValue("Northwake", forHTTPHeaderField: "User-Agent")
                request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
                request.setValue("no-cache", forHTTPHeaderField: "Pragma")
            } else {
                request.url = next
            }
        }
        throw SubscriptionRedirectIssue.tooMany
    }

    enum Failure: Error {
        case invalidLink, tooLarge
    }

    static func read(_ request: URLRequest, trusted: [String],
                     isCurrent: @escaping CurrentCheck,
                     transport: Transport = { try await session.download(for: $0) })
        async throws -> (Data, HTTPURLResponse) {
        let (file, response) = try await download(request, trustedRedirectOrigins: trusted,
                                                   isCurrent: isCurrent, transport: transport)
        defer { try? FileManager.default.removeItem(at: file) }
        guard response.expectedContentLength <= maxBodyBytes else { throw Failure.tooLarge }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var data = Data()
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            guard data.count + chunk.count <= Int(maxBodyBytes) else { throw Failure.tooLarge }
            data.append(chunk)
        }
        try Task.checkCancellation()
        guard await isCurrent() else { throw CancellationError() }
        return (data, response)
    }
}
