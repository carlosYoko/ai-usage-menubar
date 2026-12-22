import Foundation

public enum HelmcodeConnection: Sendable, Equatable {
    case signedOut
    case connected
    case reconnectRequired
}

/// The browser-side half of the Helmcode session (a web view's cookie jar in the app, a fake in checks).
@MainActor
public protocol HelmcodeSessionProviding: AnyObject {
    /// Helmcode cookies currently stored (scoping for the quota request happens here in UsageCore).
    func cookies() async -> [HTTPCookie]
    /// Stops any page activity, then deletes helmcode.com cookies and site data. Must also end any login observation.
    func clearSession() async
}

/// Owns all Helmcode session state and the refresh/sign-in/sign-out lifecycle, independent of UI and WebKit.
///
/// Concurrency rules (all on the main actor, but every `await` is a suspension point):
/// - A refresh takes the single in-flight slot and captures the generation *before* its first suspension.
/// - After every `await` the generation is re-checked; sign-out bumps it, so stale results are discarded.
/// - While signing out, no new work (refresh, login attempt) is accepted.
/// - A generic failure never downgrades `reconnectRequired`.
@MainActor
public final class HelmcodeCoordinator {
    public enum LoginProbeResult: Equatable, Sendable {
        case signedIn
        /// No usable session yet (or nothing changed since the last probe); no quota request was made.
        case notYet
        /// Another refresh holds the slot; the caller may retry shortly.
        case busy
        /// Attempt superseded, cancelled, or signed out.
        case stale
    }

    public private(set) var report: HelmcodeUsageReport? { didSet { changed() } }
    public private(set) var error: String? { didSet { changed() } }
    public private(set) var connection: HelmcodeConnection { didSet { changed() } }
    public private(set) var isLoading = false { didSet { changed() } }
    public private(set) var isSigningOut = false { didSet { changed() } }

    /// Called after any observable state change.
    public var onChange: (() -> Void)?
    /// Called when a successful quota read ends the current login attempt (the login window can close).
    public var onLoginCompleted: (() -> Void)?

    public static let maxLoginProbes = 20

    private let session: HelmcodeSessionProviding
    private let fetcher: HelmcodeUsageFetching
    private let persistWasConnected: (Bool) -> Void
    private let clock: () -> Date
    private var wasConnected: Bool
    private var generation = 0
    private var slotBusy = false
    private var attemptCounter = 0
    private var loginAttempt: Int?
    private var lastProbeFingerprint: Int?
    private var probeCount = 0

    public init(session: HelmcodeSessionProviding, fetcher: HelmcodeUsageFetching, wasConnected: Bool,
                persistWasConnected: @escaping (Bool) -> Void, clock: @escaping () -> Date = { .now }) {
        self.session = session
        self.fetcher = fetcher
        self.wasConnected = wasConnected
        self.persistWasConnected = persistWasConnected
        self.clock = clock
        self.connection = wasConnected ? .connected : .signedOut
    }

    private func changed() { onChange?() }

    public var hasActiveLoginAttempt: Bool { loginAttempt != nil }

    // MARK: Refresh

    /// Reads the stored cookies and queries the quota endpoint. Returns true when fresh data was stored.
    @discardableResult
    public func refresh() async -> Bool {
        await run(attempt: nil) == .signedIn
    }

    // MARK: Login attempts

    /// Starts a login attempt; returns nil while signing out. Completion signals must quote the returned id.
    public func beginLoginAttempt() -> Int? {
        guard !isSigningOut else { return nil }
        attemptCounter += 1
        loginAttempt = attemptCounter
        lastProbeFingerprint = nil
        probeCount = 0
        error = nil
        return attemptCounter
    }

    public func cancelLoginAttempt() { loginAttempt = nil }

    /// Reacts to a hint that the web login may have produced a session (cookie change, page finished).
    /// Quota is requested only when applicable cookies exist and differ from the last probed set, at most
    /// `maxLoginProbes` times per attempt.
    @discardableResult
    public func completeLogin(attempt: Int) async -> LoginProbeResult {
        guard attempt == loginAttempt, !isSigningOut else { return .stale }
        return await run(attempt: attempt)
    }

    // MARK: Sign out

    public func signOut() async {
        guard !isSigningOut else { return }
        isSigningOut = true
        generation += 1          // invalidates every in-flight refresh/probe
        slotBusy = false
        isLoading = false
        loginAttempt = nil
        report = nil
        error = nil
        connection = .signedOut
        wasConnected = false
        persistWasConnected(false)
        await session.clearSession()
        isSigningOut = false
    }

    // MARK: Core

    private func run(attempt: Int?) async -> LoginProbeResult {
        guard !isSigningOut else { return .stale }
        guard !slotBusy else { return .busy }
        slotBusy = true
        let gen = generation
        isLoading = true
        defer { if gen == generation { slotBusy = false; isLoading = false } }
        if attempt == nil { error = nil }

        let stored = await session.cookies()
        guard gen == generation else { return .stale }
        if let attempt, attempt != loginAttempt { return .stale }

        let cookies = HelmcodeCookieScope.quotaCookies(from: stored, now: clock())
        if attempt != nil {
            guard !cookies.isEmpty, probeCount < Self.maxLoginProbes else { return .notYet }
            let fingerprint = Self.fingerprint(cookies)
            guard fingerprint != lastProbeFingerprint else { return .notYet }
            lastProbeFingerprint = fingerprint
            probeCount += 1
        } else if cookies.isEmpty {
            if wasConnected { markReconnectRequired() } else { connection = .signedOut }
            return .notYet
        }

        do {
            let fresh = try await fetcher.fetchUsage(cookies: cookies, now: clock())
            guard gen == generation else { return .stale }   // signed out meanwhile
            report = fresh
            error = nil
            connection = .connected
            wasConnected = true
            persistWasConnected(true)
            if loginAttempt != nil {
                loginAttempt = nil
                onLoginCompleted?()
            }
            return .signedIn
        } catch {
            guard gen == generation else { return .stale }
            if let failure = error as? HelmcodeError, failure == .sessionExpired || failure == .noSession {
                // Anonymous cookies from merely visiting the login page are not an expired session, and a
                // probe during login must not flip state or show an error.
                if attempt == nil { if wasConnected { markReconnectRequired() } else { connection = .signedOut } }
                return .notYet
            }
            // Transient: keep the last report (it shows its age) and never downgrade reconnectRequired.
            if connection == .signedOut && wasConnected { connection = .connected }
            self.error = error.localizedDescription
            return .notYet
        }
    }

    private func markReconnectRequired() {
        report = nil   // never show stale quota for a dead session
        connection = .reconnectRequired
        error = HelmcodeError.sessionExpired.localizedDescription
    }

    /// In-memory only; never persisted or displayed. Detects "the cookie set changed" without keeping values.
    private static func fingerprint(_ cookies: [HTTPCookie]) -> Int {
        var hasher = Hasher()
        for line in cookies.map({ "\($0.domain)|\($0.path)|\($0.name)|\($0.value)" }).sorted() { hasher.combine(line) }
        return hasher.finalize()
    }
}
