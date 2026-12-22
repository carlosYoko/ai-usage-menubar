import Foundation
import UsageCore

let helmcodeRealFixture = #"""
{"periodStart":"2026-12-01","tier":"starter","models":[
{"model":"deepseek-v4-flash","tokensUsed":1798214651,"cap":10000000000,"remaining":8201785349,"entitled":true,"tierCap":10000000000,"fundedBy":"plan","unit":"weighted_tokens"},
{"model":"glm5.3","tokensUsed":0,"cap":2000000000,"remaining":0,"entitled":false,"fundedBy":"plan"},
{"model":"qwen4-35b-a3b-abl","tokensUsed":0,"cap":0,"remaining":0,"entitled":false,"fundedBy":"pack","pack":{"remainingTokens":5000000000,"totalTokens":5000000000,"packs":1,"nextExpiresAt":"2027-06-17T11:05:11.44627Z"}}
]}
"""#

func runHelmcodeChecks() async throws {
    let now = Date(timeIntervalSince1970: 1_796_000_000) // 2026-11-30, before the fixture's period ends
    let report = try HelmcodeUsageReport.parse(Data(helmcodeRealFixture.utf8), now: now)
    helmcodeCheck(report.models.map(\.id) == ["deepseek-v4-flash", "qwen4-35b-a3b-abl"], "Helmcode real fixture keeps entitled plan + pack models only")
    helmcodeCheck(report.tier == "starter", "Helmcode tier preserved")

    let deepseek = report.models[0]
    helmcodeCheck(deepseek.unit == "weighted_tokens" && deepseek.fundedBy == "plan", "Helmcode unit/funding preserved")
    let plan = deepseek.quota
    // remaining / cap = 8_201_785_349 / 10_000_000_000
    helmcodeCheck(abs(plan.remainingPercent - 82.01785349) < 1e-9, "Deepseek remaining percent is remaining/cap")
    helmcodeCheck(plan.used == 1_798_214_651 && plan.total == 10_000_000_000 && plan.remaining == 8_201_785_349, "Deepseek raw weighted tokens preserved")
    guard case .approximateMonthlyReset(let monthly) = deepseek.reset else { fatalError("FAIL: plan reset must be approximate monthly") }
    helmcodeCheck(monthly == Date(timeIntervalSince1970: 1_798_761_600), "Monthly reset inferred as 2027-01-01 UTC from periodStart 2026-12-01")

    let pack = report.models[1]
    let packQuota = pack.quota
    helmcodeCheck(packQuota.remainingPercent == 100 && packQuota.remaining == 5_000_000_000 && packQuota.packs == 1, "Pack-funded model uses pack values despite entitled=false")
    guard case .packExpiry(let expiry) = pack.reset else { fatalError("FAIL: pack reset must be expiry") }
    helmcodeCheck(expiry == Date(timeIntervalSince1970: 1_813_230_311), "Pack expiry parses 5-digit fractional seconds")
    helmcodeCheck(report.lowestRemainingPercent.map { abs($0 - 82.01785349) < 1e-9 } == true, "Lowest percent drives menu bar")

    // Empty / non-entitled only: no models, nothing unlimited.
    let empty = try HelmcodeUsageReport.parse(Data(#"{"periodStart":"2026-12-01","models":[]}"#.utf8), now: now)
    helmcodeCheck(empty.models.isEmpty && empty.lowestRemainingPercent == nil, "Empty report shows nothing")
    let nonEntitled = try HelmcodeUsageReport.parse(Data(#"{"models":[{"model":"m","cap":0,"remaining":0,"tokensUsed":0,"entitled":false,"fundedBy":"plan"}]}"#.utf8), now: now)
    helmcodeCheck(nonEntitled.models.isEmpty, "Non-entitled plan model excluded")
    // Without periodStart the monthly reset is inferred from now.
    let noPeriod = try HelmcodeUsageReport.parse(Data(#"{"models":[{"model":"m","cap":10,"remaining":5,"tokensUsed":5,"entitled":true,"fundedBy":"plan"}]}"#.utf8), now: now)
    helmcodeCheck(noPeriod.models.first?.reset == .approximateMonthlyReset(Date(timeIntervalSince1970: 1_796_083_200)), "Missing periodStart infers next month from now")
    // Unverified server fields are NOT interpreted: `unlimited` never produces unlimited, and explicit
    // resetsAt/periodEnd never override the estimated calendar-month reset.
    let ignored = try HelmcodeUsageReport.parse(Data(#"{"periodStart":"2026-12-01","resetsAt":"2026-12-09T00:00:00Z","periodEnd":"2026-12-15","models":[{"model":"m","unlimited":true,"cap":10,"remaining":5,"tokensUsed":5,"entitled":true,"fundedBy":"plan"}]}"#.utf8), now: now)
    helmcodeCheck(ignored.models.first?.quota.remainingPercent == 50, "unlimited flag ignored; real cap/remaining used")
    helmcodeCheck(ignored.models.first?.reset == .approximateMonthlyReset(Date(timeIntervalSince1970: 1_798_761_600)), "resetsAt/periodEnd ignored; estimated calendar reset kept")
    do {
        _ = try HelmcodeUsageReport.parse(Data(#"{"models":[{"model":"m","unlimited":true,"entitled":true,"fundedBy":"plan"}]}"#.utf8), now: now)
        fatalError("FAIL: unlimited without cap/remaining must not be guessed as unlimited")
    } catch is HelmcodeError {}
    do {
        _ = try HelmcodeUsageReport.parse(Data(#"{"resetsAt":"garbage","models":[]}"#.utf8), now: now)
    } catch { fatalError("FAIL: ignored resetsAt must not be validated: \(error)") }

    // Negative shapes must throw, not guess.
    let wrap = { (model: String) in #"{"periodStart":"2026-12-01","models":[\#(model)]}"# }
    let bad: [(String, String)] = [
        ("not json", "nope"),
        ("array root", "[]"),
        ("models missing", #"{"tier":"x"}"#),
        ("string number", wrap(#"{"model":"m","tokensUsed":"1","cap":10,"remaining":9,"entitled":true,"fundedBy":"plan"}"#)),
        ("negative number", wrap(#"{"model":"m","tokensUsed":1,"cap":10,"remaining":-9,"entitled":true,"fundedBy":"plan"}"#)),
        ("bool as number", wrap(#"{"model":"m","tokensUsed":1,"cap":true,"remaining":9,"entitled":true,"fundedBy":"plan"}"#)),
        ("remaining > cap", wrap(#"{"model":"m","tokensUsed":1,"cap":10,"remaining":11,"entitled":true,"fundedBy":"plan"}"#)),
        ("entitled zero cap", wrap(#"{"model":"m","tokensUsed":0,"cap":0,"remaining":0,"entitled":true,"fundedBy":"plan"}"#)),
        ("entitled missing", wrap(#"{"model":"m","tokensUsed":1,"cap":10,"remaining":9,"fundedBy":"plan"}"#)),
        ("unknown fundedBy", wrap(#"{"model":"m","tokensUsed":1,"cap":10,"remaining":9,"entitled":true,"fundedBy":"gift"}"#)),
        ("pack missing", wrap(#"{"model":"m","entitled":false,"fundedBy":"pack"}"#)),
        ("pack remaining > total", wrap(#"{"model":"m","fundedBy":"pack","pack":{"remainingTokens":6,"totalTokens":5,"packs":1}}"#)),
        ("pack bad date", wrap(#"{"model":"m","fundedBy":"pack","pack":{"remainingTokens":5,"totalTokens":5,"packs":1,"nextExpiresAt":"soon"}}"#)),
        ("bad periodStart", #"{"periodStart":"Dec","models":[]}"#),
        ("model not object", wrap("7")),
        ("duplicate model", wrap(#"{"model":"m","unlimited":true,"entitled":true,"fundedBy":"plan"},{"model":"m","unlimited":true,"entitled":true,"fundedBy":"plan"}"#)),
    ]
    for (name, payload) in bad {
        do {
            _ = try HelmcodeUsageReport.parse(Data(payload.utf8), now: now)
            fatalError("FAIL: Helmcode parser must reject \(name)")
        } catch is HelmcodeError {}
    }

    // Cookie scoping.
    func cookie(_ name: String, domain: String, path: String = "/", expires: Date? = nil) -> HTTPCookie {
        var props: [HTTPCookiePropertyKey: Any] = [.name: name, .value: "v-\(name)", .domain: domain, .path: path, .secure: "TRUE"]
        if let expires { props[.expires] = expires }
        return HTTPCookie(properties: props)!
    }
    let cookies = [
        cookie("api", domain: "cloud-api.helmcode.com"),
        cookie("hostapex", domain: "helmcode.com"),             // host-only apex: never sent to a subdomain
        cookie("hostweb", domain: "cloud.helmcode.com"),
        cookie("sub", domain: "x.cloud-api.helmcode.com"),
        cookie("dotapi", domain: ".cloud-api.helmcode.com"),    // leading-dot exact host: allowed
        cookie("dotweb", domain: ".cloud.helmcode.com"),
        cookie("dotcom", domain: ".com"),
        cookie("parent", domain: ".helmcode.com"),
        cookie("webonly", domain: "cloud.helmcode.com"),
        cookie("other", domain: "example.com"),
        cookie("evil", domain: "nothelmcode.com"),
        cookie("wrongpath", domain: "cloud-api.helmcode.com", path: "/admin"),
        cookie("expired", domain: "cloud-api.helmcode.com", expires: now.addingTimeInterval(-10)),
    ]
    helmcodeCheck(Set(HelmcodeCookieScope.quotaCookies(from: cookies, now: now).map(\.name)) == ["api", "parent", "dotapi"], "Only applicable Helmcode cookies are sent (host-only apex/web/subdomain excluded)")
    for name in ["hostapex", "hostweb", "sub", "dotweb", "dotcom", "webonly", "other", "evil", "wrongpath", "expired"] {
        helmcodeCheck(!HelmcodeCookieScope.quotaCookies(from: cookies, now: now).contains { $0.name == name }, "\(name) must not be sent to cloud-api")
    }
    helmcodeCheck(HelmcodeCookieScope.appliesToQuotaRequest(cookie("p", domain: ".helmcode.com"), now: now), "Leading-dot apex domain cookie matches cloud-api")
    helmcodeCheck(!HelmcodeCookieScope.appliesToQuotaRequest(cookie("p", domain: "helmcode.com"), now: now), "Host-only apex cookie does not match cloud-api")
    helmcodeCheck(Set(cookies.filter(HelmcodeCookieScope.isHelmcodeCookie).map(\.name)) == ["api", "hostapex", "hostweb", "sub", "dotapi", "dotweb", "parent", "webonly", "wrongpath", "expired"], "Sign-out scope covers only helmcode.com cookies")

    // HTTP behavior via URLProtocol mock: no network.
    let client = HelmcodeClient(protocolClasses: [HelmcodeMockProtocol.self])
    let sendable = cookies
    HelmcodeMockProtocol.set { request in
        helmcodeCheck(request.url == HelmcodeCookieScope.quotaURL && request.httpMethod == "GET", "Request targets fixed quota URL")
        let header = request.value(forHTTPHeaderField: "Cookie") ?? ""
        helmcodeCheck(header.contains("api=v-api") && header.contains("parent=v-parent") && !header.contains("webonly") && !header.contains("hostapex") && !header.contains("hostweb") && !header.contains("evil") && !header.contains("expired"), "Cookie header scoped")
        helmcodeCheck(request.value(forHTTPHeaderField: "Authorization") == nil, "No API key or bearer fallback")
        return (200, [:], Data(helmcodeRealFixture.utf8))
    }
    let fetched = try await client.fetchUsage(cookies: sendable, now: now)
    helmcodeCheck(fetched.models.count == 2, "Helmcode client fetches and parses")

    func expect(_ expected: HelmcodeError, status: Int, headers: [String: String] = [:], body: String = "{}", _ message: String) async {
        HelmcodeMockProtocol.set { _ in (status, headers, Data(body.utf8)) }
        do {
            _ = try await client.fetchUsage(cookies: sendable, now: now)
            fatalError("FAIL: \(message): expected error")
        } catch let error as HelmcodeError {
            helmcodeCheck(error == expected, "\(message): got \(error)")
        } catch { fatalError("FAIL: \(message): \(error)") }
    }
    await expect(.sessionExpired, status: 401, "401 requires reconnect")
    await expect(.sessionExpired, status: 403, "403 requires reconnect")
    await expect(.httpStatus(500), status: 500, "500 reported")
    await expect(.unexpectedRedirect, status: 302, headers: ["Location": "https://evil.example/steal"], "Redirect blocked")
    await expect(.malformedResponse("models missing"), status: 200, "Unknown 200 shape fails")
    helmcodeCheck(HelmcodeMockProtocol.requestedHosts() == ["cloud-api.helmcode.com"], "Redirect target was never requested")
    do {
        _ = try await client.fetchUsage(cookies: [cookie("webonly", domain: "cloud.helmcode.com")], now: now)
        fatalError("FAIL: no applicable cookie must not hit network")
    } catch let error as HelmcodeError { helmcodeCheck(error == .noSession, "No applicable cookies -> noSession") }

    print("Passed: Helmcode parser (real fixture, pack, non-entitled, negatives), cookie scope, mocked HTTP status/redirect.")
}

func helmcodeCheck(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError("FAIL: \(message)") }
}

final class HelmcodeMockProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> (Int, [String: String], Data)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: Handler?
    nonisolated(unsafe) private static var hosts: [String] = []

    static func set(_ handler: @escaping Handler) { lock.lock(); self.handler = handler; lock.unlock() }
    static func requestedHosts() -> Set<String> { lock.lock(); defer { lock.unlock() }; return Set(hosts) }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.lock.lock()
        Self.hosts.append(request.url?.host ?? "")
        let handler = Self.handler
        Self.lock.unlock()
        guard let handler, let url = request.url else { return }
        let (status, headers, body) = handler(request)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        if (300..<400).contains(status), let location = headers["Location"], let target = URL(string: location) {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
