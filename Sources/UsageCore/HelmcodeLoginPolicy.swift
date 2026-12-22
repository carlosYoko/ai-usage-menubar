import Foundation

/// What the embedded login window may navigate to. Pure URL logic so it can be checked without WebKit.
///
/// Evidence (Helmcode dashboard bundle, public static JS; manual login still unverified): sign-in is an email
/// magic link. The login page POSTs `/api/auth/magic-link`; the emailed link opens `/verify?token=…` on the
/// dashboard origin, which POSTs `/api/auth/verify` and then redirects to `/dashboard` (or `/mfa`). SSO sign-in
/// would send the top-level frame to an identity provider chosen by the customer's configuration; its origin is
/// unknown to this app, so it is denied rather than guessed.
public enum HelmcodeLoginPolicy {
    public static let allowedHost = "cloud.helmcode.com"
    public static let allowedOrigin = "https://cloud.helmcode.com"
    public static let signInLinkPath = "/verify"

    public enum Decision: Equatable, Sendable {
        case allow
        case deny(message: String)
    }

    private static func isAllowedOrigin(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https"
            && url.host?.lowercased() == allowedHost
            && (url.port == nil || url.port == 443)
            && url.user == nil && url.password == nil
    }

    /// Origin only (`scheme://host[:port]`), never path/query, so it is safe to show next to a sign-in token.
    public static func originLabel(for url: URL?) -> String {
        guard let url, let scheme = url.scheme?.lowercased() else { return "—" }
        if scheme == "about" { return "about:blank" }
        guard let host = url.host?.lowercased() else { return scheme + ":" }
        return "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")
    }

    /// Decision for a top-level (main frame) navigation, including redirects.
    public static func decideTopLevel(_ url: URL?) -> Decision {
        guard let url else { return .deny(message: "Blocked a navigation without an address.") }
        if url.absoluteString == "about:blank" { return .allow }
        if isAllowedOrigin(url) { return .allow }
        return .deny(message: "Blocked navigation to \(originLabel(for: url)). Only \(allowedHost) is allowed in this window; "
            + "single sign-on through other providers is not supported here. Use the email sign-in link instead.")
    }

    /// Sub-frames (e.g. an embedded challenge widget) may load over HTTPS but can never become the top-level page.
    public static func decideSubframe(_ url: URL?) -> Decision {
        guard let url, url.scheme?.lowercased() == "https" || url.absoluteString == "about:blank" else {
            return .deny(message: "Blocked a non-HTTPS frame.")
        }
        return .allow
    }

    /// True when a finished load of `url` may be treated as a hint that sign-in completed. The quota request is
    /// still the only proof, so this only gates *when* we look; it never marks the user as signed in.
    public static func isCompletionHint(_ url: URL?) -> Bool {
        guard let url, isAllowedOrigin(url) else { return false }
        let path = url.path.lowercased()
        return !(path == "/login" || path.hasPrefix("/login/") || path == signInLinkPath || path == "/signup" || path.hasPrefix("/signup/"))
    }

    /// Validates text pasted by the user as the emailed Helmcode sign-in link:
    /// `https://cloud.helmcode.com/verify?token=<token>` — nothing else (no extra params, fragment, credentials, port).
    /// Returns the URL to load, or nil. The token is never logged or retained by this function.
    public static func signInLink(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 4096,
              !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }),
              let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == allowedHost,
              components.port == nil,
              components.user == nil, components.password == nil,
              components.fragment == nil,
              components.path == signInLinkPath,
              let items = components.queryItems, items.count == 1,
              items[0].name == "token", let token = items[0].value, !token.isEmpty,
              let url = components.url, isAllowedOrigin(url) else { return nil }
        return url
    }
}
