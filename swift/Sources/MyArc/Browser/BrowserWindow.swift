import WebKit

// A window: a sidebar on the left, the pages on the right, and everything
// the menus and the sidebar can ask for.
//
// There can be several. Each one is showing a space of its own — work in
// this window, personal in that one — so the space in front is the window's,
// not the app's. What the store keeps is only which space a new window opens
// with. Tabs belong to the window that opened them.

@MainActor
final class BrowserWindow: NSObject, NSWindowDelegate {
    let store: Store
    let histories: Histories

    private(set) var window: NSWindow?
    private var root: FlippedView!
    private(set) var sidebar: Sidebar!
    private(set) var stage: Stage!
    private var resizer: Resizer!
    private var devBar: DevBar!
    private var commandBar: CommandBar?
    private var findBar: FindBar?
    private var emptyLabel: NSTextField!

    /// Every open tab, in no particular order.
    private(set) var all: [Tab] = []
    /// Tabs with no bookmark, in the order the sidebar lists them.
    private var loose: [UUID] = []
    /// Activation history, most recent last.
    private var recent: [UUID] = []

    /// The tab used before this one, in this space. Control-Tab's other end.
    var previousTab: Tab? {
        recent.dropLast().reversed()
            .compactMap { id in all.first { $0.id == id } }
            .first { $0.spaceID == spaceID && $0 !== activeTab }
    }
    private(set) var activeTab: Tab?

    var sidebarWidth: CGFloat
    private(set) var sidebarHidden = false

    /// The space this window is showing.
    private(set) var spaceID: String
    var space: Space { store.space(spaceID) ?? store.data.spaces[0] }

    /// Told when the window goes away, so the app can forget it.
    var onClosed: ((BrowserWindow) -> Void)?

    private var sessionReady = false
    private var sessionSave: Timer?

    /// `restoring` is the tabs this window had when the app last quit; a
    /// window opened with ⌘N has none and starts empty.
    init(store: Store, histories: Histories, spaceID: String? = nil, restoring: SavedWindow? = nil) {
        self.store = store
        self.histories = histories
        self.spaceID = spaceID
            ?? restoring?.activeSpaceId
            ?? store.data.activeSpaceId
            ?? store.data.spaces[0].id
        if store.space(self.spaceID) == nil { self.spaceID = store.data.spaces[0].id }
        self.sidebarWidth = CGFloat(store.data.sidebarWidth ?? Double(Theme.sidebarDefault))
            .clamped(Theme.sidebarMin, Theme.sidebarMax)
        super.init()
        build()
        Extensions.shared.opened(window: self)
        if let restoring {
            restore(restoring)
        } else {
            sessionReady = true
            refresh()
        }
    }

    // MARK: - putting the window together

