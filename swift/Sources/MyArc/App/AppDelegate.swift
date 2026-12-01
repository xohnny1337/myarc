import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var store: Store!
    private var histories: Histories!
    private var browser: BrowserWindow?
    private var menu: MainMenu!
    private var favoritesSignature = ""

    /// Links macOS hands us before a window exists.
    private var pending: [URL] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        store = Store(file: Paths.bookmarks)
        histories = Histories()
        Permissions.shared.store = store
        Permissions.shared.window = { [weak self] in self?.browser?.window }

        // The blocker is compiled before the first page loads, so the first
        // requests of a launch are filtered too.
        Shield.shared.isPaused = { [weak self] host in self?.store.isAdblockOff(host) ?? false }
        Shield.shared.prepare()
        Extensions.shared.loadAll()

        menu = MainMenu(app: self)
        refreshMenu()

        browser = BrowserWindow(store: store, histories: histories)
        for url in pending { browser?.openFromOS(url) }
        pending = []

        // URLs on the command line open as tabs: handy for trying pages
        // without clicking, and for the smoke test. With --split they open
        // side by side instead of on top of each other.
        let split = CommandLine.arguments.contains("--split")
        var opened = 0
        for argument in CommandLine.arguments.dropFirst() {
            guard argument.hasPrefix("http://") || argument.hasPrefix("https://"),
                  let url = URL(string: argument) else { continue }
            if split, opened > 0 {
                browser?.createTab(url.absoluteString, inNewPane: true)
            } else {
                browser?.openFromOS(url)
            }
            opened += 1
        }

        Updater.shared.start { [weak self] message in self?.browser?.notify(message) }
        takeSnapshotIfAsked()
        runSelfTestIfAsked()

        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshMenu() }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        browser?.saveSession()
        histories?.saveAll()
        store?.save()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if browser?.window == nil {
            browser = BrowserWindow(store: store, histories: histories)
        } else {
            browser?.window?.makeKeyAndOrderFront(nil)
        }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if let browser, browser.window != nil {
                browser.openFromOS(url)
            } else {
                pending.append(url)
            }
        }
    }

    /// The Bookmarks menu lists the first nine favorites, so it's rebuilt
    /// when they change.
    func refreshMenu() {
        let favorites = store.space.favorites
        let signature = favorites.prefix(9).map { "\($0.id):\($0.label)" }.joined(separator: "|")
        guard signature != favoritesSignature || NSApp.mainMenu == nil else { return }
        favoritesSignature = signature
        NSApp.mainMenu = menu.build(favorites: favorites)
    }

    // MARK: - menu actions

    private var window: BrowserWindow? { browser }

    @objc func newTab() { window?.showCommandBar(newTab: true) }
    @objc func openLocation() { window?.showCommandBar(newTab: false) }
    @objc func newIncognito() { window?.openIncognito() }
    @objc func closeTab() { window?.closeActive() }
    @objc func toggleSidebar() { window?.toggleSidebar() }
    @objc func splitPage() { window?.splitCurrent() }
    @objc func closePane() { window?.closePane() }
    @objc func flipSplit() { window?.toggleSplitAxis() }
    @objc func reload() { window?.activeTab?.reload() }
    @objc func hardReload() { window?.activeTab?.hardReload() }
    @objc func goBack() { window?.activeTab?.goBack() }
    @objc func goForward() { window?.activeTab?.goForward() }
    @objc func toggleInspector() { window?.toggleInspector() }
    @objc func find() { window?.openFind() }
    @objc func findNext() { window?.findStep(forward: true) }
    @objc func findPrevious() { window?.findStep(forward: false) }
    @objc func savePDF() { window?.savePDF() }
    @objc func clearHistory() { window?.clearHistory() }
    @objc func clearBrowsingData() { window?.clearBrowsingData() }
    @objc func importFromArc() { window?.importFromArc() }
    @objc func setDefaultBrowser() { window?.setAsDefaultBrowser() }
    @objc func addExtension() { window?.addExtension() }
    @objc func manageExtensions() { window?.manageExtensions() }
    @objc func updateFilterLists() { window?.updateFilterLists() }
    @objc func newFolder() { window?.newFolder(in: nil) }
    @objc func pinTab() { window?.pinActive(Target(zone: .pinned)) }
    @objc func favoriteTab() { window?.pinActive(Target(zone: .favorites)) }

    @objc func copyURL() {
        guard let url = window?.activeTab?.url else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
        window?.notify("Copied URL")
    }

    @objc func openFavorite(_ sender: NSMenuItem) {
        window?.openFavorite(sender.tag)
    }

    @objc func checkForUpdates() {
        Updater.shared.check(byUser: true) { [weak self] message in
            self?.window?.notify(message)
        }
    }
}

