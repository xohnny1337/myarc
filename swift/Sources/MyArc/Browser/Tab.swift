import WebKit

// One tab: a WKWebView and what the sidebar needs to draw it.
//
// Each tab has its own user content controller, which is how the ad blocker
// is switched on and off per site. The website data store comes from the
// space, which is what keeps profiles apart.
//
// A restored tab is asleep: it is listed, with its saved title and icon, and
// loads nothing until it's opened.

@MainActor
final class Tab: NSObject, Identifiable {
    let id = UUID()
    let spaceID: String
    var bookmarkID: String?
    /// The window showing this tab. Extensions ask for it by name.
    weak var owner: BrowserWindow?

    private(set) var webView: WKWebView!
    let controller = WKUserContentController()

    var url: String
    var title: String = ""
    var favicon: String?
    var loading = false
    /// Set while the tab is asleep: the page it will load when opened.
    var pendingURL: String?
    var isAsleep: Bool { pendingURL != nil }

    /// Fires whenever anything the sidebar shows has changed.
    var onChange: ((Tab) -> Void)?
    /// A link that wants a tab of its own (target=_blank, ⌘-click).
    var onNewTab: ((URL, Bool) -> Void)?
    /// window.close() on a page we opened.
    var onClose: ((Tab) -> Void)?
    /// The page navigated: the host may have changed, so the blocker and the
    /// developer bar need to know.
    var onNavigate: ((Tab) -> Void)?

    private var observers: [NSKeyValueObservation] = []

    init(url: String, space: Space, bookmarkID: String? = nil, restore: SavedTab? = nil) {
        self.spaceID = space.id
        self.bookmarkID = bookmarkID
        self.url = url
        super.init()

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = Profiles.store(for: space)
        configuration.userContentController = controller
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.preferences.isElementFullscreenEnabled = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        // Present as Safari. WebKit *is* Safari's engine, so unlike the
        // Electron build there is nothing to spoof: sites that refused
        // Chromium-that-isn't-Chrome (Google sign-in) just work.
        configuration.applicationNameForUserAgent = "Version/26.0 Safari/605.1.15"
        Extensions.shared.attach(to: configuration)

        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true // two-finger swipe, free
        webView.allowsMagnification = true
        webView.isInspectable = true // Web Inspector, when Developer Mode is on
        // What shows past the end of a short page, and behind one that hasn't
        // painted yet: white, so a load doesn't flash black.
        webView.underPageBackgroundColor = .white
        webView.wantsLayer = true
        webView.layer?.cornerRadius = Theme.radius
        webView.layer?.cornerCurve = .continuous
        webView.layer?.masksToBounds = true

        Shield.shared.tune(controller, host: Address.host(of: url))
        watch()

        if let restore {
            title = restore.title ?? ""
            favicon = restore.favicon
            pendingURL = url
        }
    }

    /// Loads the page. A sleeping tab wakes here.
    func wake() {
        guard let pending = pendingURL, let target = URL(string: pending) else { return }
        pendingURL = nil
        loading = true
        load(target)
    }

    func load(_ target: URL) {
        url = target.absoluteString
        Shield.shared.tune(controller, host: Address.host(of: target))
        Shield.shared.whenReady { [weak self] in
            guard let self else { return }
            self.webView.load(URLRequest(url: target))
        }
    }

    func open(_ input: String) {
        guard let target = Address.url(from: input) else { return }
        load(target)
    }

    var displayTitle: String {
        if !title.isEmpty { return title }
        let pretty = Address.pretty(url)
        return pretty.isEmpty ? url : pretty
    }

    var canGoBack: Bool { webView.canGoBack }
    var canGoForward: Bool { webView.canGoForward }

    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func reload() { webView.reload() }
    func hardReload() { webView.reloadFromOrigin() }
    func stop() { webView.stopLoading() }

    func close() {
        observers.forEach { $0.invalidate() }
        observers = []
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
    }

    // MARK: - keeping the sidebar in step