    private func build() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        // ARC owns the window through `self.window`. AppKit's default is to
        // release a window again when it closes, which with ARC is one
        // release too many: the window is freed while this still points at
        // it, and the next drain of the autorelease pool lands on freed
        // memory. That is the crash report after every quit.
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 720, height: 420)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.backgroundColor = Theme.bg
        window.isMovableByWindowBackground = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.delegate = self
        window.tabbingMode = .disallowed
        window.center()

        root = FlippedView(frame: window.contentLayoutRect)
        root.fill(Theme.bg)
        root.autoresizingMask = [.width, .height]
        window.contentView = root

        sidebar = Sidebar(browser: self)
        root.addSubview(sidebar)

        stage = Stage(frame: .zero)
        stage.onFocus = { [weak self] index in
            guard let self, let tab = self.stage.panes[safe: index] else { return }
            self.setActive(tab, movePane: false)
        }
        stage.onResize = { [weak self] in self?.saveSessionSoon() }
        root.addSubview(stage)

        devBar = DevBar(browser: self)
        devBar.isHidden = true
        root.addSubview(devBar)

        emptyLabel = NSTextField(labelWithString: "Press ⌘T to open a tab")
        emptyLabel.font = NSFont.systemFont(ofSize: 13)
        emptyLabel.textColor = Theme.textDim
        emptyLabel.alignment = .center
        root.addSubview(emptyLabel)

        resizer = Resizer()
        resizer.onDrag = { [weak self] width, done in self?.resizeSidebar(width, done: done) }
        root.addSubview(resizer)

        self.window = window
        // The traffic lights sit over the sidebar, where the CSS put them.
        positionTrafficLights()
        window.makeKeyAndOrderFront(nil)
        layoutViews()
    }

    private func positionTrafficLights() {
        guard let window else { return }
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let button = window.standardWindowButton(kind) else { continue }
            button.isHidden = sidebarHidden
        }
    }

    func layoutViews() {
        guard let window else { return }
        let size = root.bounds.size
        let left = sidebarHidden ? Theme.gap : sidebarWidth
        sidebar.frame = NSRect(x: 0, y: 0, width: sidebarHidden ? 0 : sidebarWidth, height: size.height)
        sidebar.isHidden = sidebarHidden

        let devMode = !sidebarHidden && store.isDevSite(Address.host(of: activeTab?.url))
        let top = devMode ? Theme.devBar : Theme.gap
        devBar.isHidden = !devMode
        if devMode {
            devBar.frame = NSRect(x: left, y: 0, width: max(0, size.width - left - Theme.gap), height: Theme.devBar)
        }

        stage.frame = NSRect(
            x: left, y: 0,
            width: max(0, size.width - left - Theme.gap),
            height: max(0, size.height - Theme.gap)
        )
        stage.inset = top

        emptyLabel.isHidden = !stage.panes.isEmpty
        emptyLabel.frame = NSRect(
            x: left, y: size.height / 2 - 10,
            width: max(0, size.width - left - Theme.gap), height: 20
        )

        resizer.frame = NSRect(x: max(0, left - 3), y: 0, width: 6, height: size.height)
        resizer.isHidden = sidebarHidden
        resizer.startWidth = sidebarWidth

        commandBar?.frame = root.bounds
        if let findBar {
            let width = min(380, max(0, stage.frame.width - 24))
            findBar.frame = NSRect(
                x: stage.frame.maxX - width - 12,
                y: stage.frame.minY + top + 10,
                width: width, height: 50
            )
        }
        _ = window
    }

    func windowDidResize(_ notification: Notification) { layoutViews() }
    func windowDidEnterFullScreen(_ notification: Notification) { layoutViews() }
    func windowDidExitFullScreen(_ notification: Notification) { layoutViews() }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        saveSession()
        return true
    }

    func windowWillClose(_ notification: Notification) {
        saveSession()
        Extensions.shared.closing(window: self, tabs: all)
        all.forEach { $0.close() }
        all = []
        window = nil
        onClosed?(self)
    }

    // MARK: - tabs

    /// Tabs that must not be discarded: the one in front, and anything
    /// in a pane of a split. The reaper asks for these.
    var showing: Set<UUID> {
        var kept = Set(stage.panes.map(\.id))
        if let activeTab { kept.insert(activeTab.id) }
        return kept
    }

    func tabs(in space: Space) -> [Tab] {
        let mine = all.filter { $0.spaceID == space.id }
        let order = loose
        let looseTabs = order.compactMap { id in mine.first { $0.id == id } }
        let pinned = mine.filter { $0.bookmarkID != nil }
        return looseTabs + pinned
    }

    /// Tabs with no bookmark, which is what the sidebar's tab list shows.
    func looseTabs(in space: Space) -> [Tab] {
        loose.compactMap { id in all.first { $0.id == id && $0.spaceID == space.id } }
    }

    func tab(for bookmarkID: String) -> Tab? {
        all.first { $0.bookmarkID == bookmarkID }
    }

    @discardableResult
    func createTab(
        _ url: String,
        bookmarkID: String? = nil,
        activate: Bool = true,
        space: Space? = nil,
        restore: SavedTab? = nil,
        inNewPane: Bool = false
    ) -> Tab {
        let space = space ?? self.space
        let tab = Tab(url: url, space: space, bookmarkID: bookmarkID, restore: restore)
        tab.owner = self
        tab.onChange = { [weak self] changed in self?.tabChanged(changed) }
        tab.onNewTab = { [weak self] target, front in
            self?.createTab(target.absoluteString, activate: front)
        }
        tab.onClose = { [weak self] closing in self?.close(closing) }
        tab.onNavigate = { [weak self] navigated in self?.tabNavigated(navigated) }

        all.append(tab)
        if bookmarkID == nil { loose.insert(tab.id, at: 0) }
        if restore == nil, let target = URL(string: url) { tab.load(target) }
        Extensions.shared.opened(tab)

        if activate {
            if inNewPane, stage.add(tab) {
                setActive(tab, movePane: false)
            } else {
                self.activate(tab)
            }
        } else {
            refresh()
        }
        return tab
    }

    func activate(_ tab: Tab) {
        guard all.contains(where: { $0 === tab }) else { return }
        // Following a tab into another space switches to it.
        if tab.spaceID != space.id {
            discardIncognitoOnLeave()
            spaceID = tab.spaceID
            store.data.activeSpaceId = tab.spaceID // what the next new window opens with
            store.save()
            stage.show([])
        }
        setActive(tab, movePane: true)
    }

    private func setActive(_ tab: Tab, movePane: Bool) {
        let previous = activeTab
        activeTab = tab
        recent.removeAll { $0 == tab.id }
        recent.append(tab.id)
        tab.wake()

        if movePane {
            if let index = stage.index(of: tab) {
                stage.focus(index)
            } else if stage.panes.isEmpty {
                stage.show([tab])
            } else {
                stage.replaceFocused(with: tab)
            }
        }
        hideCommandBar()
        if findBar != nil, findBar?.tab !== tab { closeFind(focusPage: false) }
        layoutViews()
        tab.webView.window?.makeFirstResponder(tab.webView)
        if previous !== tab { Extensions.shared.activated(tab, previous: previous) }
        refresh()
    }

    /// ⌥⌘S: put the next tab beside this one, or a new one if there isn't one.
    func splitCurrent() {
        guard let active = activeTab else { return showCommandBar(newTab: true) }
        guard stage.panes.count < Stage.most else { return notify("Four pages side by side is the most") }
        let others = tabs(in: space).filter { tab in
            tab !== active && !stage.panes.contains { $0 === tab }
        }
        if let next = others.first {
            next.wake()
            stage.add(next)
            setActive(next, movePane: false)
        } else {
            showCommandBar(newTab: true, intoNewPane: true)
        }
        layoutViews()
        saveSessionSoon()
    }

    /// ⌥⌘W: close the pane the keys are in, keeping its tab open.
    func closePane() {
        guard stage.isSplit else { return notify("There's only one page") }
        let index = stage.focused
        stage.remove(at: index)
        if let tab = stage.focusedTab { setActive(tab, movePane: false) }
        layoutViews()
        saveSessionSoon()
    }

    func toggleSplitAxis() {
        guard stage.isSplit else { return }
        stage.axis = stage.axis == .horizontal ? .vertical : .horizontal
        stage.show(stage.panes, sizes: Stage.even(stage.panes.count), focused: stage.focused)
        layoutViews()
    }

    func close(_ tab: Tab) {
        guard let index = all.firstIndex(where: { $0 === tab }) else { return }
        remember(tab)
        if findBar?.tab === tab { closeFind(focusPage: false) }
        Extensions.shared.closed(tab)
        all.remove(at: index)
        loose.removeAll { $0 == tab.id }
        recent.removeAll { $0 == tab.id }

        let paneIndex = stage.index(of: tab)
        stage.remove(tab)
        tab.close()

        if activeTab === tab {
            activeTab = nil
            // Prefer whatever is still on screen, then the last tab used.
            if let shown = stage.focusedTab ?? (paneIndex != nil ? stage.panes.first : nil) {
                setActive(shown, movePane: false)
            } else if let last = lastTab(in: tab.spaceID) {
                activate(last)
            }
        }
        layoutViews()
        refresh()
    }

    func closeActive() {
        guard let activeTab else { return }
        close(activeTab)
    }

    func clearTabs() {
        looseTabs(in: space).forEach { close($0) }
    }

    private func lastTab(in spaceID: String) -> Tab? {
        recent.reversed().compactMap { id in all.first { $0.id == id } }.first { $0.spaceID == spaceID }
    }

    // MARK: - reopening a closed tab

    /// A tab that was closed, kept so Shift-Cmd-T can put it back.
    struct ClosedTab {
        let url: String
        let spaceID: String
    }

    /// Newest last. Bookmarked tabs are left out — closing one only puts
    /// the page away, the bookmark is still sitting in the sidebar — and so
    /// are incognito ones, since a space that forgets when it closes should
    /// not leave its pages on a list.
    private(set) var closedTabs: [ClosedTab] = []
    private let closedTabLimit = 25

    private func remember(_ tab: Tab) {
        guard tab.bookmarkID == nil, !tab.url.isEmpty,
              store.space(tab.spaceID)?.isIncognito != true
        else { return }
        closedTabs.append(ClosedTab(url: tab.url, spaceID: tab.spaceID))
        if closedTabs.count > closedTabLimit { closedTabs.removeFirst() }
    }

    /// Puts the last closed tab back, in the space it was closed from.
    func reopenClosed() {
        guard let last = closedTabs.popLast() else { return notify("No closed tabs") }
        guard let space = store.space(last.spaceID) else { return }
        if last.spaceID != spaceID { switchSpace(last.spaceID) }
        createTab(last.url, activate: true, space: space)
    }

    func open(_ input: String, newTab: Bool, intoNewPane: Bool = false) {
        guard let url = Address.url(from: input) else { return }
        if intoNewPane {
            createTab(url.absoluteString, inNewPane: true)
        } else if let activeTab, !newTab {
            activeTab.load(url)
            activeTab.webView.window?.makeFirstResponder(activeTab.webView)
        } else {
            createTab(url.absoluteString)
        }
    }

    func moveTab(_ id: UUID, before: UUID?) {
        guard loose.contains(id), id != before else { return refresh() }
        loose.removeAll { $0 == id }
        let at = before.flatMap { loose.firstIndex(of: $0) }
        loose.insert(id, at: at ?? loose.count)
        refresh()
        saveSessionSoon()
    }

    private func tabChanged(_ tab: Tab) {
        if !tab.title.isEmpty { historyFor(tab).update(tab.url, title: tab.title) }
        if let favicon = tab.favicon {
            historyFor(tab).update(tab.url, favicon: favicon)
            // A bookmark keeps the icon of the site it points at.
            if let id = tab.bookmarkID, let node = store.node(id),
               node.favicon != favicon, Address.sameSite(tab.url, node.url) {
                node.favicon = favicon
                store.save()
            }
        }
        Extensions.shared.changed([.title, .URL, .loading], for: tab)
        refresh()
        saveSessionSoon()
    }

    private func tabNavigated(_ tab: Tab) {
        historyFor(tab).visit(tab.url, title: tab.title.isEmpty ? nil : tab.title)
        if tab === activeTab { layoutViews() } // the Developer Mode bar may come or go
        refresh()
    }

    func historyFor(_ tab: Tab?) -> History {
        let space = (tab.flatMap { store.space($0.spaceID) }) ?? self.space
        return histories.history(for: space)
    }

    // MARK: - bookmarks

    func openBookmark(_ id: String) {
        guard let node = store.node(id), !node.isFolder, let url = node.url else { return }
        if let open = tab(for: id) { activate(open) } else { createTab(url, bookmarkID: id) }
    }

    func openFavorite(_ index: Int) {
        guard let node = space.favorites[safe: index] else { return }
        openBookmark(node.id)
    }

    /// Turns an open tab into a bookmark; the tab stays attached to it.
    func pin(_ tab: Tab, _ target: Target) {
        guard tab.bookmarkID == nil, store.space(tab.spaceID)?.isIncognito != true else { return refresh() }
        let node = Node.bookmark(tab.title.isEmpty ? tab.url : tab.title, tab.url, favicon: tab.favicon)
        guard store.insert(node, target, in: space) else { return refresh() }
        store.save()
        tab.bookmarkID = node.id
        loose.removeAll { $0 == tab.id }
        refresh()
    }

    func pinActive(_ target: Target) {
        guard let activeTab, !space.isIncognito else { return }
        if let id = activeTab.bookmarkID {
            moveNode(id, target)
        } else {
            pin(activeTab, target)
        }
    }

    /// Removes a bookmark but keeps its page open as a plain tab.
    func unpin(_ id: String, before: UUID? = nil) {
        guard let node = store.node(id), !node.isFolder, let url = node.url else { return refresh() }
        let open = tab(for: id) ?? createTab(url, activate: false)
        store.remove(id)
        store.save()
        open.bookmarkID = nil
        loose.removeAll { $0 == open.id }
        let at = before.flatMap { loose.firstIndex(of: $0) }
        loose.insert(open.id, at: at ?? loose.count)
        refresh()
    }

    func moveNode(_ id: String, _ target: Target) {
        if !space.isIncognito, store.move(id, target, in: space) { store.save() }
        refresh()
    }

    func deleteNode(_ id: String) {
        guard let node = store.remove(id) else { return }
        store.save()
        // Its tabs stay open, as plain tabs.
        for bookmarkID in node.bookmarkIDs {
            guard let open = tab(for: bookmarkID) else { continue }
            open.bookmarkID = nil
            loose.insert(open.id, at: 0)
        }
        refresh()
    }

    func newFolder(in parentID: String?) {
        guard !space.isIncognito else { return }
        let node = Node.folder("New Folder")
        if let parentID, let parent = store.node(parentID) { parent.open = true }
        guard store.insert(node, Target(zone: .pinned, parentID: parentID), in: space) else { return }
        store.save()
        refresh()
        sidebar.beginRename(node.id)
    }

    func rename(_ id: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let node = store.node(id) else { return }
        node.label = trimmed
        store.save()
        refresh()
    }

    func toggleFolder(_ id: String) {
        guard let node = store.node(id), node.isFolder else { return }
        node.open = !(node.open ?? true)
        store.save()
        refresh()
    }

    // MARK: - spaces

    func switchSpace(_ id: String) {
        guard let next = store.space(id), next.id != space.id else { return }
        discardIncognitoOnLeave()
        hideCommandBar()
        stage.show([])
        activeTab = nil
        spaceID = id
        store.data.activeSpaceId = id
        store.save()
        if let last = lastTab(in: id) {
            activate(last)
        } else {
            layoutViews()
            refresh()
        }
    }

    func newSpace() {
        let created = store.addSpace("Space \(store.data.spaces.count + 1)")
        store.save()
        switchSpace(created.id)
        sidebar.beginRenameSpace(created.id)
    }

    func renameSpace(_ id: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let space = store.space(id) else { return }
        space.name = trimmed
        store.save()
        refresh()
    }

    func deleteSpace(_ id: String) {
        guard let space = store.space(id), store.data.spaces.count > 1 else { return }
        Task { @MainActor in
            let answer = await Dialogs.ask(
                message: "Delete “\(space.name)”?",
                detail: "Its favorites, folders and open tabs are removed, and you are signed out of every site in it. This can't be undone.",
                buttons: ["Delete Space", "Cancel"],
                window: window
            )
            guard answer.button == 0 else { return }
            all.filter { $0.spaceID == id }.forEach { close($0) }
            let wasActive = space.id == id
            store.removeSpace(id)
            if wasActive { spaceID = store.data.spaces[0].id }
            store.save()
            Profiles.forget(space)
            histories.forget(space)
            if wasActive {
                activeTab = nil
                stage.show([])
                if let last = lastTab(in: space.id) { activate(last) } else { layoutViews() }
            }
            refresh()
        }
    }

    // MARK: - incognito

    /// ⇧⌘N: a space that writes nothing to disk and is gone when you leave it.
    func openIncognito() {
        if store.temporary == nil {
            let space = Space(name: "Incognito", partition: "incognito", incognito: true)
            store.temporary = space
        }
        guard let incognito = store.temporary else { return }
        if space.id != incognito.id {
            store.returnSpaceID = space.id
            // The incognito space isn't in `spaces`, so switch by hand.
            discardIncognitoOnLeave()
            hideCommandBar()
            stage.show([])
            activeTab = nil
            spaceID = incognito.id
            layoutViews()
            refresh()
        }
        showCommandBar(newTab: true)
    }

    func closeIncognito() {
        guard let incognito = store.temporary else { return }
        let wasActive = space.id == incognito.id
        all.filter { $0.spaceID == incognito.id }.forEach { close($0) }
        if wasActive {
            spaceID = store.returnSpaceID ?? store.data.spaces[0].id
            activeTab = nil
            stage.show([])
            if let last = lastTab(in: space.id) { activate(last) }
        }
        Profiles.forget(incognito)
        store.temporary = nil
        store.returnSpaceID = nil
        store.save()
        layoutViews()
        refresh()
    }

    /// Leaving incognito throws it away, open tabs and all.
    private func discardIncognitoOnLeave() {
        guard space.isIncognito, let leaving = store.temporary else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.store.temporary?.id == leaving.id, self.space.id != leaving.id else { return }
            self.closeIncognito()
        }
    }

    // MARK: - the sidebar's chrome

    func toggleSidebar() {
        sidebarHidden.toggle()
        positionTrafficLights()
        layoutViews()
        refresh()
    }

    private func resizeSidebar(_ width: CGFloat, done: Bool) {
        sidebarWidth = width.clamped(Theme.sidebarMin, Theme.sidebarMax)
        layoutViews()
        if done {
            store.data.sidebarWidth = Double(sidebarWidth)
            store.save()
        }
    }

    func notify(_ text: String) {
        sidebar.toast(text)
    }

    func refresh() {
        sidebar.reload()
        devBar.reload()
    }

    // MARK: - the command bar

    func showCommandBar(newTab: Bool, intoNewPane: Bool = false) {
        let bar = commandBar ?? {
            let made = CommandBar(browser: self)
            commandBar = made
            root.addSubview(made)
            return made
        }()
        bar.frame = root.bounds
        bar.isHidden = false
        bar.intoNewPane = intoNewPane
        bar.present(editing: newTab ? nil : activeTab?.url, items: commandItems())
        window?.makeFirstResponder(bar.field)
    }

    func hideCommandBar() {
        guard let commandBar, !commandBar.isHidden else { return }
        commandBar.isHidden = true
        if let activeTab { window?.makeFirstResponder(activeTab.webView) }
    }

    /// Open tabs first (most recently used), then bookmarks with no tab open,
    /// then history.
    func commandItems() -> [CommandBar.Item] {
        let space = self.space
        let order = Array(recent.reversed()) + all.map(\.id)
        var seen = Set<UUID>()
        var items: [CommandBar.Item] = []

        for id in order where !seen.contains(id) {
            seen.insert(id)
            guard let tab = all.first(where: { $0.id == id }), tab.spaceID == space.id, tab !== activeTab else { continue }
            items.append(.init(kind: .tab, tabID: tab.id, title: tab.displayTitle, url: tab.url, favicon: tab.favicon, path: nil))
        }

        var bookmarks: [CommandBar.Item] = []
        func walk(_ list: [Node], _ trail: [String]) {
            for node in list {
                if node.isFolder {
                    walk(node.kids, trail + [node.label])
                } else if tab(for: node.id) == nil, let url = node.url {
                    bookmarks.append(.init(
                        kind: .bookmark, bookmarkID: node.id, title: node.label, url: url,
                        favicon: node.favicon, path: trail.joined(separator: " / ")
                    ))
                }
            }
        }
        walk(space.favorites, ["Favorites"])
        walk(space.pinned, [])
        items += bookmarks

        let offered = Set(items.compactMap { Address.key($0.url) })
        items += historyFor(nil).ranked()
            .filter { !offered.contains($0.url) }
            .map { .init(kind: .history, title: $0.title.isEmpty ? $0.url : $0.title, url: $0.url, favicon: $0.favicon, path: nil) }
        return items
    }

    // MARK: - find in page

    func openFind() {
        guard let activeTab else { return }
        let bar = findBar ?? {
            let made = FindBar(browser: self)
            findBar = made
            root.addSubview(made)
            return made
        }()
        bar.tab = activeTab
        bar.isHidden = false
        layoutViews()
        window?.makeFirstResponder(bar.field)
    }

    func closeFind(focusPage: Bool = true) {
        guard let findBar else { return }
        findBar.isHidden = true
        findBar.tab?.webView.evaluateJavaScript("window.getSelection().removeAllRanges()")
        if focusPage, let activeTab { window?.makeFirstResponder(activeTab.webView) }
        self.findBar = nil
        findBar.removeFromSuperview()
    }

    func findStep(forward: Bool) {
        guard let findBar, !findBar.isHidden else { return openFind() }
        findBar.step(forward: forward)
    }

    // MARK: - session
    //
    // Each window saves its own tabs. The app collects every window's and
    // writes the file, so one window closing doesn't take the others' tabs
    // out of it.

    func saveSessionSoon() {
        guard sessionReady else { return }
        sessionSave?.invalidate()
        sessionSave = Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveSession() }
        }
    }

    func saveSession() {
        sessionSave?.invalidate()
        guard sessionReady else { return }
        onSaveSession?()
    }

    /// Asked by the app when it writes the file.
    var onSaveSession: (() -> Void)?

    /// This window's tabs, ready for the file.
    func sessionSnapshot() -> SavedWindow? {
        guard sessionReady else { return nil }
        var spaces: [String: SavedSpace] = [:]
        for space in store.data.spaces {
            let ordered = tabs(in: space)
            guard !ordered.isEmpty else { continue }
            let last = lastTab(in: space.id)
            spaces[space.id] = SavedSpace(
                active: ordered.firstIndex { $0 === last } ?? 0,
                tabs: ordered.map {
                    SavedTab(url: $0.pendingURL ?? $0.url, title: $0.title, favicon: $0.favicon, bookmarkId: $0.bookmarkID)
                }
            )
        }
        // An empty window is still a window, so it is saved either way.
        let current = space.isIncognito ? store.returnSpaceID : space.id
        let box = window?.frame
        return SavedWindow(
            activeSpaceId: current,
            spaces: spaces,
            frame: box.map { [$0.origin.x, $0.origin.y, $0.width, $0.height] }
        )
    }

    private func restore(_ saved: SavedWindow) {
        if let frame = saved.frame, frame.count == 4 {
            let box = NSRect(x: frame[0], y: frame[1], width: frame[2], height: frame[3])
            // Only if it still lands on a screen that exists.
            if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(box) }) {
                window?.setFrame(box, display: false)
            }
        }
        for (spaceID, entry) in saved.spaces {
            guard let space = store.space(spaceID), !space.isIncognito else { continue }
            var made: [Tab] = []
            for item in entry.tabs where !item.url.isEmpty {
                // Re-attach to its bookmark if that still exists and is free.
                let bookmarkID = item.bookmarkId.flatMap { id in
                    store.node(id) != nil && tab(for: id) == nil ? id : nil
                }
                made.append(createTab(
                    item.url, bookmarkID: bookmarkID, activate: false, space: space, restore: item
                ))
            }
            // createTab puts new tabs first; put this space's back in order.
            let looseIDs = made.filter { $0.bookmarkID == nil }.map(\.id)
            loose.removeAll { looseIDs.contains($0) }
            loose += looseIDs
            if let front = made[safe: entry.active] { recent.append(front.id) }
        }
        sessionReady = true
        if let last = lastTab(in: space.id) { activate(last) } else { refresh() }
    }

    // MARK: - links from other apps

    func openFromOS(_ url: URL) {
        guard ["http", "https", "file"].contains(url.scheme?.lowercased() ?? "") else { return }
        hideCommandBar()
        createTab(url.absoluteString)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

// MARK: - odds and ends

extension CGFloat {
    func clamped(_ low: CGFloat, _ high: CGFloat) -> CGFloat {
        Swift.min(high, Swift.max(low, self))
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

/// The strip between the sidebar and the pages, which drags.
@MainActor
final class Resizer: FlippedView {
    var onDrag: ((CGFloat, Bool) -> Void)?
    var startWidth: CGFloat = Theme.sidebarDefault
    private var from: CGFloat?
    private var base: CGFloat = 0

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func mouseDown(with event: NSEvent) {
        from = event.locationInWindow.x
        base = startWidth
    }

    override func mouseDragged(with event: NSEvent) {
        guard let from else { return }
        onDrag?(base + (event.locationInWindow.x - from), false)
    }

    override func mouseUp(with event: NSEvent) {
        guard let from else { return }
        onDrag?(base + (event.locationInWindow.x - from), true)
        self.from = nil
    }
}
