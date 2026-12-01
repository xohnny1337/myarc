import WebKit

// Chrome extensions, through WebKit's own web-extension support (macOS 15.4
// and later). An unpacked folder or a Chrome Web Store id is turned into a
// WKWebExtension, wrapped in a context, and loaded into one controller that
// every tab's configuration points at.
//
// The browser's side of the bargain is the two adapter protocols: WebKit asks
// what tabs and windows exist, and tells the extension when they change.
// Those live at the bottom of this file.

@MainActor
final class Extensions {
    static let shared = Extensions()

    let controller: WKWebExtensionController
    /// Loaded extensions, by folder id.
    private(set) var contexts: [String: WKWebExtensionContext] = [:]
    /// Every open window, in the order they were opened. Extensions ask
    /// what windows exist, so this has to be all of them.
    private var openWindows: [WeakWindow] = []

    private struct WeakWindow {
        weak var window: BrowserWindow?
    }

    var windows: [BrowserWindow] {
        openWindows.compactMap(\.window)
    }

    /// The window an extension means by "the current one".
    var frontWindow: BrowserWindow? {
        windows.first { $0.window?.isKeyWindow == true } ?? windows.first
    }

    struct Installed: Identifiable {
        var id: String
        var name: String
        var folder: URL
        var loaded: Bool
        var trouble: String?
    }

    private(set) var trouble: [String: String] = [:]

    init() {
        controller = WKWebExtensionController(configuration: .default())
    }

    /// Every tab's configuration points at the one controller, which is what
    /// lets an extension see and act on the tabs.
    func attach(to configuration: WKWebViewConfiguration) {
        configuration.webExtensionController = controller
    }

    // MARK: - what's installed

    /// Each extension lives in its own folder under Extensions/.
    private var root: URL { Paths.extensions }

    var installed: [Installed] {
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []
        return folders
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("manifest.json").path) }
            .map { folder in
                let id = folder.lastPathComponent
                return Installed(
                    id: id,
                    name: Crx.manifestName(folder) ?? id,
                    folder: folder,
                    loaded: contexts[id] != nil,
                    trouble: trouble[id]
                )
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func folder(for id: String) -> URL {
        root.appendingPathComponent(id, isDirectory: true)
    }

    // MARK: - loading

    func loadAll() {
        for item in installed where contexts[item.id] == nil {
            Task { await load(item.id) }
        }
    }

    @discardableResult
    func load(_ id: String) async -> Bool {
        guard contexts[id] == nil else { return true }
        let folder = folder(for: id)
        do {
            let found = try await WKWebExtension(resourceBaseURL: folder)
            let context = WKWebExtensionContext(for: found)
            // A folder we unpacked is trusted as far as the manifest goes:
            // grant what it asked for rather than inventing a consent flow
            // WebKit would only ask about again.
            for permission in found.requestedPermissions {
                context.setPermissionStatus(.grantedExplicitly, for: permission)
            }
            for pattern in found.requestedPermissionMatchPatterns {
                context.setPermissionStatus(.grantedExplicitly, for: pattern)
            }
            try controller.load(context)
            contexts[id] = context
            trouble.removeValue(forKey: id)
            // Tell it about the windows and tabs that already exist.
            for window in windows {
                context.didOpenWindow(window)
                for tab in window.tabs(in: window.space) { context.didOpenTab(tab) }
                if let front = window.activeTab { context.didActivateTab(front, previousActiveTab: nil) }
            }
            if let front = frontWindow { context.didFocusWindow(front) }
            return true
        } catch {
            trouble[id] = error.localizedDescription
            return false
        }
    }

    func unload(_ id: String) {
        guard let context = contexts[id] else { return }
        try? controller.unload(context)
        contexts.removeValue(forKey: id)
    }

    /// Adds an extension from a Chrome Web Store link or id.
    func install(fromStore text: String) async throws -> String {
        guard let id = Crx.id(in: text) else { throw Crx.Refused.notAnID }
        let folder = folder(for: id)
        _ = try await Crx.install(id, into: folder)
        guard await load(id) else {
            throw NSError(
                domain: "MyArc", code: 1,
                userInfo: [NSLocalizedDescriptionKey: trouble[id] ?? "WebKit wouldn't load it"]
            )
        }
        return Crx.manifestName(folder) ?? id
    }

    /// Adds an unpacked extension: a folder with a manifest.json in it.
    func install(fromFolder source: URL) async throws -> String {
        guard FileManager.default.fileExists(atPath: source.appendingPathComponent("manifest.json").path) else {
            throw NSError(
                domain: "MyArc", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "That folder has no manifest.json in it"]
            )
        }
        // Keyed by where it came from, so the same folder added twice is one
        // extension, as Chrome does for a folder loaded unpacked.
        let id = "unpacked-" + String(abs(source.standardizedFileURL.path.hashValue), radix: 36)
        let folder = folder(for: id)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: folder)
        guard await load(id) else {
            try? FileManager.default.removeItem(at: folder)
            throw NSError(
                domain: "MyArc", code: 3,
                userInfo: [NSLocalizedDescriptionKey: trouble[id] ?? "WebKit wouldn't load it"]
            )
        }
        return Crx.manifestName(folder) ?? id
    }

    func remove(_ id: String) {
        unload(id)
        try? FileManager.default.removeItem(at: folder(for: id))
        trouble.removeValue(forKey: id)
    }

    // MARK: - toolbar actions

    /// The button an extension wants in the sidebar, for the tab in front.
    func actions(for tab: Tab?) -> [(context: WKWebExtensionContext, action: WKWebExtension.Action)] {
        contexts.values.compactMap { context in
            guard let action = context.action(for: tab) else { return nil }
            return (context, action)
        }
    }

    /// A keyboard shortcut an extension registered.
    func perform(event: NSEvent) -> Bool {
        for context in contexts.values where context.performCommand(for: event) {
            return true
        }
        return false
    }

    // MARK: - telling WebKit what changed

    func opened(window: BrowserWindow) {
        openWindows.removeAll { $0.window == nil || $0.window === window }
        openWindows.append(WeakWindow(window: window))
        controller.didOpenWindow(window)
        contexts.values.forEach { $0.didOpenWindow(window) }
    }

    func focused(window: BrowserWindow?) {
        controller.didFocusWindow(window)
        contexts.values.forEach { $0.didFocusWindow(window) }
    }

    func closing(window: BrowserWindow, tabs: [Tab]) {
        for tab in tabs {
            contexts.values.forEach { $0.didCloseTab(tab, windowIsClosing: true) }
        }
        controller.didCloseWindow(window)
        contexts.values.forEach { $0.didCloseWindow(window) }
        openWindows.removeAll { $0.window == nil || $0.window === window }
    }

    func opened(_ tab: Tab) {
        contexts.values.forEach { $0.didOpenTab(tab) }
    }

    func closed(_ tab: Tab, windowIsClosing: Bool = false) {
        contexts.values.forEach { $0.didCloseTab(tab, windowIsClosing: windowIsClosing) }
    }

    func activated(_ tab: Tab, previous: Tab?) {
        contexts.values.forEach { $0.didActivateTab(tab, previousActiveTab: previous) }
    }

    func changed(_ properties: WKWebExtension.TabChangedProperties, for tab: Tab) {
        contexts.values.forEach { $0.didChangeTabProperties(properties, for: tab) }
    }
}

