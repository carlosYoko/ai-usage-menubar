import Foundation

/// Which browser cookies may be sent to the fixed Helmcode quota endpoint.
public enum HelmcodeCookieScope {
    public static let quotaURL = URL(string: "https://cloud-api.helmcode.com/api/usage/quota")!
    public static let loginURL = URL(string: "https://cloud.helmcode.com/login")!

    /// Cookie domain without any leading dot, lowercased.
    private static func domain(_ cookie: HTTPCookie) -> String {
        var domain = cookie.domain.lowercased()
        if domain.hasPrefix(".") { domain.removeFirst() }
        return domain
    }

    /// WebKit/Foundation mark domain cookies (`Domain=` attribute) with a leading dot; no dot means host-only.
    private static func isHostOnly(_ cookie: HTTPCookie) -> Bool { !cookie.domain.hasPrefix(".") }

    /// True for any cookie that belongs to helmcode.com or a subdomain (used by sign-out).
    public static func isHelmcodeCookie(_ cookie: HTTPCookie) -> Bool {
        let domain = domain(cookie)
        return domain == "helmcode.com" || domain.hasSuffix(".helmcode.com")
    }

    /// True when a browser would send `cookie` to the quota URL (RFC 6265 domain/path matching, expiry).
    /// Host-only cookies (no leading dot) match only their exact host, so a host-only `helmcode.com`
    /// cookie is never sent to `cloud-api.helmcode.com`; domain cookies (leading dot) also match subdomains.
    public static func appliesToQuotaRequest(_ cookie: HTTPCookie, now: Date = .now) -> Bool {
        let host = quotaURL.host!.lowercased()
        let domain = domain(cookie)
        guard isHelmcodeCookie(cookie) else { return false }
        if isHostOnly(cookie) {
            guard domain == host else { return false }
        } else {
            guard domain == host || host.hasSuffix("." + domain) else { return false }
        }
        if let expires = cookie.expiresDate, expires <= now { return false }
        let path = cookie.path.isEmpty ? "/" : cookie.path
        let requestPath = quotaURL.path
        guard requestPath == path || requestPath.hasPrefix(path.hasSuffix("/") ? path : path + "/") else { return false }
        return !cookie.value.isEmpty
    }

    public static func quotaCookies(from cookies: [HTTPCookie], now: Date = .now) -> [HTTPCookie] {
        cookies.filter { appliesToQuotaRequest($0, now: now) }
    }
}

/// Abstraction over the quota request so session lifecycle logic can be checked without a network.
public protocol HelmcodeUsageFetching: Sendable {
    func fetchUsage(cookies: [HTTPCookie], now: Date) async throws -> HelmcodeUsageReport
}

/// Fetches Helmcode quota using a web-login session. Each request uses a fresh ephemeral URLSession with no
/// cookie storage or cache; cookies are attached manually and redirects are never followed.
public final class HelmcodeClient: HelmcodeUsageFetching, @unchecked Sendable {
    private let protocolClasses: [AnyClass]
    private static let maxBodyBytes = 1_000_000

    public init(protocolClasses: [AnyClass] = []) {
        self.protocolClasses = protocolClasses
    }

    public func fetchUsage(cookies: [HTTPCookie], now: Date = .now) async throws -> HelmcodeUsageReport {
        let scoped = HelmcodeCookieScope.quotaCookies(from: cookies, now: now)
        guard !scoped.isEmpty else { throw HelmcodeError.noSession }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        if !protocolClasses.isEmpty { configuration.protocolClasses = protocolClasses }
        let session = URLSession(configuration: configuration, delegate: NoRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: HelmcodeCookieScope.quotaURL)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (field, value) in HTTPCookie.requestHeaderFields(with: scoped) { request.setValue(value, forHTTPHeaderField: field) }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.url?.host?.lowercased() == HelmcodeCookieScope.quotaURL.host else {
            throw HelmcodeError.malformedResponse("unexpected response origin")
        }
        switch http.statusCode {
        case 200..<300: break
        case 300..<400: throw HelmcodeError.unexpectedRedirect
        case 401, 403: throw HelmcodeError.sessionExpired
        default: throw HelmcodeError.httpStatus(http.statusCode)
        }
        guard data.count <= Self.maxBodyBytes else { throw HelmcodeError.malformedResponse("response too large") }
        return try HelmcodeUsageReport.parse(data, now: now)
    }
}

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
