import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var store: Store!
    private var histories: Histories!
    private var windows: [BrowserWindow] = []
    private var menu: MainMenu!
    private var favoritesSignature = ""

    /// Links macOS hands us before a window exists.
    private var pending: [URL] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        store = Store(file: Paths.bookmarks)
        histories = Histories()
        Permissions.shared.store = store
        Permissions.shared.window = { [weak self] in self?.front?.window }

        // The blocker is compiled before the first page loads, so the first
        // requests of a launch are filtered too.
        Shield.shared.isPaused = { [weak self] host in self?.store.isAdblockOff(host) ?? false }
        Shield.shared.prepare()
        Extensions.shared.loadAll()

        menu = MainMenu(app: self)
        refreshMenu()

        // Every window the last quit left open comes back.
        let saved = SessionFile.read()?.windows ?? []
        for entry in saved { open(restoring: entry) }
        if windows.isEmpty { open() }

        for url in pending { front?.openFromOS(url) }
        pending = []

        startReaper()

        // URLs on the command line open as tabs: handy for trying pages
        // without clicking, and for the smoke test. With --split they open
        // side by side instead of on top of each other.
        let split = CommandLine.arguments.contains("--split")
        var opened = 0
        for argument in CommandLine.arguments.dropFirst() {
            guard argument.hasPrefix("http://") || argument.hasPrefix("https://"),
                  let url = URL(string: argument) else { continue }
            if split, opened > 0 {
                front?.createTab(url.absoluteString, inNewPane: true)
            } else {
                front?.openFromOS(url)
            }
            opened += 1
        }

        Updater.shared.start { [weak self] message in self?.front?.notify(message) }
        if CommandLine.arguments.contains("--newwindow") {
            open().window?.makeKeyAndOrderFront(nil)
        }
        takeSnapshotIfAsked()
        runSelfTestIfAsked()
        offerArcImportOnFirstRun()
        watchForArrowNavigation()

        // The menus follow whichever window is in front, and so do
        // extensions asking which window is current.
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshMenu()
                Extensions.shared.focused(window: self.front)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        saveSession()
        histories?.saveAll()
        store?.save()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if windows.isEmpty { open() } else { front?.window?.makeKeyAndOrderFront(nil) }
        return true
    }

    // MARK: - memory

    /// Tab ids don't survive a quit, so last run's page state is of no
    /// use to anyone; then the reaper takes over for this run.
    private func startReaper() {
        TabState.clear()
        let reaper = Reaper.shared
        reaper.idleMinutes = store.data.tabUnloadMinutes ?? Reaper.defaultIdleMinutes
        reaper.allTabs = { [weak self] in self?.windows.flatMap(\.all) ?? [] }
        reaper.onScreen = { [weak self] in
            guard let self else { return [] }
            return self.windows.reduce(into: Set<UUID>()) { $0.formUnion($1.showing) }
        }
        reaper.onSwept = { [weak self] in self?.windows.forEach { $0.refresh() } }
        reaper.start()
    }

    // MARK: - windows

    /// The window the menus act on: the one in front, else the last used.
    private var front: BrowserWindow? {
        windows.first { $0.window?.isKeyWindow == true } ?? windows.last
    }

    @discardableResult
    func open(restoring: SavedWindow? = nil, spaceID: String? = nil) -> BrowserWindow {
        let made = BrowserWindow(
            store: store, histories: histories, spaceID: spaceID, restoring: restoring
        )
        made.onClosed = { [weak self] closed in
            self?.windows.removeAll { $0 === closed }
            self?.saveSession()
        }
        made.onSaveSession = { [weak self] in self?.saveSession() }
        windows.append(made)
        // A second window shouldn't land exactly on the first.
        if restoring == nil, windows.count > 1, let box = made.window {
            box.setFrameOrigin(box.frame.origin.applying(
                CGAffineTransform(translationX: 28 * CGFloat(windows.count - 1), y: -28 * CGFloat(windows.count - 1))
            ))
        }
        return made
    }

    /// One file for every window, written whenever any of them changes.
    func saveSession() {
        let open = windows.compactMap { $0.sessionSnapshot() }
        guard !open.isEmpty || !windows.isEmpty else { return }
        SessionFile.write(SavedSession(windows: open))
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if let front, front.window != nil {
                front.openFromOS(url)
            } else {
                pending.append(url)
            }
        }
    }

    /// The Bookmarks menu lists the first nine favorites and the Spaces
    /// menu the first nine spaces, so it's rebuilt when either changes.
    func refreshMenu() {
        let favorites = (front?.space ?? store.space).favorites
        let spaces = store.allSpaces.prefix(9).map(\.name)
        let signature = (favorites.prefix(9).map { "\($0.id):\($0.label)" } + spaces)
            .joined(separator: "|")
        guard signature != favoritesSignature || NSApp.mainMenu == nil else { return }
        favoritesSignature = signature
        NSApp.mainMenu = menu.build(favorites: favorites, spaces: Array(spaces))
    }

    // MARK: - menu actions

    private var window: BrowserWindow? { front }

    @objc func newWindow() { open().window?.makeKeyAndOrderFront(nil) }
    @objc func newTab() { window?.showCommandBar(newTab: true) }
    @objc func openLocation() { window?.showCommandBar(newTab: false) }
    @objc func newIncognito() { window?.openIncognito() }
    @objc func closeTab() { window?.closeActive() }
    @objc func reopenClosedTab() { window?.reopenClosed() }
    @objc func clearTabs() { window?.clearTabs() }
    @objc func toggleRecentTab() { window?.toggleRecentTab() }
    @objc func previousTab() { window?.stepTab(by: -1) }
    @objc func nextTab() { window?.stepTab(by: 1) }
    @objc func previousSpace() { window?.stepSpace(by: -1) }
    @objc func nextSpace() { window?.stepSpace(by: 1) }
    @objc func focusSpace(_ sender: NSMenuItem) { window?.focusSpace(sender.tag) }
    @objc func focusPane(_ sender: NSMenuItem) { window?.focusPane(sender.tag) }
    @objc func zoomIn() { window?.zoom(by: 1) }
    @objc func zoomOut() { window?.zoom(by: -1) }
    @objc func resetZoom() { window?.resetZoom() }
    @objc func copyURLAsMarkdown() { window?.copyURLAsMarkdown() }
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
    @objc func showPasswords() { PasswordsPanel.shared.show() }

    @objc func importPasswords() {
        PasswordsPanel.shared.show()
        PasswordImport.run(from: NSApp.keyWindow) { PasswordsPanel.shared.load() }
    }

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
                guard let window = self?.front?.window, let view = window.contentView else {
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

            guard let browser = front else { return NSApp.terminate(nil) }
            let tab = browser.createTab("https://example.com")
            try? await Task.sleep(for: .seconds(3))

            // A third party no list names: proves the page can pull in a
            // cross-origin script at all, so a blocked one means something.
            let control = "https://cdnjs.cloudflare.com/ajax/libs/lodash.js/4.17.21/lodash.min.js"
            let controlLoaded = await loads(control, in: tab)
            let trackerLoaded = await loads(Self.tracker, in: tab)
            print("control script:          \(controlLoaded ? "loaded" : "did not load")")
            print("tracker script:          \(trackerLoaded ? "LOADED — not blocked" : "blocked")")

            let blocks = controlLoaded && !trackerLoaded
            print(blocks
                ? "blocking:                works — the tracker is stopped before the request leaves"
                : "blocking:                INCONCLUSIVE (control=\(controlLoaded), tracker=\(trackerLoaded))")

            // --- a second window, showing a space of its own ---------------
            print("")
            let second = open()
            try? await Task.sleep(for: .seconds(1))
            print("windows open:            \(windows.count)")
            print("windows extensions see:  \(Extensions.shared.windows.count)")

            var spacesApart = true
            if store.data.spaces.count > 1 {
                let other = store.data.spaces.first { $0.id != browser.space.id }!
                second.switchSpace(other.id)
                spacesApart = browser.space.id != second.space.id
                print("window 1 space:          \(browser.space.name)")
                print("window 2 space:          \(second.space.name)")
            } else {
                print("only one space, so the two windows can't differ")
            }

            // A tab in the second window must not show up in the first.
            // By identity, not by address: a restored session can hold a tab
            // on the same page, and matching the URL mistook that for a leak.
            let elsewhere = second.createTab("https://example.org")
            try? await Task.sleep(for: .seconds(1))
            let leaked = browser.all.contains { $0 === elsewhere }
            print("tabs stay in their window: \(leaked ? "NO — leaked" : "yes")")

            saveSession()
            let written = SessionFile.read()?.windows.count ?? 0
            print("windows in session.json: \(written)")

            let multi = windows.count == 2 && Extensions.shared.windows.count == 2
                && spacesApart && !leaked && written == 2
            print(multi
                ? "windows:                 work — two windows, their own spaces and tabs"
                : "windows:                 FAILED")

            // --- discarding a background tab ------------------------------
            print("")
            // A tab the reaper could take: in the first window, not on
            // screen, with a page in it and somewhere to go back to.
            let spare = browser.createTab("https://example.com")
            try? await Task.sleep(for: .seconds(2))
            spare.load(URL(string: "https://example.org")!)
            try? await Task.sleep(for: .seconds(2))
            browser.activate(tab) // put something else in front
            try? await Task.sleep(for: .seconds(1))

            let wasLive = spare.isLive
            let wentBack = spare.canGoBack
            Reaper.shared.sweep(everything: true)
            try? await Task.sleep(for: .seconds(1))

            let dropped = !spare.isLive
            let kept = TabState.read(spare.id) != nil
            let stillListed = browser.all.contains { $0 === spare } && !spare.displayTitle.isEmpty
            print("tab had a page:          \(wasLive ? "yes" : "NO")")
            print("page taken away:         \(dropped ? "yes" : "NO — still live")")
            print("state kept for later:    \(kept ? "yes" : "NO")")
            print("row still in sidebar:    \(stillListed ? "yes" : "NO")")

            // The tab in front must never be a candidate.
            let frontKept = tab.isLive
            print("front tab untouched:     \(frontKept ? "yes" : "NO — discarded")")

            // Opening it again puts the page back where it was, history and
            // all, which is the difference between discarding and closing.
            browser.activate(spare)
            try? await Task.sleep(for: .seconds(3))
            let back = spare.isLive && spare.canGoBack == wentBack
            print("woke with its history:   \(back ? "yes" : "NO")")

            let memory = wasLive && dropped && kept && stillListed && frontKept && back
            print(memory
                ? "discarding:              works — background pages go, the tabs stay"
                : "discarding:              FAILED")

            print("")
            print(blocks && multi && memory ? "RESULT: pass" : "RESULT: fail")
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
// MARK: - first run

extension AppDelegate {
    /// Asked once the window is up, so the question arrives on it as a sheet.
    /// The window decides whether to ask at all.
    func offerArcImportOnFirstRun() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            MainActor.assumeIsolated { self?.front?.offerArcImportOnFirstRun() }
        }
    }
}

// MARK: - Arc's arrow keys

extension AppDelegate {
    /// ⌘← and ⌘→ go back and forward, as they do in Arc, alongside ⌘[ and ⌘].
    ///
    /// Not menu items: a second row saying "Back" only to carry a second key
    /// is clutter, and AppKit will not fire a hidden one. So the keys are
    /// watched directly.
    ///
    /// They are left alone while anything is being typed. In a text field
    /// ⌘← and ⌘→ are start and end of the line, and taking those would make
    /// the address bar behave unlike every other box on the Mac.
    func watchForArrowNavigation() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, let window = self.front else { return event }
                let wanted: NSEvent.ModifierFlags = [.command]
                guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == wanted,
                      let key = event.charactersIgnoringModifiers?.unicodeScalars.first?.value
                else { return event }
                // A field editor is in front: the keys are the text's.
                if let responder = window.window?.firstResponder,
                   responder is NSText || responder is NSTextView { return event }
                switch Int(key) {
                case NSLeftArrowFunctionKey: window.activeTab?.goBack(); return nil
                case NSRightArrowFunctionKey: window.activeTab?.goForward(); return nil
                default: return event
                }
            }
        }
    }
}
