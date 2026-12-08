import WebKit

// One tab: a WKWebView and what the sidebar needs to draw it.
//
// Each tab has its own user content controller, which is how the ad blocker
// is switched on and off per site. The website data store comes from the
// space, which is what keeps profiles apart.
//
// The web view is the expensive part — a WebContent process of its own,
// tens to hundreds of megabytes once there is a real page in it — so a tab
// only has one while it is being looked at. A tab that has never been
// opened has never built one; a tab left alone long enough has had its
// taken away again. Either way the sidebar still has the title, the icon
// and the URL, because those live here and not in WebKit.

@MainActor
final class Tab: NSObject, Identifiable {
    let id = UUID()
    let spaceID: String
    var bookmarkID: String?
    /// The window showing this tab. Extensions ask for it by name.
    weak var owner: BrowserWindow?

    /// The space's profile, kept so a discarded tab can build its web view
    /// again on the same data store.
    private let space: Space

    /// Nil whenever the tab has no page: never opened, or discarded.
    private var live: WKWebView?
    let controller = WKUserContentController()

    var url: String
    var title: String = ""
    var favicon: String?
    var loading = false
    /// Set while the tab has no page: what it will load when opened.
    var pendingURL: String?
    var isAsleep: Bool { live == nil }
    var isLive: Bool { live != nil }

    /// When the tab was last in front. The reaper sorts by this.
    private(set) var lastUsed = Date()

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
    /// Takes the page's reports of what is under the pointer, for the
    /// right-click menu.
    private let hitRelay = PageHitRelay()

    init(url: String, space: Space, bookmarkID: String? = nil, restore: SavedTab? = nil) {
        self.spaceID = space.id
        self.space = space
        self.bookmarkID = bookmarkID
        self.url = url
        super.init()

        if let restore {
            title = restore.title ?? ""
            favicon = restore.favicon
            pendingURL = url
        }
    }

    // MARK: - the web view

    /// The page. Asking for it builds one if the tab hasn't got one, so
    /// anything that only wants to know *whether* there is a page should
    /// read `isLive` or reach for `loaded` instead.
    var webView: WKWebView { live ?? build() }

    /// The page if there is one, and nil rather than a new one if not.
    var loaded: WKWebView? { live }

    @discardableResult
    private func build() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = Profiles.store(for: space)
        configuration.userContentController = controller
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.preferences.isElementFullscreenEnabled = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true

        // `isInspectable` alone only opens the door to a remote inspector —
        // Safari's Develop menu. The inspector this app opens itself is the
        // local one, and WebKit gates that on a preference it exposes to
        // Objective-C but not to Swift, so it is set by name. Without it
        // `_WKInspector.show()` returns without complaint and nothing
        // appears, which is what the Developer Mode bug button used to do.
        configuration.preferences.setValue(true, forKey: "developerExtrasEnabled")
        // Present as Safari. WebKit *is* Safari's engine, so unlike the
        // Electron build there is nothing to spoof: sites that refused
        // Chromium-that-isn't-Chrome (Google sign-in) just work.
        configuration.applicationNameForUserAgent = "Version/26.0 Safari/605.1.15"
        Extensions.shared.attach(to: configuration)

        // Keeps the right-click menu told about what is under the pointer.
        controller.removeScriptMessageHandler(forName: PageMenu.handlerName)
        controller.add(hitRelay, name: PageMenu.handlerName)
        controller.addUserScript(WKUserScript(
            source: PageMenu.script,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))

        let view = PageWebView(frame: .zero, configuration: configuration)
        hitRelay.view = view
        view.onOpenTab = { [weak self] url, activate in self?.onNewTab?(url, activate) }
        view.onSavePDF = { [weak self] in self?.owner?.savePDF() }
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true // two-finger swipe, free
        view.allowsMagnification = true
        view.isInspectable = true // Web Inspector, when Developer Mode is on
        // What shows past the end of a short page, and behind one that hasn't
        // painted yet: white, so a load doesn't flash black.
        view.underPageBackgroundColor = .white
        view.wantsLayer = true
        view.layer?.cornerRadius = Theme.radius
        view.layer?.cornerCurve = .continuous
        view.layer?.masksToBounds = true

