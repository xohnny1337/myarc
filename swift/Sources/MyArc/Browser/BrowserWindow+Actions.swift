import WebKit

// The menu items that aren't about tabs: the inspector, PDFs, clearing data,
// importing from Arc, becoming the default browser.

extension BrowserWindow {
    // MARK: - inspector

    /// WebKit has no public call to open the Web Inspector — `isInspectable`
    /// only makes the page inspectable, and the way in is the page's own
    /// right-click › Inspect Element. This asks WebKit's private inspector
    /// directly, and says so plainly if that stops working.
    func toggleInspector() {
        guard let tab = activeTab else { return }
        let selector = NSSelectorFromString("_inspector")
        guard tab.webView.responds(to: selector),
              let inspector = tab.webView.perform(selector)?.takeUnretainedValue() as? NSObject
        else {
            notify("Right-click the page › Inspect Element")
            return
        }
        let visible = (inspector.value(forKey: "isVisible") as? Bool) ?? false
        let action = NSSelectorFromString(visible ? "hide" : "show")
        if inspector.responds(to: action) {
            inspector.perform(action)
        } else {
            notify("Right-click the page › Inspect Element")
        }
    }

    // MARK: - PDF

    /// ⌘P: the page as it looks on screen, written to a PDF.
    func savePDF() {
        guard let tab = activeTab, let window else { return }
        let name = (tab.title.isEmpty ? "page" : tab.title)
            .replacingOccurrences(of: "[\\\\/:*?\"<>|]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = (name.isEmpty ? "page" : String(name.prefix(120))) + ".pdf"
        panel.allowedContentTypes = [.pdf]
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first

        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated {
                tab.webView.createPDF { result in
                    MainActor.assumeIsolated {
                        switch result {
                        case .success(let data):
                            do {
                                try data.write(to: url)
                                self?.notify("Saved as PDF")
                            } catch {
                                self?.notify("Couldn't save the PDF")
                            }
                        case .failure:
                            self?.notify("Couldn't make a PDF of this page")
                        }
                    }
                }
            }
        }
    }

    // MARK: - clearing

    func clearHistory() {
        Task { @MainActor in
            let answer = await Dialogs.ask(
                message: "Clear browsing history in “\(space.name)”?",
                detail: "Choose how far back. Cleared pages stop showing up in the command bar. Other spaces, bookmarks and open tabs are kept.",
                buttons: ["Last 24 Hours", "Last 7 Days", "All History", "Cancel"],
                window: window
            )
            let history = historyFor(nil)
            let day = 24.0 * 60 * 60 * 1000
            let now = Date().timeIntervalSince1970 * 1000
            switch answer.button {
            case 0:
                history.clear(since: now - day)
                notify("Cleared the last 24 hours of history")
            case 1:
                history.clear(since: now - 7 * day)
                notify("Cleared the last 7 days of history")
            case 2:
                history.clear()
                notify("Cleared all history")
            default:
                break
            }
        }
    }

    func clearBrowsingData() {
        let space = self.space
        Task { @MainActor in
            let answer = await Dialogs.ask(
                message: "Clear browsing data in “\(space.name)”?",
                detail: "Clearing cookies and site data signs you out of websites in this space. Other spaces aren't affected. This can't be undone.",
                buttons: ["Clear Everything", "Cookies and Site Data", "Cached Images and Files", "Cancel"],
                window: window
            )
            switch answer.button {
            case 0:
                await Profiles.clearAll(for: space)
                historyFor(nil).clear()
                notify("Cleared all browsing data")
            case 1:
                await Profiles.clearCookiesAndStorage(for: space)
                notify("Cleared cookies and site data")
            case 2:
                await Profiles.clearCache(for: space)
                notify("Cleared cached files")
            default:
                break
            }
        }
    }

    // MARK: - default browser