    private func watch() {
        observers = [
            webView.observe(\.title, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated {
                    guard let self, let title = view.title, title != self.title else { return }
                    self.title = title
                    self.onChange?(self)
                }
            },
            webView.observe(\.url, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated {
                    guard let self, let next = view.url?.absoluteString, next != self.url else { return }
                    self.url = next
                    Shield.shared.tune(self.controller, host: Address.host(of: view.url))
                    self.onNavigate?(self)
                    self.onChange?(self)
                }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.loading = view.isLoading
                    self.onChange?(self)
                }
            },
        ]
    }

    /// Reads the page's own icon link, falling back to /favicon.ico.
    private func findFavicon() {
        let script = """
        (() => {
          const links = [...document.querySelectorAll('link[rel~="icon" i]')];
          const best = links.map(l => ({ href: l.href, size: parseInt((l.getAttribute('sizes')||'0').split('x')[0]) || 0 }))
            .sort((a, b) => b.size - a.size)[0];
          return best ? best.href : null;
        })()
        """
        webView.evaluateJavaScript(script) { [weak self] value, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let found = value as? String
                let fallback = URL(string: self.url).flatMap { base -> String? in
                    guard let host = base.host(), let scheme = base.scheme else { return nil }
                    return "\(scheme)://\(host)/favicon.ico"
                }
                let icon = found ?? fallback
                guard let icon, icon != self.favicon else { return }
                self.favicon = icon
                self.onChange?(self)
            }
        }
    }
}

// MARK: - navigation

extension Tab: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading = false
        findFavicon()
        onChange?(self)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loading = false
        onChange?(self)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loading = false
        onChange?(self)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor action: WKNavigationAction,
        preferences: WKWebpagePreferences
    ) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        guard let target = action.request.url else { return (.allow, preferences) }

        // Hand a scheme we don't speak (mailto:, zoommtg:, …) to the system.
        if let scheme = target.scheme?.lowercased(),
           !["http", "https", "file", "about", "data", "blob"].contains(scheme) {
            NSWorkspace.shared.open(target)
            return (.cancel, preferences)
        }
        // ⌘-click, middle-click, or a link asking for a new window.
        if action.navigationType == .linkActivated {
            let flags = action.modifierFlags
            if flags.contains(.command) || action.buttonNumber == 2 {
                onNewTab?(target, !flags.contains(.shift))
                return (.cancel, preferences)
            }
        }
        if action.targetFrame == nil {
            onNewTab?(target, true)
            return (.cancel, preferences)
        }
        return (.allow, preferences)
    }
}

// MARK: - the page asking for things

extension Tab: WKUIDelegate {
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for action: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let target = action.request.url { onNewTab?(target, true) }
        return nil
    }

    func webViewDidClose(_ webView: WKWebView) {
        onClose?(self)
    }

    // Sites have to ask before using the camera, microphone or location, and
    // the answer can be remembered per site, per space.
    func webView(
        _ webView: WKWebView,
        decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
        initiatedBy frame: WKFrameInfo,
        type: WKMediaCaptureType
    ) async -> WKPermissionDecision {
        await Permissions.shared.decide(
            kind: type == .camera ? .camera : (type == .microphone ? .microphone : .cameraAndMicrophone),
            origin: origin,
            spaceID: spaceID
        )
    }

    func webView(
        _ webView: WKWebView,
        requestGeolocationPermissionFor origin: WKSecurityOrigin,
        initiatedBy frame: WKFrameInfo
    ) async -> WKPermissionDecision {
        await Permissions.shared.decide(kind: .location, origin: origin, spaceID: spaceID)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo
    ) async {
        await Dialogs.alert(message, host: frame.securityOrigin.host, window: webView.window)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo
    ) async -> Bool {
        await Dialogs.confirm(message, host: frame.securityOrigin.host, window: webView.window)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo
    ) async -> String? {
        await Dialogs.prompt(prompt, defaultText: defaultText, host: frame.securityOrigin.host, window: webView.window)
    }

    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo
    ) async -> [URL]? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        guard panel.runModal() == .OK else { return nil }
        return panel.urls
    }
}