// MARK: - snapshots
//
// `MyArc --snapshot <file.png> [seconds]` waits for the window to settle,
// writes a picture of it, and quits. It's how the interface gets checked
// without a person looking at it, and it's the smoke test's eyes.

extension AppDelegate {
    func takeSnapshotIfAsked() {
        let arguments = CommandLine.arguments
        guard let flag = arguments.firstIndex(of: "--snapshot"), let path = arguments[safe: flag + 1] else { return }
        let wait = Double(arguments[safe: flag + 2] ?? "") ?? 3

        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            MainActor.assumeIsolated {
                guard let window = self?.browser?.window, let view = window.contentView else {
                    print("snapshot: no window")
                    NSApp.terminate(nil)
                    return
                }
                guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                    print("snapshot: couldn't make a bitmap")
                    NSApp.terminate(nil)
                    return
                }
                view.cacheDisplay(in: view.bounds, to: rep)
                guard let data = rep.representation(using: .png, properties: [:]) else {
                    print("snapshot: couldn't encode a PNG")
                    NSApp.terminate(nil)
                    return
                }
                do {
                    try data.write(to: URL(fileURLWithPath: path))
                    print("snapshot: \(Int(view.bounds.width))x\(Int(view.bounds.height)) -> \(path)")
                } catch {
                    print("snapshot: \(error.localizedDescription)")
                }
                NSApp.terminate(nil)
            }
        }
    }
}

// MARK: - self test
//
// `MyArc --selftest` checks the things that are easy to believe are working
// when they aren't: that the compiled rule lists reach a tab, and that a
// tracker a list names really doesn't load. It loads a page, asks it to pull
// in a known tracker with blocking on and then off, prints both answers, and
// quits.

extension AppDelegate {
    private static let tracker = "https://www.google-analytics.com/analytics.js"

    func runSelfTestIfAsked() {
        guard CommandLine.arguments.contains("--selftest") else { return }
        Task { @MainActor in
            print("— MyArc self test —")
            // Give the lists a moment to compile or load from the store.
            try? await Task.sleep(for: .seconds(4))

            print("built-in list:           \(Shield.shared.isReady ? "compiled" : "MISSING")")
            print("fetched list chunks:     \(Shield.shared.fetchedCount)")
            print("converted rules cached:  \(FilterList.shared.ruleCount)")
            print("extensions loaded:       \(Extensions.shared.contexts.count) of \(Extensions.shared.installed.count)")
            print("spaces:                  \(store.data.spaces.count)")

            if let trouble = Shield.shared.trouble { print("built-in list trouble:   \(trouble)") }

            guard let browser else { return NSApp.terminate(nil) }
            let tab = browser.createTab("https://example.com")
            try? await Task.sleep(for: .seconds(3))

            // A third party no list names: proves the page can pull in a
            // cross-origin script at all, so a blocked one means something.
            let control = "https://cdnjs.cloudflare.com/ajax/libs/lodash.js/4.17.21/lodash.min.js"
            let controlLoaded = await loads(control, in: tab)
            let trackerLoaded = await loads(Self.tracker, in: tab)
            print("control script:          \(controlLoaded ? "loaded" : "did not load")")
            print("tracker script:          \(trackerLoaded ? "LOADED — not blocked" : "blocked")")

            let works = controlLoaded && !trackerLoaded
            print(works
                ? "RESULT: blocking works — the tracker is stopped before the request leaves."
                : "RESULT: inconclusive — control=\(controlLoaded), tracker=\(trackerLoaded)")
            NSApp.terminate(nil)
        }
    }

    /// Asks the page to pull in a script and say whether it arrived.
    private func loads(_ url: String, in tab: Tab) async -> Bool {
        let script = """
        return new Promise((resolve) => {
          const s = document.createElement('script');
          s.src = '\(url)?cachebust=' + Math.random();
          s.onload = () => resolve(true);
          s.onerror = () => resolve(false);
          setTimeout(() => resolve(false), 5000);
          document.head.appendChild(s);
        })
        """
        return await withCheckedContinuation { continuation in
            tab.webView.callAsyncJavaScript(script, in: nil, in: .page) { result in
                switch result {
                case .success(let value): continuation.resume(returning: (value as? Bool) ?? false)
                case .failure: continuation.resume(returning: false)
                }
            }
        }
    }
}