        live = view
        Shield.shared.tune(controller, host: Address.host(of: url))
        watch()
        return view
    }

    /// Loads the page. A tab with no page builds one here.
    func wake() {
        lastUsed = Date()
        guard let pending = pendingURL else { return }
        pendingURL = nil
        loading = true
        let view = webView
        // Where the page was when it was taken away: scroll position, form
        // contents and the whole back/forward list. Setting it starts the
        // load, so there is nothing else to ask for.
        if let state = TabState.read(id) {
            view.interactionState = state
            TabState.forget(id)
            url = view.url?.absoluteString ?? pending
            return
        }
        guard let target = URL(string: pending) else { return }
        load(target)
    }

    /// Takes the page away and keeps the tab. The reaper calls this; so does
    /// the memory-pressure source. A tab that is on screen is never given to
    /// either, so this does not check for that.
    func unload() {
        guard let view = live else { return }
        if let state = view.interactionState as? Data {
            TabState.write(state, for: id)
        }
        pendingURL = view.url?.absoluteString ?? url
        observers.forEach { $0.invalidate() }
        observers = []
        view.stopLoading()
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.removeFromSuperview()
        live = nil
        loading = false
        onChange?(self)
    }

    /// Whether this tab is a candidate for the reaper: it has a page, it has
    /// been left alone, and nothing is coming out of it.
    func isIdle(for interval: TimeInterval) -> Bool {
        isLive && Date().timeIntervalSince(lastUsed) >= interval
    }

    /// Audio, video, the camera or the microphone. Taking the page away from
    /// a tab doing any of those would be noticed.
    func isBusy() async -> Bool {
        guard let view = live else { return false }
        if view.cameraCaptureState != .none || view.microphoneCaptureState != .none { return true }
        return await view.requestMediaPlaybackState() == .playing
    }

    func load(_ target: URL) {
        lastUsed = Date()
        url = target.absoluteString
        pendingURL = nil
        let view = webView
        Shield.shared.tune(controller, host: Address.host(of: target))
        Shield.shared.whenReady { [weak self] in
            guard self != nil else { return }
            view.load(URLRequest(url: target))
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

    var canGoBack: Bool { live?.canGoBack ?? false }
    var canGoForward: Bool { live?.canGoForward ?? false }

    func goBack() { live?.goBack() }
    func goForward() { live?.goForward() }
    /// Reloading a tab that has no page is the same as opening it.
    func reload() { if isAsleep { wake() } else { live?.reload() } }
    func hardReload() { if isAsleep { wake() } else { live?.reloadFromOrigin() } }
    func stop() { live?.stopLoading() }

    func close() {
        observers.forEach { $0.invalidate() }
        observers = []
        TabState.forget(id)
        guard let view = live else { return }
        view.stopLoading()
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.removeFromSuperview()
        live = nil
    }

    // MARK: - keeping the sidebar in step

    private func watch() {
        guard let view = live else { return }
        observers = [
            view.observe(\.title, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated {
                    guard let self, let title = view.title, title != self.title else { return }
                    self.title = title
                    self.onChange?(self)
                }
            },
            view.observe(\.url, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated {
                    guard let self, let next = view.url?.absoluteString, next != self.url else { return }
                    self.url = next
                    Shield.shared.tune(self.controller, host: Address.host(of: view.url))
                    self.onNavigate?(self)
                    self.onChange?(self)
                }
            },
            view.observe(\.isLoading, options: [.new]) { [weak self] view, _ in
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
        live?.evaluateJavaScript(script) { [weak self] value, _ in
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
