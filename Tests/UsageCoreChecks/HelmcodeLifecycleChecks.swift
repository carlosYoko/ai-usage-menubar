import Foundation
import UsageCore

// Deterministic lifecycle checks for HelmcodeCoordinator: fakes with gates instead of timers or a network.

@MainActor
private final class Gate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false
    var isWaiting: Bool { continuation != nil }
    func wait() async {
        if opened { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func open() { opened = true; continuation?.resume(); continuation = nil }
}

@MainActor
private final class FakeSession: HelmcodeSessionProviding {
    var stored: [HTTPCookie] = []
    var cookieGate: Gate?
    var clearGate: Gate?
    var cookieCalls = 0
    var clearCalls = 0
    func cookies() async -> [HTTPCookie] {
        cookieCalls += 1
        let snapshot = stored
        if let gate = cookieGate { await gate.wait() }
        return snapshot
    }
    func clearSession() async {
        clearCalls += 1
        stored = []
        if let gate = clearGate { await gate.wait() }
    }
}

private final class FakeFetcher: HelmcodeUsageFetching, @unchecked Sendable {
    @MainActor var calls = 0
    @MainActor var gate: Gate?
    @MainActor var result: Result<HelmcodeUsageReport, HelmcodeError> = .success(lifecycleReport(percent: 80))
    func fetchUsage(cookies: [HTTPCookie], now: Date) async throws -> HelmcodeUsageReport {
        let (gate, result) = await MainActor.run { () -> (Gate?, Result<HelmcodeUsageReport, HelmcodeError>) in
            self.calls += 1
            return (self.gate, self.result)
        }
        if let gate { await gate.wait() }
        return try result.get()
    }
}

private func lifecycleReport(percent: Double) -> HelmcodeUsageReport {
    let quota = HelmcodeQuota(remainingPercent: percent, used: 100 - percent, remaining: percent, total: 100)
    return HelmcodeUsageReport(models: [HelmcodeModelStatus(id: "m", name: "m", quota: quota)])
}

private func sessionCookie(_ value: String = "s1") -> HTTPCookie {
    HTTPCookie(properties: [.name: "session", .value: value, .domain: ".helmcode.com", .path: "/", .secure: "TRUE"])!
}

@MainActor
private struct Rig {
    let session = FakeSession()
    let fetcher = FakeFetcher()
    let coordinator: HelmcodeCoordinator
    let persisted: Box
    @MainActor final class Box { var values: [Bool] = []; var completed = 0 }

    init(wasConnected: Bool = false) {
        let box = Box()
        persisted = box
        coordinator = HelmcodeCoordinator(session: session, fetcher: fetcher, wasConnected: wasConnected,
                                          persistWasConnected: { box.values.append($0) })
        coordinator.onLoginCompleted = { box.completed += 1 }
    }
}

@MainActor
private func acheck(_ condition: @autoclosure @MainActor () async -> Bool, _ message: String) async {
    guard await condition() else { fatalError("FAIL: \(message)") }
}

@MainActor
private func until(_ message: String, _ condition: () -> Bool) async {
    for _ in 0..<2000 {
        if condition() { return }
        await Task.yield()
    }
    fatalError("FAIL: timed out waiting for \(message)")
}

@MainActor
func runHelmcodeLifecycleChecks() async {
    // Parallel refresh: the second call is rejected before any cookie read or request.
    do {
        let rig = Rig()
        rig.session.stored = [sessionCookie()]
        rig.fetcher.gate = Gate()
        let first = Task { await rig.coordinator.refresh() }
        await until("first fetch") { rig.fetcher.calls == 1 }
        await acheck(rig.coordinator.isLoading, "Loading while a refresh holds the slot")
        let cookieCallsBefore = rig.session.cookieCalls
        await acheck(await rig.coordinator.refresh() == false, "Parallel refresh rejected")
        await acheck(rig.session.cookieCalls == cookieCallsBefore && rig.fetcher.calls == 1, "Rejected refresh did no work")
        rig.fetcher.gate?.open()
        await acheck(await first.value, "First refresh succeeds")
        await acheck(rig.coordinator.report?.lowestRemainingPercent == 80 && rig.coordinator.connection == .connected && !rig.coordinator.isLoading, "Refresh state stored")
        await acheck(rig.persisted.values == [true], "wasConnected persisted on success")
    }

    // Sign-out while the quota request is in flight: result discarded, slot released for later work.
    do {
        let rig = Rig()
        rig.session.stored = [sessionCookie()]
        rig.fetcher.gate = Gate()
        let stale = Task { await rig.coordinator.refresh() }
        await until("in-flight fetch") { rig.fetcher.calls == 1 }
        await rig.coordinator.signOut()
        await acheck(rig.coordinator.connection == .signedOut && rig.coordinator.report == nil && !rig.coordinator.isLoading, "Sign-out clears state and loading")
        rig.fetcher.gate?.open()
        await acheck(await stale.value == false, "Stale refresh reports no success")
        await acheck(rig.coordinator.report == nil && rig.coordinator.connection == .signedOut, "Stale result discarded after sign-out")
        await acheck(rig.persisted.values.last == false, "Sign-out persists wasConnected=false")
        rig.fetcher.gate = nil
        rig.session.stored = [sessionCookie("fresh")]
        await acheck(await rig.coordinator.refresh(), "New refresh works after sign-out (slot not stuck)")
    }

    // Stale refresh must not release the slot of a newer refresh that started after sign-out.
    do {
        let rig = Rig()
        rig.session.stored = [sessionCookie()]
        let oldGate = Gate()
        rig.fetcher.gate = oldGate
        let old = Task { await rig.coordinator.refresh() }
        await until("old fetch") { rig.fetcher.calls == 1 }
        await rig.coordinator.signOut()
        rig.session.stored = [sessionCookie("new")]
        let newGate = Gate()
        rig.fetcher.gate = newGate
        let fresh = Task { await rig.coordinator.refresh() }
        await until("new fetch") { rig.fetcher.calls == 2 }
        oldGate.open()
        await acheck(await old.value == false, "Old refresh stale")
        await acheck(rig.coordinator.isLoading, "Old refresh did not clear the newer refresh's loading flag")
        await acheck(await rig.coordinator.refresh() == false, "Slot still held by the newer refresh")
        newGate.open()
        await acheck(await fresh.value, "Newer refresh completes")
    }

    // Sign-out while still reading cookies: no quota request is made afterwards.
    do {
        let rig = Rig()
        rig.session.stored = [sessionCookie()]
        rig.session.cookieGate = Gate()
        let refresh = Task { await rig.coordinator.refresh() }
        await until("cookie read") { rig.session.cookieCalls == 1 }
        await rig.coordinator.signOut()
        rig.session.cookieGate?.open()
        await acheck(await refresh.value == false, "Refresh abandoned when signed out during cookie read")
        await acheck(rig.fetcher.calls == 0 && rig.coordinator.report == nil, "No request after sign-out during cookie read")
    }

    // While signing out nothing new starts; repeated sign-out is a no-op.
    do {
        let rig = Rig()
        rig.session.stored = [sessionCookie()]
        await acheck(await rig.coordinator.refresh(), "Connected before sign-out")
        rig.session.clearGate = Gate()
        let signOut = Task { await rig.coordinator.signOut() }
        await until("clear started") { rig.session.clearCalls == 1 }
        await acheck(rig.coordinator.isSigningOut, "isSigningOut exposed")
        rig.session.stored = [sessionCookie("again")]
        let cookieCalls = rig.session.cookieCalls, fetches = rig.fetcher.calls
        await acheck(await rig.coordinator.refresh() == false, "Refresh blocked while signing out")
        await acheck(rig.session.cookieCalls == cookieCalls && rig.fetcher.calls == fetches, "Blocked refresh did no work")
        await acheck(rig.coordinator.beginLoginAttempt() == nil, "Login blocked while signing out")
        await rig.coordinator.signOut()
        await acheck(rig.session.clearCalls == 1, "Second sign-out ignored")
        rig.session.clearGate?.open()
        await signOut.value
        await acheck(!rig.coordinator.isSigningOut, "Signing-out flag cleared")
        await acheck(rig.coordinator.beginLoginAttempt() != nil, "Login allowed after sign-out")
    }

    // reconnectRequired survives generic failures and clears only on success.
    do {
        let rig = Rig()
        rig.session.stored = [sessionCookie()]
        await acheck(await rig.coordinator.refresh(), "Connected")
        rig.session.stored = []
        await acheck(await rig.coordinator.refresh() == false && rig.coordinator.connection == .reconnectRequired && rig.coordinator.report == nil, "Lost cookies after connecting -> reconnect, no stale quota")
        rig.session.stored = [sessionCookie()]
        rig.fetcher.result = .failure(.httpStatus(500))
        await acheck(await rig.coordinator.refresh() == false, "500 fails")
        await acheck(rig.coordinator.connection == .reconnectRequired, "Generic failure keeps reconnectRequired")
        await acheck(rig.coordinator.error?.contains("500") == true, "Generic failure reported")
        rig.fetcher.result = .failure(.malformedResponse("x"))
        _ = await rig.coordinator.refresh()
        await acheck(rig.coordinator.connection == .reconnectRequired, "Malformed response keeps reconnectRequired")
        rig.fetcher.result = .success(lifecycleReport(percent: 40))
        await acheck(await rig.coordinator.refresh() && rig.coordinator.connection == .connected && rig.coordinator.error == nil, "Success leaves reconnectRequired")
    }
    do {
        let rig = Rig()
        rig.session.stored = [sessionCookie()]
        _ = await rig.coordinator.refresh()
        rig.fetcher.result = .failure(.httpStatus(503))
        _ = await rig.coordinator.refresh()
        await acheck(rig.coordinator.connection == .connected && rig.coordinator.report != nil, "Transient failure keeps connection and last report")
        rig.fetcher.result = .failure(.sessionExpired)
        _ = await rig.coordinator.refresh()
        await acheck(rig.coordinator.connection == .reconnectRequired && rig.coordinator.report == nil, "401/403 -> reconnectRequired, report dropped")
    }
    do {
        // Never connected: anonymous cookies + 401 is simply signed out, not an expired session.
        let rig = Rig()
        rig.session.stored = [sessionCookie("anon")]
        rig.fetcher.result = .failure(.sessionExpired)
        _ = await rig.coordinator.refresh()
        await acheck(rig.coordinator.connection == .signedOut && rig.coordinator.error == nil, "Anonymous cookies are not an expired session")
        // Previously connected at launch + transient failure: connected, not signed out.
        let launch = Rig(wasConnected: true)
        await acheck(launch.coordinator.connection == .connected, "Persisted connection restored at launch")
        launch.session.stored = [sessionCookie()]
        launch.fetcher.result = .failure(.httpStatus(500))
        _ = await launch.coordinator.refresh()
        await acheck(launch.coordinator.connection == .connected, "Transient failure at launch keeps connected")
    }

    // Login attempts: gated by attempt id, cookie fingerprint and a probe cap; nothing after sign-out.
    do {
        let rig = Rig()
        guard let attempt = rig.coordinator.beginLoginAttempt() else { fatalError("FAIL: login attempt expected") }
        await acheck(await rig.coordinator.completeLogin(attempt: attempt + 1) == .stale, "Unknown attempt id is stale")
        await acheck(await rig.coordinator.completeLogin(attempt: attempt) == .notYet && rig.fetcher.calls == 0, "No cookies -> no quota request")
        rig.session.stored = [sessionCookie("anon")]
        rig.fetcher.result = .failure(.sessionExpired)
        await acheck(await rig.coordinator.completeLogin(attempt: attempt) == .notYet, "Anonymous cookies: not signed in yet")
        await acheck(rig.coordinator.connection == .signedOut && rig.coordinator.error == nil, "Pre-login 401 changes nothing visible")
        await acheck(await rig.coordinator.completeLogin(attempt: attempt) == .notYet && rig.fetcher.calls == 1, "Unchanged cookies are not re-probed")
        rig.session.stored = [sessionCookie("signedin")]
        rig.fetcher.result = .success(lifecycleReport(percent: 70))
        await acheck(await rig.coordinator.completeLogin(attempt: attempt) == .signedIn && rig.fetcher.calls == 2, "Changed cookies are probed and succeed")
        await acheck(rig.persisted.completed == 1 && !rig.coordinator.hasActiveLoginAttempt, "Completion fires once and ends the attempt")
        await acheck(await rig.coordinator.completeLogin(attempt: attempt) == .stale && rig.fetcher.calls == 2, "Late signals after completion are ignored")
    }
    do {
        let rig = Rig()
        let attempt = rig.coordinator.beginLoginAttempt()!
        rig.fetcher.result = .failure(.sessionExpired)
        for index in 0..<(HelmcodeCoordinator.maxLoginProbes + 5) {
            rig.session.stored = [sessionCookie("v\(index)")]
            _ = await rig.coordinator.completeLogin(attempt: attempt)
        }
        await acheck(rig.fetcher.calls == HelmcodeCoordinator.maxLoginProbes, "Probes per attempt are capped")
    }
    do {
        let rig = Rig()
        rig.session.stored = [sessionCookie()]
        rig.coordinator.onLoginCompleted = { rig.persisted.completed += 1 }
        let attempt = rig.coordinator.beginLoginAttempt()!
        rig.fetcher.gate = Gate()
        let probe = Task { await rig.coordinator.completeLogin(attempt: attempt) }
        await until("probe fetch") { rig.fetcher.calls == 1 }
        await acheck(await rig.coordinator.completeLogin(attempt: attempt) == .busy, "Probe while slot held reports busy")
        await rig.coordinator.signOut()
        rig.fetcher.gate?.open()
        await acheck(await probe.value == .stale, "Probe finishing after sign-out is stale")
        await acheck(rig.persisted.completed == 0 && rig.coordinator.report == nil && rig.coordinator.connection == .signedOut, "No login completion or state after sign-out")
        let reads = rig.session.cookieCalls
        await acheck(await rig.coordinator.completeLogin(attempt: attempt) == .stale && rig.session.cookieCalls == reads, "Observer signals after sign-out do no work")
    }
    do {
        // A regular refresh that succeeds while the login window is open also completes the attempt.
        let rig = Rig()
        rig.session.stored = [sessionCookie()]
        _ = rig.coordinator.beginLoginAttempt()
        await acheck(await rig.coordinator.refresh() && rig.persisted.completed == 1 && !rig.coordinator.hasActiveLoginAttempt, "Refresh success completes an open attempt")
        let second = rig.coordinator.beginLoginAttempt()!
        rig.coordinator.cancelLoginAttempt()
        await acheck(await rig.coordinator.completeLogin(attempt: second) == .stale, "Cancelled attempt (window closed) is stale")
    }

    runHelmcodePolicyChecks()
    print("Passed: Helmcode lifecycle (parallel refresh, sign-out races, reconnect preservation, login attempts) and navigation policy.")
}

@MainActor
private func runHelmcodePolicyChecks() {
    func url(_ text: String) -> URL { URL(string: text)! }
    for allowed in ["https://cloud.helmcode.com/login", "https://cloud.helmcode.com/dashboard", "https://CLOUD.helmcode.com/verify?token=x",
                    "https://cloud.helmcode.com:443/mfa", "about:blank"] {
        helmcodeCheck(HelmcodeLoginPolicy.decideTopLevel(url(allowed)) == .allow, "Top-level allowed: \(allowed)")
    }
    for denied in ["http://cloud.helmcode.com/login", "https://helmcode.com/pricing", "https://cloud-api.helmcode.com/api/usage/quota",
                   "https://cloud.helmcode.com.evil.example/login", "https://evil.example/cloud.helmcode.com", "https://accounts.google.com/o/oauth2/v2/auth",
                   "https://user@cloud.helmcode.com/login", "https://cloud.helmcode.com:8443/login", "file:///etc/passwd",
                   "javascript:alert(1)", "data:text/html,hi", "https://login.microsoftonline.com/x"] {
        guard case .deny(let message) = HelmcodeLoginPolicy.decideTopLevel(url(denied)) else { fatalError("FAIL: top-level must deny \(denied)") }
        helmcodeCheck(message.contains("Blocked") && message.contains("cloud.helmcode.com"), "Clear denial message for \(denied)")
    }
    helmcodeCheck(HelmcodeLoginPolicy.decideTopLevel(nil) != .allow, "Missing URL denied")
    guard case .deny(let leak) = HelmcodeLoginPolicy.decideTopLevel(url("https://evil.example/path?token=SECRET#frag")) else { fatalError("FAIL") }
    helmcodeCheck(!leak.contains("SECRET") && !leak.contains("path"), "Denial message shows origin only")
    helmcodeCheck(HelmcodeLoginPolicy.originLabel(for: url("https://cloud.helmcode.com/verify?token=SECRET")) == "https://cloud.helmcode.com", "Visible origin never includes the token")
    helmcodeCheck(HelmcodeLoginPolicy.decideSubframe(url("https://challenges.cloudflare.com/x")) == .allow, "HTTPS sub-frames may load")
    helmcodeCheck(HelmcodeLoginPolicy.decideSubframe(url("http://x.example/")) != .allow && HelmcodeLoginPolicy.decideSubframe(url("javascript:1")) != .allow, "Non-HTTPS sub-frames denied")

    helmcodeCheck(HelmcodeLoginPolicy.isCompletionHint(url("https://cloud.helmcode.com/dashboard")), "Dashboard is a completion hint")
    for notHint in ["https://cloud.helmcode.com/login", "https://cloud.helmcode.com/verify?token=x", "https://cloud.helmcode.com/signup",
                    "https://evil.example/dashboard", "http://cloud.helmcode.com/dashboard", "https://helmcode.com/dashboard"] {
        helmcodeCheck(!HelmcodeLoginPolicy.isCompletionHint(url(notHint)), "Not a completion hint: \(notHint)")
    }

    let good = "https://cloud.helmcode.com/verify?token=abc.DEF-123_xyz"
    helmcodeCheck(HelmcodeLoginPolicy.signInLink(from: good)?.absoluteString == good, "Valid sign-in link accepted")
    helmcodeCheck(HelmcodeLoginPolicy.signInLink(from: "  \(good)\n") != nil, "Surrounding whitespace tolerated")
    for bad in ["", "abc", "http://cloud.helmcode.com/verify?token=x", "https://cloud.helmcode.com/verify", "https://cloud.helmcode.com/verify?token=",
                "https://cloud.helmcode.com/verify?token=a&next=https://evil.example", "https://cloud.helmcode.com/verify?token=a&token=b",
                "https://cloud.helmcode.com/verify?token=a#x", "https://cloud.helmcode.com/dashboard?token=a", "https://cloud.helmcode.com/verify/?token=a",
                "https://cloud-api.helmcode.com/verify?token=a", "https://helmcode.com/verify?token=a", "https://evil.example/verify?token=a",
                "https://cloud.helmcode.com.evil.example/verify?token=a", "https://u:p@cloud.helmcode.com/verify?token=a",
                "https://cloud.helmcode.com:8443/verify?token=a", "https://cloud.helmcode.com/verify?code=a", "https://cloud.helmcode.com/verify?token=a b",
                "see https://cloud.helmcode.com/verify?token=a", "javascript:alert(1)"] {
        helmcodeCheck(HelmcodeLoginPolicy.signInLink(from: bad) == nil, "Sign-in link rejected: \(bad)")
    }
}