// MARK: - the adapters
//
// WebKit asks these two for everything an extension wants to know: what the
// tab's URL and title are, what tabs a window holds, which one is in front.
// Every method is optional, so this is only what the extensions people
// actually install need.

extension Tab: WKWebExtensionTab {
    // `loaded`, not `webView`: an extension walking the tab list must not
    // build a page for every discarded tab it passes.
    func webView(for context: WKWebExtensionContext) -> WKWebView? { loaded }

    func url(for context: WKWebExtensionContext) -> URL? { URL(string: url) }

    func title(for context: WKWebExtensionContext) -> String? { displayTitle }

    func window(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? { owner }

    func isLoadingComplete(for context: WKWebExtensionContext) -> Bool { !loading }

    func isSelected(for context: WKWebExtensionContext) -> Bool { owner?.activeTab === self }

    func isPinned(for context: WKWebExtensionContext) -> Bool { bookmarkID != nil }

    func indexInWindow(for context: WKWebExtensionContext) -> Int {
        guard let owner, let space = owner.store.space(spaceID) else { return 0 }
        return owner.tabs(in: space).firstIndex { $0 === self } ?? 0
    }

    func activate(for context: WKWebExtensionContext) async throws {
        owner?.activate(self)
    }

    func loadURL(_ url: URL, for context: WKWebExtensionContext) async throws {
        load(url)
    }

    func reload(fromOrigin: Bool, for context: WKWebExtensionContext) async throws {
        fromOrigin ? hardReload() : reload()
    }

    func goBack(for context: WKWebExtensionContext) async throws { goBack() }

    func goForward(for context: WKWebExtensionContext) async throws { goForward() }

    func close(for context: WKWebExtensionContext) async throws {
        owner?.close(self)
    }

    func setPinned(_ pinned: Bool, for context: WKWebExtensionContext) async throws {
        guard pinned, bookmarkID == nil else { return }
        owner?.pin(self, Target(zone: .pinned))
    }

    func size(for context: WKWebExtensionContext) -> CGSize { loaded?.bounds.size ?? .zero }

    func zoomFactor(for context: WKWebExtensionContext) -> Double { Double(loaded?.pageZoom ?? 1) }

    func setZoomFactor(_ zoomFactor: Double, for context: WKWebExtensionContext) async throws {
        loaded?.pageZoom = CGFloat(zoomFactor)
    }

    func shouldGrantPermissionsOnUserGesture(for context: WKWebExtensionContext) -> Bool { true }
}

extension BrowserWindow: WKWebExtensionWindow {
    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] {
        tabs(in: space)
    }

    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
        activeTab
    }

    func windowType(for context: WKWebExtensionContext) -> WKWebExtension.WindowType {
        .normal
    }

    func windowState(for context: WKWebExtensionContext) -> WKWebExtension.WindowState {
        guard let window = window else { return .normal }
        if window.isMiniaturized { return .minimized }
        if window.styleMask.contains(.fullScreen) { return .fullscreen }
        return .normal
    }

    func isPrivate(for context: WKWebExtensionContext) -> Bool {
        space.isIncognito
    }

    func frame(for context: WKWebExtensionContext) -> CGRect {
        window?.frame ?? .zero
    }

    func screenFrame(for context: WKWebExtensionContext) -> CGRect {
        window?.screen?.frame ?? .zero
    }

    func focus(for context: WKWebExtensionContext) async throws {
        window?.makeKeyAndOrderFront(nil)
    }
}