    func setAsDefaultBrowser() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        // macOS asks the user to confirm the switch itself.
        NSWorkspace.shared.setDefaultApplication(
            at: Bundle.main.bundleURL,
            toOpenURLsWithScheme: "https"
        ) { [weak self] error in
            MainActor.assumeIsolated {
                if error != nil {
                    self?.notify("macOS wouldn't change the default browser")
                } else {
                    NSWorkspace.shared.setDefaultApplication(
                        at: Bundle.main.bundleURL, toOpenURLsWithScheme: "http"
                    ) { _ in }
                }
            }
        }
        _ = bundleID
    }

    // MARK: - import from Arc

    /// The first time MyArc opens on a Mac that has Arc, offer to bring the
    /// spaces across. The importer has always been there under File, but a
    /// brand new window with an empty sidebar gives nobody a reason to go
    /// looking for it.
    ///
    /// Asked once and never again, whichever way it is answered. It stays
    /// quiet when there is no Arc to import from, when the sidebar already
    /// has something in it — this is for a fresh start, not a profile that
    /// has been in use — and during the snapshot and self-test runs, which
    /// must not stop on a dialog.
    func offerArcImportOnFirstRun() {
        let asked = "didOfferArcImport"
        let defaults = UserDefaults.standard
        let testing = CommandLine.arguments.contains("--snapshot")
            || CommandLine.arguments.contains("--selftest")
        guard !testing, !defaults.bool(forKey: asked),
              store.data.spaces.allSatisfy({ $0.pinned.isEmpty }),
              FileManager.default.fileExists(atPath: ArcImport.sidebarFile.path)
        else { return }
        defaults.set(true, forKey: asked)

        Task { @MainActor in
            let answer = await Dialogs.ask(
                message: "Bring your Arc spaces over?",
                detail: "Arc is installed on this Mac. MyArc can copy its spaces, "
                    + "folders and pinned tabs across. Nothing in Arc is changed.",
                buttons: ["Import…", "Not Now"],
                style: .informational,
                window: window
            )
            guard answer.button == 0 else { return }
            importFromArc()
        }
    }

    func importFromArc() {
        Task { @MainActor in
            let spaces: [ArcImport.ArcSpace]
            do {
                spaces = try ArcImport.read()
            } catch {
                await Dialogs.alert(
                    error.localizedDescription, host: nil, window: window
                )
                return
            }
            guard !spaces.isEmpty else {
                await Dialogs.alert(
                    "Arc doesn't seem to be installed on this Mac, or it has no spaces.",
                    host: nil, window: window
                )
                return
            }
            let summary = spaces.prefix(8).map { space in
                "• \(space.name): \(space.favorites.count) favorites, \(ArcImport.count(space.pinned)) pinned"
            }.joined(separator: "\n")
            let answer = await Dialogs.ask(
                message: "Import \(spaces.count) \(spaces.count == 1 ? "space" : "spaces") from Arc?",
                detail: summary + "\n\nEach becomes a new space here. Sign-ins can't be imported.",
                buttons: ["Import", "Cancel"],
                style: .informational,
                window: window
            )
            guard answer.button == 0 else { return }

            var created: [Space] = []
            for arc in spaces {
                let space = store.addSpace(arc.name)
                space.favorites = arc.favorites
                space.pinned = arc.pinned
                created.append(space)
            }
            store.save()
            if let first = created.first { switchSpace(first.id) }
            notify("Imported \(created.count) \(created.count == 1 ? "space" : "spaces") from Arc")
        }
    }

    // MARK: - extensions

    func addExtension() {
        Task { @MainActor in
            let answer = await Dialogs.ask(
                message: "Add a Chrome extension",
                detail: "Paste a Chrome Web Store link or an extension id, or choose an unpacked folder with a manifest.json in it.",
                buttons: ["From a Link…", "Choose a Folder…", "Cancel"],
                style: .informational,
                window: window
            )
            if answer.button == 0 {
                guard let text = await Dialogs.prompt(
                    "Chrome Web Store link or id", defaultText: "", host: nil, window: window
                ), !text.isEmpty else { return }
                notify("Fetching the extension…")
                do {
                    let name = try await Extensions.shared.install(fromStore: text)
                    notify("Added \(name)")
                } catch {
                    await Dialogs.alert(error.localizedDescription, host: nil, window: window)
                }
                refresh()
            } else if answer.button == 1 {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.prompt = "Add"
                guard panel.runModal() == .OK, let folder = panel.url else { return }
                do {
                    let name = try await Extensions.shared.install(fromFolder: folder)
                    notify("Added \(name)")
                } catch {
                    await Dialogs.alert(error.localizedDescription, host: nil, window: window)
                }
                refresh()
            }
        }
    }

    func manageExtensions() {
        let installed = Extensions.shared.installed
        guard !installed.isEmpty else { return addExtension() }
        let menu = NSMenu(title: "Extensions")
        for item in installed {
            let entry = menu.addItem(
                withTitle: item.trouble == nil ? item.name : "\(item.name) — \(item.trouble!)",
                action: #selector(removeExtensionItem(_:)),
                keyEquivalent: ""
            )
            entry.target = self
            entry.representedObject = item.id
            entry.state = item.loaded ? .on : .off
        }
        menu.addItem(.separator())
        let add = menu.addItem(withTitle: "Add Extension…", action: #selector(addExtensionItem), keyEquivalent: "")
        add.target = self
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    @objc private func addExtensionItem() { addExtension() }

    @objc private func removeExtensionItem(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        Task { @MainActor in
            let name = Extensions.shared.installed.first { $0.id == id }?.name ?? "this extension"
            let answer = await Dialogs.ask(
                message: "Remove \(name)?",
                detail: "Its files and its stored data are deleted.",
                buttons: ["Remove", "Cancel"],
                window: window
            )
            guard answer.button == 0 else { return }
            Extensions.shared.remove(id)
            refresh()
            notify("Removed \(name)")
        }
    }

    // MARK: - filter lists

    func updateFilterLists() {
        notify("Updating filter lists…")
        FilterList.shared.refresh { [weak self] status in
            self?.notify(status)
        }
    }
}
