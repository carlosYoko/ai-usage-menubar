import AppKit
import WebKit
import UsageCore

/// Owns the Helmcode login window (a WKWebView on the default website data store) and the cookie access and
/// cleanup around it. The user signs in themselves; nothing is typed, stored or logged by the app.
///
/// Only `https://cloud.helmcode.com` may be the top-level page (see `HelmcodeLoginPolicy`); other origins are
/// refused with a visible message. Cookie observation and navigation hints only matter while a login attempt
/// is active, and are torn down on completion, window close and sign-out.
@MainActor
final class HelmcodeWebSession: NSObject, HelmcodeSessionProviding, WKNavigationDelegate, WKUIDelegate,
                                NSWindowDelegate, WKHTTPCookieStoreObserver {
    /// A hint that the current attempt may have produced a session (debounced; the quota call is the real proof).
    var onLoginSignal: ((Int) -> Void)?
    /// The user closed the login window before sign-in completed.
    var onLoginWindowClosed: (() -> Void)?

    private let dataStore = WKWebsiteDataStore.default()
    private var attempt: Int?
    private var signalTask: Task<Void, Never>?
    private var popups: [(webView: WKWebView, window: NSWindow)] = []

    private let originLabel = NSTextField(labelWithString: "")
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private let defaultHint = "Enter your email and request the sign-in link. Open the email, copy the link address, then choose "
        + "“Paste sign-in link”. Only cloud.helmcode.com can be shown in this window."

    private lazy var webView: WKWebView = makeWebView(configuration: {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        return configuration
    }())

    private lazy var window: NSWindow = {
        originLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        originLabel.lineBreakMode = .byTruncatingMiddle
        messageLabel.font = .systemFont(ofSize: 11)
        messageLabel.textColor = .secondaryLabelColor
        messageLabel.stringValue = defaultHint
        let paste = NSButton(title: "Paste sign-in link", target: self, action: #selector(pasteSignInLink))
        let bar = NSStackView(views: [paste, NSView()])
        let stack = NSStackView(views: [originLabel, webView, bar, messageLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.setContentHuggingPriority(.defaultLow, for: .vertical)
        webView.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16).isActive = true
        webView.heightAnchor.constraint(greaterThanOrEqualToConstant: 440).isActive = true
        messageLabel.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16).isActive = true

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 760),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Sign in to Helmcode"
        window.isReleasedWhenClosed = false   // retained for the app's lifetime and reused
        window.contentView = stack
        window.delegate = self
        window.center()
        return window
    }()

    private func makeWebView(configuration: WKWebViewConfiguration) -> WKWebView {
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 520, height: 600), configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        return view
    }

    // MARK: HelmcodeSessionProviding

    /// Cookies currently stored for Helmcode (filtering for the quota endpoint happens in UsageCore).
    func cookies() async -> [HTTPCookie] {
        await dataStore.httpCookieStore.allCookies().filter(HelmcodeCookieScope.isHelmcodeCookie)
    }

    /// Stops the page first so nothing can re-create cookies, then deletes only helmcode.com cookies and site
    /// data; other websites and apps are untouched.
    func clearSession() async {
        endLogin()                      // observer removed, popups closed, window hidden
        webView.stopLoading()
        webView.load(URLRequest(url: URL(string: "about:blank")!))
        let store = dataStore.httpCookieStore
        for cookie in await store.allCookies() where HelmcodeCookieScope.isHelmcodeCookie(cookie) {
            await store.deleteCookie(cookie)
        }
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await dataStore.dataRecords(ofTypes: types).filter {
            $0.displayName == "helmcode.com" || $0.displayName.hasSuffix(".helmcode.com")
        }
        await dataStore.removeData(ofTypes: types, for: records)
        for cookie in await store.allCookies() where HelmcodeCookieScope.isHelmcodeCookie(cookie) {
            await store.deleteCookie(cookie)   // anything a late response slipped in
        }
    }

    // MARK: Login attempt

    var isLoginWindowVisible: Bool { window.isVisible }

    func presentLogin(attempt: Int) {
        self.attempt = attempt
        installEditMenuIfNeeded()
        dataStore.httpCookieStore.add(self)
        showMessage(defaultHint)
        webView.load(URLRequest(url: HelmcodeCookieScope.loginURL))
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        scheduleSignal()   // an already-signed-in web view yields a session without any further cookie change
    }

    func focusLogin() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// Ends observation and hides the window. Safe to call repeatedly.
    func endLogin() {
        attempt = nil
        signalTask?.cancel()
        signalTask = nil
        dataStore.httpCookieStore.remove(self)
        for popup in popups { popup.webView.stopLoading(); popup.window.orderOut(nil) }
        popups.removeAll()
        window.orderOut(nil)
    }

    /// Debounced and cheap: the real work (quota call) is gated and capped by the coordinator.
    private func scheduleSignal() {
        guard let current = attempt else { return }
        signalTask?.cancel()
        signalTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self, self.attempt == current else { return }
            self.onLoginSignal?(current)
        }
    }

    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { @MainActor [weak self] in self?.scheduleSignal() }
    }

    @objc private func pasteSignInLink() {
        guard attempt != nil else { return }
        let text = NSPasteboard.general.string(forType: .string) ?? ""
        guard let url = HelmcodeLoginPolicy.signInLink(from: text) else {
            showMessage("The clipboard does not contain a Helmcode sign-in link (expected "
                + "https://cloud.helmcode.com/verify?token=…). Nothing was opened.")
            return
        }
        showMessage("Opening the sign-in link on cloud.helmcode.com…")
        webView.load(URLRequest(url: url))
    }

    private func showMessage(_ text: String) { messageLabel.stringValue = text }

    private func installEditMenuIfNeeded() {
        guard NSApp.mainMenu == nil else { return }   // accessory apps have none; text fields need Edit for ⌘V
        let main = NSMenu()
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(NSMenuItem())   // placeholder application menu slot
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    private func updateChrome(for view: WKWebView) {
        let label = HelmcodeLoginPolicy.originLabel(for: view.url)   // origin only: the URL may carry a token
        if view === webView { originLabel.stringValue = label }
        view.window?.title = "Helmcode — \(label)"
    }

    // MARK: NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window else { return }
        let hadAttempt = attempt != nil
        endLogin()
        if hadAttempt { onLoginWindowClosed?() }
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        let url = navigationAction.request.url
        let isBlank = url?.absoluteString == "about:blank"
        guard attempt != nil || isBlank else { return .cancel }   // nothing loads outside a login attempt
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        switch isMainFrame ? HelmcodeLoginPolicy.decideTopLevel(url) : HelmcodeLoginPolicy.decideSubframe(url) {
        case .allow: return .allow
        case .deny(let message):
            showMessage(message)
            return .cancel
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { updateChrome(for: webView) }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        updateChrome(for: webView)
        if attempt != nil, HelmcodeLoginPolicy.isCompletionHint(webView.url) { scheduleSignal() }
    }

    // MARK: WKUIDelegate

    /// A pop-up gets its own child window and web view (the opener is never replaced). Its navigations go
    /// through the same policy; nothing is created outside a login attempt or for a disallowed origin.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard attempt != nil else { return nil }
        if let url = navigationAction.request.url, url.absoluteString != "about:blank",
           case .deny(let message) = HelmcodeLoginPolicy.decideTopLevel(url) {
            showMessage(message)
            return nil
        }
        let child = makeWebView(configuration: configuration)
        let childWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 640),
                                   styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        childWindow.title = "Helmcode — \(HelmcodeLoginPolicy.originLabel(for: navigationAction.request.url))"
        childWindow.isReleasedWhenClosed = false
        childWindow.contentView = child
        childWindow.center()
        childWindow.makeKeyAndOrderFront(nil)
        popups.append((child, childWindow))
        return child
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard let index = popups.firstIndex(where: { $0.webView === webView }) else { return }
        popups[index].window.orderOut(nil)
        popups.remove(at: index)
    }
}
