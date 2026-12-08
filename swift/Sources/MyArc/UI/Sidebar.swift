import AppKit

/// What a row in the tree stands for. The outline view holds these, not the
/// model objects, so one list can mix folders, bookmarks and open tabs.
@MainActor
final class SidebarItem: NSObject {
    enum Kind {
        case node(Node)
        case tab(Tab)
        case divider
        case newTab
    }

    let kind: Kind
    init(_ kind: Kind) { self.kind = kind }

    var node: Node? { if case .node(let node) = kind { return node }; return nil }
    var tab: Tab? { if case .tab(let tab) = kind { return tab }; return nil }

    /// What goes on the dragging pasteboard.
    var dragID: String? {
        switch kind {
        case .node(let node): return "node:" + node.id
        case .tab(let tab): return "tab:" + tab.id.uuidString
        default: return nil
        }
    }
}

@MainActor
final class Sidebar: FlippedView {
    private unowned let browser: BrowserWindow
    private var store: Store { browser.store }

    private let dragType = NSPasteboard.PasteboardType("app.myarc.sidebar.item")

    // chrome
    private let back = NSButton()
    private let forward = NSButton()
    private let reloadButton = NSButton()
    private let urlbar = NSButton()
    /// The address, drawn apart from the button so it can be truncated and
    /// kept clear of the buttons at the bar's right end.
    private let urlText = PassthroughLabel(labelWithString: "")
    private let copyURL = CopyButton()
    private let siteMenu = NSButton()
    private let extensionsRow = FlippedView()

    // body
    private let favorites = FavoritesGrid()
    private let scroll = VerticalScrollView()
    private let outline = PlainOutlineView()
    private let spaceTitle = NSTextField(labelWithString: "")

    // footer
    private let footer = FlippedView()
    private let add = NSButton()
    /// The spaces row, rebuilt on reload and placed in layout().
    private var spaceButtons: [SpaceButton] = []
    private let toastView = Toast()
    private var urlHover = false
    private var actionsHeld = false
    private var urlTracking: NSTrackingArea?

    private var items: [SidebarItem] = []
    /// The node being renamed in place, if any.
    private var renaming: String?

    init(browser: BrowserWindow) {
        self.browser = browser
        super.init(frame: .zero)
        fill(Theme.bg)
        buildChrome()
        buildBody()
        buildFooter()
        reload()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - building

    private func iconButton(_ symbol: String, _ tooltip: String, _ action: Selector) -> NSButton {
        let button = NSButton()
        button.isBordered = false
        button.bezelStyle = .inline
        button.image = Icons.symbol(symbol)
        button.contentTintColor = Theme.textMid
        button.toolTip = tooltip
        button.target = self
        button.action = action
        return button
    }

    private func buildChrome() {
        back.configure(from: iconButton("chevron.left", "Back (⌘[)", #selector(goBack)))
        forward.configure(from: iconButton("chevron.right", "Forward (⌘])", #selector(goForward)))
        reloadButton.configure(from: iconButton("arrow.clockwise", "Reload (⌘R)", #selector(doReload)))
        [back, forward, reloadButton].forEach { addSubview($0) }

        urlbar.isBordered = false
        urlbar.title = ""
        urlbar.target = self
        urlbar.action = #selector(editAddress)
        urlbar.fill(Theme.tile, radius: Theme.radius)
        urlbar.layer?.borderWidth = 1
        urlbar.layer?.borderColor = Theme.hairline.cgColor
        urlbar.alignment = .left
        urlbar.font = Theme.rowFont
        urlbar.contentTintColor = Theme.textMid
        addSubview(urlbar)

        urlText.font = Theme.rowFont
        urlText.textColor = Theme.text
        urlText.lineBreakMode = .byTruncatingTail
        urlText.maximumNumberOfLines = 1
        urlText.cell?.truncatesLastVisibleLine = true
        addSubview(urlText)

        copyURL.configure(from: iconButton("square.on.square", "Copy URL (⇧⌘C)", #selector(copyAddress)))
        siteMenu.configure(from: iconButton("slider.horizontal.3", "Site Settings", #selector(showSiteMenu)))
        [copyURL, siteMenu].forEach { addSubview($0) }
        // They stay out of sight until the pointer is on the address bar.
        [copyURL, siteMenu].forEach { $0.alphaValue = 0 }
        copyURL.onRest = { [weak self] in self?.holdActions(false) }

        addSubview(extensionsRow)
        addSubview(favorites)
        favorites.onOpen = { [weak self] index in self?.browser.openFavorite(index) }
        favorites.onMenu = { [weak self] node, point in self?.nodeMenu(node, at: point) }
        favorites.onDrop = { [weak self] id, before in
            guard let self else { return }
            browser.moveNode(id, Target(zone: .favorites, beforeID: before))
        }
        favorites.onDropTab = { [weak self] uuid, before in
            guard let self, let tab = browser.all.first(where: { $0.id == uuid }) else { return }
            browser.pin(tab, Target(zone: .favorites, beforeID: before))
        }
    }

    private func buildBody() {
        spaceTitle.font = Theme.titleFont
        spaceTitle.textColor = Theme.textDim
        addSubview(spaceTitle)

        outline.dataSource = self
        outline.delegate = self
        outline.headerView = nil
        outline.backgroundColor = .clear
        outline.rowHeight = 30
        outline.indentationPerLevel = 14
        outline.selectionHighlightStyle = .none
        outline.style = .plain
        outline.autoresizesOutlineColumn = false
        outline.floatsGroupRows = false
        outline.target = self
        outline.action = #selector(rowClicked)
        outline.menu = NSMenu()
        outline.menu?.delegate = self
        outline.registerForDraggedTypes([dragType])
        outline.setDraggingSourceOperationMask(.move, forLocal: true)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column

        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        addSubview(scroll)
    }

    private func buildFooter() {
        addSubview(footer)
        add.configure(from: iconButton("plus", "New…", #selector(showAddMenu)))
        addSubview(add)

        addSubview(toastView)
    }

    // MARK: - layout

    override func layout() {
        super.layout()
        let gap = Theme.gap
        let width = bounds.width
        guard width > 0 else { return }
        let inner = width - gap * 2

        var y: CGFloat = 0
        // The toolbar doubles as the window's drag area, where the traffic
        // lights sit.
        let buttons: CGFloat = 28
        let row = (Theme.toolbarHeight - buttons) / 2
        reloadButton.frame = NSRect(x: width - gap - buttons, y: row, width: buttons, height: buttons)
        forward.frame = NSRect(x: reloadButton.frame.minX - buttons - 2, y: row, width: buttons, height: buttons)
        back.frame = NSRect(x: forward.frame.minX - buttons - 2, y: row, width: buttons, height: buttons)
        y = Theme.toolbarHeight

        urlbar.frame = NSRect(x: gap, y: y, width: inner, height: 34)
        let small: CGFloat = 22
        siteMenu.frame = NSRect(x: urlbar.frame.maxX - small - 6, y: y + 6, width: small, height: small)
        copyURL.frame = NSRect(x: siteMenu.frame.minX - small - 2, y: y + 6, width: small, height: small)
        // The address stops before the buttons rather than running under them.
        let reserved: CGFloat = siteMenu.isHidden ? 10 : (urlbar.frame.maxX - copyURL.frame.minX) + 6
        urlText.frame = NSRect(
            x: gap + 10, y: y + 9,
            width: max(0, inner - 10 - reserved), height: 17
        )
        y += 34 + gap

        let hasActions = !extensionsRow.subviews.isEmpty
        extensionsRow.frame = NSRect(x: gap, y: y, width: inner, height: hasActions ? 28 : 0)
        extensionsRow.isHidden = !hasActions
        if hasActions { y += 28 + 4 }

        let favoriteHeight = favorites.height(for: inner)
        favorites.frame = NSRect(x: gap, y: y, width: inner, height: favoriteHeight)
        y += favoriteHeight + (favoriteHeight > 0 ? gap : 0)

        spaceTitle.frame = NSRect(x: gap + 6, y: y, width: inner - 12, height: 14)
        y += 18

        let footerHeight: CGFloat = 36
        let bodyHeight = max(0, bounds.height - y - footerHeight - gap)
        scroll.frame = NSRect(x: gap / 2, y: y, width: width - gap, height: bodyHeight)
        y += bodyHeight

        footer.frame = NSRect(x: gap, y: bounds.height - footerHeight - gap / 2, width: inner, height: footerHeight)
        // Floats just above the footer, over the list rather than inside it.
        toastView.frame = NSRect(
            x: gap, y: footer.frame.minY - Toast.height - gap,
            width: inner, height: Toast.height
        )
        add.frame = NSRect(x: gap + inner - buttons, y: footer.frame.minY + (footerHeight - buttons) / 2, width: buttons, height: buttons)
        // The space buttons are made in reload(); here they're only placed.
        var spaceX: CGFloat = 0
        for button in spaceButtons {
            let itemWidth: CGFloat = button.isCurrent ? 24 : 18
            button.frame = NSRect(x: spaceX, y: 6, width: itemWidth, height: 24)
            spaceX += itemWidth + 4
        }
    }

    // MARK: - contents

    func reload() {
        let space = browser.space
        spaceTitle.stringValue = space.name.uppercased()

        // address bar
        let tab = browser.activeTab
        urlbar.title = ""
        urlText.stringValue = Address.pretty(tab?.url)
        urlText.textColor = tab == nil ? Theme.textDim : Theme.text
        back.isEnabled = tab?.canGoBack ?? false
        forward.isEnabled = tab?.canGoForward ?? false
        reloadButton.isEnabled = tab != nil
        copyURL.isHidden = tab == nil
        siteMenu.isHidden = tab == nil

        favorites.show(space.favorites, active: tab?.bookmarkID)
        rebuildExtensionButtons()
        rebuildSpaces()
        rebuildItems()
        needsLayout = true
    }

    private func rebuildItems() {
        let space = browser.space
        items = space.pinned.map { SidebarItem(.node($0)) }
        items.append(SidebarItem(.divider))
        items.append(SidebarItem(.newTab))
        items += browser.looseTabs(in: space).map { SidebarItem(.tab($0)) }
        outline.reloadData()
        applyExpansion(items)
    }

    /// Folders remember whether they were open, in the file.
    private func applyExpansion(_ list: [SidebarItem]) {
        for item in list {
            guard let node = item.node, node.isFolder else { continue }
            if node.open ?? true { outline.expandItem(item) } else { outline.collapseItem(item) }
            applyExpansion(children(of: item))
        }
    }

    private func children(of item: SidebarItem) -> [SidebarItem] {
        guard let node = item.node, node.isFolder else { return [] }
        return node.kids.map { SidebarItem(.node($0)) }
    }

    private func rebuildExtensionButtons() {
        extensionsRow.subviews.forEach { $0.removeFromSuperview() }
        let actions = Extensions.shared.actions(for: browser.activeTab)
        for (index, entry) in actions.enumerated() {
            let button = NSButton(frame: NSRect(x: CGFloat(index) * 30, y: 0, width: 26, height: 26))
            button.isBordered = false
            button.bezelStyle = .inline
            button.image = entry.action.icon(for: NSSize(width: 16, height: 16)) ?? Icons.letter(for: entry.action.label ?? "?")
            button.toolTip = entry.action.label
            button.target = self
            button.action = #selector(extensionHit(_:))
            button.tag = index
            extensionsRow.addSubview(button)
        }
    }

    @objc private func extensionHit(_ sender: NSButton) {
        let actions = Extensions.shared.actions(for: browser.activeTab)
        guard let entry = actions[safe: sender.tag] else { return }
        if entry.action.presentsPopup, let popup = entry.action.popupWebView {
            let controller = NSViewController()
            controller.view = popup
            popup.frame = NSRect(x: 0, y: 0, width: 360, height: 480)
            let popover = NSPopover()
            popover.contentViewController = controller
            popover.behavior = .transient
            popover.appearance = NSAppearance(named: .darkAqua)
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxX)
        } else {
            entry.context.performAction(for: browser.activeTab)
        }
    }

    // MARK: - swiping between spaces

    /// Finger travel so far in the gesture being made, and whether this
    /// gesture has already switched.
    private var swipeAcross: CGFloat = 0
    private var swipeSpent = false
    /// How far the fingers have to travel to switch.
    private let swipeThreshold: CGFloat = 80

    /// A two-finger sideways swipe anywhere over the sidebar switches to the
    /// next or previous space, the same as clicking its dot. Swiping past the
    /// first or last space does nothing.
    override func scrollWheel(with event: NSEvent) {
        let spaces = store.allSpaces
        guard abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY),
              spaces.count > 1, renaming == nil
        else { return super.scrollWheel(with: event) }

        // A trackpad keeps sending decaying momentum after the fingers lift.
        // That must not switch a second time.
        guard event.momentumPhase == [] else { return }
        switch event.phase {
        case .began, .mayBegin:
            swipeAcross = 0
            swipeSpent = false
        case .ended, .cancelled:
            swipeAcross = 0
            swipeSpent = false
            return
        default:
            break
        }
        guard !swipeSpent else { return }

        swipeAcross += event.scrollingDeltaX
        // Fingers to the left (content rightwards) means the next space.
        let step = swipeAcross < 0 ? 1 : -1
        guard let index = spaces.firstIndex(where: { $0.id == browser.space.id }) else { return }
        guard spaces.indices.contains(index + step) else {
            swipeAcross = 0 // a dead end: nothing in that direction
            return
        }
        guard abs(swipeAcross) > swipeThreshold else { return }
        swipeSpent = true
        swipeAcross = 0
        browser.switchSpace(spaces[index + step].id)
    }

    // MARK: - spaces

    private func rebuildSpaces() {
        footer.subviews.forEach { $0.removeFromSuperview() }
        spaceButtons = []
        let spaces = store.allSpaces
        let active = browser.space.id
        for space in spaces {
            let button = SpaceButton()
            button.isCurrent = space.id == active
            button.isIncognito = space.isIncognito
            button.letter = String(
                space.name.trimmingCharacters(in: .whitespaces).first
                    .map { String($0).uppercased() } ?? "?"
            )
            button.toolTip = space.name
            button.target = self
            button.action = #selector(spaceHit(_:))
            button.identifier = NSUserInterfaceItemIdentifier(space.id)
            footer.addSubview(button)
            spaceButtons.append(button)
        }
        needsLayout = true
    }

    @objc private func spaceHit(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        if NSApp.currentEvent?.type == .rightMouseUp { return spaceContextMenu(id, from: sender) }
        browser.switchSpace(id)
    }

    private func spaceContextMenu(_ id: String, from view: NSView) {
        guard let space = store.space(id) else { return }
        let menu = NSMenu()
        if space.isIncognito {
            menu.addItem(withTitle: "Close Incognito Space", action: #selector(closeIncognito), keyEquivalent: "").target = self
        } else {
            let rename = menu.addItem(withTitle: "Rename Space…", action: #selector(renameSpaceHit(_:)), keyEquivalent: "")
            rename.target = self
            rename.representedObject = id
            menu.addItem(.separator())
            let delete = menu.addItem(withTitle: "Delete Space…", action: #selector(deleteSpaceHit(_:)), keyEquivalent: "")
            delete.target = self
            delete.representedObject = id
            delete.isEnabled = store.data.spaces.count > 1
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.height), in: view)
    }

    // MARK: - actions

    @objc private func goBack() { browser.activeTab?.goBack() }
    @objc private func goForward() { browser.activeTab?.goForward() }
    @objc private func doReload() { browser.activeTab?.reload() }
    @objc private func editAddress() { browser.showCommandBar(newTab: false) }
    @objc private func closeIncognito() { browser.closeIncognito() }

    @objc private func copyAddress() {
        guard let url = browser.activeTab?.url else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
        // No toast: the button says so itself, right where the click was.
        holdActions(true)
        copyURL.flash()
    }

    @objc private func renameSpaceHit(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        beginRenameSpace(id)
    }

    @objc private func deleteSpaceHit(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        browser.deleteSpace(id)
    }

    @objc private func showAddMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "New Space", action: #selector(newSpace), keyEquivalent: "").target = self
        menu.addItem(withTitle: "New Incognito Space", action: #selector(newIncognito), keyEquivalent: "").target = self
        let folder = menu.addItem(withTitle: "New Folder", action: #selector(newFolder), keyEquivalent: "")
        folder.target = self
        folder.isEnabled = !browser.space.isIncognito
        menu.addItem(.separator())
        menu.addItem(withTitle: "New Tab", action: #selector(newTab), keyEquivalent: "").target = self
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: add.bounds.height), in: add)
    }

    @objc private func newSpace() { browser.newSpace() }
    @objc private func newIncognito() { browser.openIncognito() }
    @objc private func newFolder() { browser.newFolder(in: nil) }
    @objc private func newTab() { browser.showCommandBar(newTab: true) }

    @objc private func showSiteMenu() {
        guard let tab = browser.activeTab, let host = Address.host(of: tab.url) else { return }
        let menu = NSMenu()

        let blocking = store.isAdblockOff(host) ? "Off for \(host)" : "On"
        let adblock = menu.addItem(withTitle: "Ad Blocking: \(blocking)", action: #selector(toggleAdblock), keyEquivalent: "")
        adblock.target = self

        let dev = menu.addItem(
            withTitle: store.isDevSite(host) ? "Developer Mode: On" : "Developer Mode: Off",
            action: #selector(toggleDevMode), keyEquivalent: ""
        )
        dev.target = self

        menu.addItem(.separator())
        menu.addItem(withTitle: "Clear Cookies and Site Data", action: #selector(clearSiteData), keyEquivalent: "").target = self

        let permissions = Permissions.shared.list(spaceID: tab.spaceID, url: tab.url)
        if !permissions.isEmpty {
            menu.addItem(.separator())
            for permission in permissions {
                let item = menu.addItem(
                    withTitle: "\(permission.name): \(permission.allowed ? "Allowed" : "Blocked")",
                    action: nil, keyEquivalent: ""
                )
                item.isEnabled = false
            }
            menu.addItem(withTitle: "Reset Permissions", action: #selector(resetPermissions), keyEquivalent: "").target = self
        }
        holdActions(true)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: siteMenu.bounds.height), in: siteMenu)
        holdActions(false)
    }

    @objc private func toggleAdblock() {
        guard let host = Address.host(of: browser.activeTab?.url) else { return }
        store.toggleAdblock(host)
        Shield.shared.apply()
        browser.activeTab?.reload()
        reload()
    }

    @objc private func toggleDevMode() {
        guard let host = Address.host(of: browser.activeTab?.url) else { return }
        store.toggleDevSite(host)
        browser.layoutViews()
        reload()
    }

    @objc private func clearSiteData() {
        guard let tab = browser.activeTab, let host = Address.host(of: tab.url),
              let space = store.space(tab.spaceID) else { return }
        Task { @MainActor in
            await Profiles.clearSite(host, for: space)
            tab.reload()
            toast("Cleared data for \(host)")
        }
    }

    @objc private func resetPermissions() {
        guard let tab = browser.activeTab else { return }
        Permissions.shared.reset(spaceID: tab.spaceID, url: tab.url)
        reload()
    }

    // MARK: - rows

    @objc private func rowClicked() {
        let row = outline.clickedRow
        guard row >= 0, let item = outline.item(atRow: row) as? SidebarItem else { return }
        switch item.kind {
        case .node(let node):
            if node.isFolder {
                browser.toggleFolder(node.id)
            } else {
                browser.openBookmark(node.id)
            }
        case .tab(let tab):
            browser.activate(tab)
        case .newTab:
            browser.showCommandBar(newTab: true)
        case .divider:
            break
        }
    }

    // MARK: - renaming

    /// Renames in place: the row's own label becomes a text field.
    func beginRename(_ id: String) {
        guard store.node(id) != nil else { return }
        renaming = id
        reload()
        // The row has to exist before it can be typed in, and reload() only
        // just asked for one.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let id = self.renaming else { return }
                guard let row = (0..<self.outline.numberOfRows).first(where: {
                    (self.outline.item(atRow: $0) as? SidebarItem)?.node?.id == id
                }) else {
                    self.renaming = nil
                    return
                }
                self.outline.scrollRowToVisible(row)
                (self.outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? Row)?
                    .beginEditing(id, delegate: self)
            }
        }
    }

    func beginRenameSpace(_ id: String) {
        guard let space = store.space(id) else { return }
        Task { @MainActor in
            guard let name = await Dialogs.prompt(
                "Space name", defaultText: space.name, host: nil, window: window
            ) else { return }
            browser.renameSpace(id, to: name)
        }
    }

    // MARK: - toast

    func toast(_ text: String) {
        toastView.show(text)
    }

    // MARK: - the address bar's buttons

    /// Copy and Site keep out of the way until the pointer reaches the
    /// address bar, which is what the Electron build did with
    /// `.urlbar:hover .url-actions`. They are held open while the site menu
    /// is down or the copy checkmark is up, so neither vanishes mid-gesture.
    private func refreshActions(animated: Bool = true) {
        let shown: CGFloat = (urlHover || actionsHeld) ? 1 : 0
        guard animated else {
            copyURL.alphaValue = shown
            siteMenu.alphaValue = shown
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            copyURL.animator().alphaValue = shown
            siteMenu.animator().alphaValue = shown
        }
    }

    func holdActions(_ held: Bool) {
        actionsHeld = held
        refreshActions()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let urlTracking { removeTrackingArea(urlTracking) }
        let area = NSTrackingArea(
            rect: urlbar.frame,
            options: [.mouseEnteredAndExited, .activeInKeyWindow],
            owner: self
        )
        addTrackingArea(area)
        urlTracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        urlHover = true
        refreshActions()
    }

    override func mouseExited(with event: NSEvent) {
        urlHover = false
        refreshActions()
    }

    // MARK: - context menus

    private func nodeMenu(_ node: Node, at point: NSPoint) {
        let menu = buildNodeMenu(node)
        menu.popUp(positioning: nil, at: point, in: self)
    }

    private func buildNodeMenu(_ node: Node) -> NSMenu {
        let menu = NSMenu()
        func item(_ title: String, _ action: Selector, _ object: Any? = nil, enabled: Bool = true) {
            let made = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            made.target = self
            made.representedObject = object ?? node.id
            made.isEnabled = enabled
        }

        if node.isFolder {
            item("New Folder Inside", #selector(menuNewFolderInside))
            item("Pin Current Tab Here", #selector(menuPinHere), enabled: browser.activeTab != nil)
            item("Rename…", #selector(menuRename))
            menu.addItem(.separator())
            item("Delete Folder", #selector(menuDelete))
        } else {
            item("Open", #selector(menuOpen))
            if !store.isFavorite(node.id, in: browser.space) { item("Rename…", #selector(menuRename)) }
            item("Copy Link", #selector(menuCopyLink))
            menu.addItem(.separator())
            if store.isFavorite(node.id, in: browser.space) {
                item("Move to Pinned", #selector(menuToPinned))
            } else {
                item("Add to Favorites", #selector(menuToFavorites))
            }
            if browser.tab(for: node.id) != nil { item("Close Tab", #selector(menuCloseBookmarkTab)) }
            menu.addItem(.separator())
            item("Delete", #selector(menuDelete))
        }
        return menu
    }

    @objc private func menuOpen(_ sender: NSMenuItem) { ifID(sender) { browser.openBookmark($0) } }
    @objc private func menuRename(_ sender: NSMenuItem) { ifID(sender) { beginRename($0) } }
    @objc private func menuDelete(_ sender: NSMenuItem) { ifID(sender) { browser.deleteNode($0) } }
    @objc private func menuNewFolderInside(_ sender: NSMenuItem) { ifID(sender) { browser.newFolder(in: $0) } }
    @objc private func menuToPinned(_ sender: NSMenuItem) { ifID(sender) { browser.moveNode($0, Target(zone: .pinned)) } }
    @objc private func menuToFavorites(_ sender: NSMenuItem) { ifID(sender) { browser.moveNode($0, Target(zone: .favorites)) } }

    @objc private func menuPinHere(_ sender: NSMenuItem) {
        ifID(sender) { browser.pinActive(Target(zone: .pinned, parentID: $0)) }
    }

    @objc private func menuCopyLink(_ sender: NSMenuItem) {
        ifID(sender) { id in
            guard let url = store.node(id)?.url else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url, forType: .string)
            toast("Copied link")
        }
    }

    @objc private func menuCloseBookmarkTab(_ sender: NSMenuItem) {
        ifID(sender) { id in
            guard let tab = browser.tab(for: id) else { return }
            browser.close(tab)
        }
    }

    private func ifID(_ sender: NSMenuItem, _ body: (String) -> Void) {
        guard let id = sender.representedObject as? String else { return }
        body(id)
    }

    @objc private func tabMenuPin(_ sender: NSMenuItem) { ifTab(sender) { browser.pin($0, Target(zone: .pinned)) } }
    @objc private func tabMenuFavorite(_ sender: NSMenuItem) { ifTab(sender) { browser.pin($0, Target(zone: .favorites)) } }
    @objc private func tabMenuClose(_ sender: NSMenuItem) { ifTab(sender) { browser.close($0) } }
    @objc private func tabMenuSplit(_ sender: NSMenuItem) {
        ifTab(sender) { tab in
            tab.wake()
            _ = browser.stage.add(tab)
            browser.activate(tab)
        }
    }

    @objc private func tabMenuCopyLink(_ sender: NSMenuItem) {
        ifTab(sender) { tab in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(tab.url, forType: .string)
            toast("Copied link")
        }
    }

    private func ifTab(_ sender: NSMenuItem, _ body: (Tab) -> Void) {
        guard let tab = sender.representedObject as? Tab else { return }
        body(tab)
    }
}

// MARK: - the tree

extension Sidebar: NSTextFieldDelegate {
    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField,
              let id = field.identifier?.rawValue else { return }
        let typed = field.stringValue
        renaming = nil
        (field.superview as? Row)?.endEditing()
        // An empty name keeps the old one, as the dialog did.
        if !typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            browser.rename(id, to: typed)
        } else {
            reload()
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        renaming = nil
        (control as? NSTextField)?.identifier = nil
        window?.makeFirstResponder(outline)
        reload()
        return true
    }
}

extension Sidebar: NSOutlineViewDataSource {
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let item = item as? SidebarItem else { return items.count }
        return children(of: item).count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let item = item as? SidebarItem else { return items[index] }
        return children(of: item)[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let item = item as? SidebarItem, let node = item.node else { return false }
        return node.isFolder
    }

    // MARK: dragging

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let item = item as? SidebarItem, let id = item.dragID else { return nil }
        let entry = NSPasteboardItem()
        entry.setString(id, forType: dragType)
        return entry
    }

    func outlineView(
        _ outlineView: NSOutlineView,
        validateDrop info: NSDraggingInfo,
        proposedItem item: Any?,
        proposedChildIndex index: Int
    ) -> NSDragOperation {
        guard info.draggingPasteboard.string(forType: dragType) != nil else { return [] }
        // Onto a folder, or between rows. Never onto a bookmark or a tab.
        if let target = item as? SidebarItem {
            guard let node = target.node, node.isFolder else { return [] }
            return .move
        }
        return .move
    }

    func outlineView(
        _ outlineView: NSOutlineView,
        acceptDrop info: NSDraggingInfo,
        item: Any?,
        childIndex index: Int
    ) -> Bool {
        guard let dragged = info.draggingPasteboard.string(forType: dragType) else { return false }
        let parent = (item as? SidebarItem)?.node
        let siblings: [SidebarItem]
        if let parentItem = item as? SidebarItem {
            siblings = children(of: parentItem)
        } else {
            siblings = items
        }
        let before = index >= 0 ? siblings[safe: index] : nil

        if dragged.hasPrefix("node:") {
            let id = String(dragged.dropFirst("node:".count))
            // Dropped below the divider: it stops being a bookmark.
            if parent == nil, let position = index >= 0 ? index : nil,
               position > (items.firstIndex { if case .divider = $0.kind { return true }; return false } ?? .max) {
                browser.unpin(id, before: before?.tab?.id)
                return true
            }
            browser.moveNode(id, Target(
                zone: .pinned,
                parentID: parent?.id,
                beforeID: before?.node?.id
            ))
            return true
        }

        if dragged.hasPrefix("tab:"), let uuid = UUID(uuidString: String(dragged.dropFirst("tab:".count))) {
            guard let tab = browser.looseTabs(in: browser.space).first(where: { $0.id == uuid })
                ?? browser.tabs(in: browser.space).first(where: { $0.id == uuid }) else { return false }
            // Dropped into the pinned area: it becomes a bookmark.
            let intoPinned = parent != nil || (index >= 0 && index <= (items.firstIndex {
                if case .divider = $0.kind { return true }; return false
            } ?? 0))
            if intoPinned {
                browser.pin(tab, Target(zone: .pinned, parentID: parent?.id, beforeID: before?.node?.id))
            } else {
                browser.moveTab(tab.id, before: before?.tab?.id)
            }
            return true
        }
        return false
    }
}

extension Sidebar: NSOutlineViewDelegate {
    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? SidebarItem else { return nil }

        switch item.kind {
        case .divider:
            let view = FlippedView()
            let line = FlippedView(frame: NSRect(x: 6, y: 14, width: max(0, outlineView.bounds.width - 12), height: 1))
            line.fill(Theme.line)
            line.autoresizingMask = [.width]
            view.addSubview(line)
            return view

        case .newTab:
            let row = Row()
            row.icon.image = Icons.symbol("plus", size: 12)
            row.icon.contentTintColor = Theme.textDim
            row.label.stringValue = "New Tab"
            row.label.textColor = Theme.textDim
            return row

        case .node(let node):
            let row = Row()
            row.label.stringValue = node.label
            if node.isFolder {
                row.icon.image = Icons.symbol((node.open ?? true) ? "folder" : "folder.fill", size: 13)
                row.icon.contentTintColor = Theme.textMid
            } else {
                setSiteIcon(row, url: node.favicon, title: node.label)
                let open = browser.tab(for: node.id)
                row.show(loading: open?.loading ?? false)
                if open != nil { row.label.textColor = Theme.text } else { row.label.textColor = Theme.textMid }
                if browser.activeTab?.bookmarkID == node.id { row.fill(Theme.activeRow, radius: 6) }
            }
            return row

        case .tab(let tab):
            let row = Row()
            row.label.stringValue = tab.displayTitle
            setSiteIcon(row, url: tab.favicon, title: tab.displayTitle)
            row.show(loading: tab.loading)
            row.label.textColor = tab.isAsleep ? Theme.textDim : Theme.text
            if browser.activeTab === tab { row.fill(Theme.activeRow, radius: 6) }
            row.addTrailing("xmark", tooltip: "Close Tab (⌘W)")
            row.onTrailing = { [weak self] in self?.browser.close(tab) }
            return row
        }
    }

    private func setSiteIcon(_ row: Row, url: String?, title: String) {
        row.icon.image = Favicons.shared.icon(url) { [weak row] image in
            row?.icon.image = image
        } ?? Icons.letter(for: title)
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        guard let item = item as? SidebarItem else { return false }
        if case .divider = item.kind { return false }
        return true
    }

    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        guard let item = item as? SidebarItem else { return 30 }
        if case .divider = item.kind { return 20 }
        return 30
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard let item = notification.userInfo?["NSObject"] as? SidebarItem,
              let node = item.node, node.open != true else { return }
        node.open = true
        store.save()
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard let item = notification.userInfo?["NSObject"] as? SidebarItem,
              let node = item.node, node.open != false else { return }
        node.open = false
        store.save()
    }
}

extension Sidebar: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = outline.clickedRow
        guard row >= 0, let item = outline.item(atRow: row) as? SidebarItem else {
            let folder = menu.addItem(withTitle: "New Folder", action: #selector(newFolder), keyEquivalent: "")
            folder.target = self
            folder.isEnabled = !browser.space.isIncognito
            return
        }
        switch item.kind {
        case .node(let node):
            buildNodeMenu(node).items.forEach { entry in
                menu.addItem(entry.copy() as! NSMenuItem)
            }
        case .tab(let tab):
            let pinnable = store.space(tab.spaceID)?.isIncognito != true
            if pinnable {
                add(menu, "Add to Favorites", #selector(tabMenuFavorite), tab)
                add(menu, "Pin Tab", #selector(tabMenuPin), tab)
            }
            add(menu, "Open Beside This Page", #selector(tabMenuSplit), tab)
            add(menu, "Copy Link", #selector(tabMenuCopyLink), tab)
            menu.addItem(.separator())
            add(menu, "Close Tab", #selector(tabMenuClose), tab)
        default:
            break
        }
    }

    private func add(_ menu: NSMenu, _ title: String, _ action: Selector, _ object: Any?) {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = object
    }
}

// MARK: - the favorites grid

@MainActor
final class FavoritesGrid: FlippedView {
    static let dragType = NSPasteboard.PasteboardType("app.myarc.sidebar.item")

    var onOpen: ((Int) -> Void)?
    var onMenu: ((Node, NSPoint) -> Void)?
    /// A bookmark dropped here: move it in before `beforeID`, or to the end.
    var onDrop: ((_ nodeID: String, _ beforeID: String?) -> Void)?
    /// A tab dropped here becomes a favorite.
    var onDropTab: ((_ tabID: UUID, _ beforeID: String?) -> Void)?

    private var nodes: [Node] = []
    private var activeID: String?
    /// Tiles are 110pt wide given the room, but never so wide that fewer
    /// than two fit a row: at the narrowest sidebar they shrink to a half
    /// instead of a third. This is what the Electron build's CSS said with
    /// `minmax(min(110px, calc((100% - gap) / 2)), 1fr)`.
    private let tileHeight: CGFloat = 48
    private let preferredTile: CGFloat = 110
    private let spacing: CGFloat = 8

    /// How the tiles fall for a given width.
    private func geometry(for width: CGFloat) -> (columns: Int, tileWidth: CGFloat) {
        let smallest = min(preferredTile, (width - spacing) / 2)
        guard smallest > 0 else { return (1, max(0, width)) }
        let columns = max(1, Int((width + spacing) / (smallest + spacing)))
        let tileWidth = (width - spacing * CGFloat(columns - 1)) / CGFloat(columns)
        return (columns, tileWidth)
    }
    /// Where the tile would land, while something is being dragged over.
    private var insertion: Int?

    /// Set when the tiles have to be made again, rather than just moved.
    private var stale = true
    private var builtWidth: CGFloat = -1

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([FavoritesGrid.dragType])
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ nodes: [Node], active: String?) {
        self.nodes = nodes
        self.activeID = active
        stale = true
        needsLayout = true
    }

    func height(for width: CGFloat) -> CGFloat {
        guard !nodes.isEmpty, width > 0 else { return 0 }
        let columns = geometry(for: width).columns
        let rows = (nodes.count + columns - 1) / columns
        return CGFloat(rows) * tileHeight + CGFloat(max(0, rows - 1)) * spacing
    }

    private func rebuild() {
        subviews.forEach { $0.removeFromSuperview() }
        guard bounds.width > 0 else { return }
        let (columns, tileWidth) = geometry(for: bounds.width)
        for (index, node) in nodes.enumerated() {
            let row = index / columns
            let column = index % columns
            let frame = NSRect(
                x: CGFloat(column) * (tileWidth + spacing),
                y: CGFloat(row) * (tileHeight + spacing),
                width: tileWidth, height: tileHeight
            )
            let button = FavoriteTile(frame: frame)
            button.node = node
            button.onDragOut = { [weak self] tile in self?.beginDrag(tile) }
            button.isActive = node.id == activeID
            button.tag = index
            button.target = self
            button.action = #selector(hit(_:))
            button.onMenu = { [weak self] point in
                self?.onMenu?(node, self?.convert(point, from: button) ?? point)
            }
            addSubview(button)
        }
    }

    override func layout() {
        super.layout()
        // Rebuilding changes the subviews, which asks for another layout
        // pass: only do it when something actually changed, or this spins.
        guard stale || builtWidth != bounds.width else { return }
        stale = false
        builtWidth = bounds.width
        rebuild()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let insertion else { return }
        let (columns, tileWidth) = geometry(for: bounds.width)
        let row = insertion / columns
        let column = insertion % columns
        let x = CGFloat(column) * (tileWidth + spacing) - spacing / 2
        let y = CGFloat(row) * (tileHeight + spacing)
        Theme.accentRing.setFill()
        NSBezierPath(
            roundedRect: NSRect(x: max(0, x), y: y, width: 2, height: tileHeight),
            xRadius: 1, yRadius: 1
        ).fill()
    }

    /// The slot a point falls nearest: the gap before a tile, so dropping
    /// between two is unambiguous.
    private func slot(at point: NSPoint) -> Int {
        let (columns, tileWidth) = geometry(for: bounds.width)
        let row = max(0, Int(point.y / (tileHeight + spacing)))
        let acrossExact = (point.x + spacing / 2) / (tileWidth + spacing)
        let column = max(0, min(columns, Int(acrossExact.rounded())))
        return min(nodes.count, row * columns + column)
    }

    // MARK: - taking a drop

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        update(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        update(sender)
    }

    private func update(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard let dragged = sender.draggingPasteboard.string(forType: FavoritesGrid.dragType),
              !dragged.hasPrefix("folder:") // a folder is not a favorite
        else { return [] }
        insertion = slot(at: convert(sender.draggingLocation, from: nil))
        needsDisplay = true
        return .move
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        insertion = nil
        needsDisplay = true
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        defer {
            insertion = nil
            needsDisplay = true
        }
        guard let dragged = sender.draggingPasteboard.string(forType: FavoritesGrid.dragType) else { return false }
        let at = slot(at: convert(sender.draggingLocation, from: nil))

        if dragged.hasPrefix("node:") {
            let id = String(dragged.dropFirst("node:".count))
            // Dropping a tile on its own place, or just after it, is no move.
            var before = nodes[safe: at]?.id
            if let from = nodes.firstIndex(where: { $0.id == id }) {
                if at == from || at == from + 1 { return false }
                // Taking it out shifts everything after it back by one, so
                // the tile to land before is the one now at that index.
                if at > from { before = nodes[safe: at]?.id }
            }
            onDrop?(id, before)
            return true
        }
        if dragged.hasPrefix("tab:"), let uuid = UUID(uuidString: String(dragged.dropFirst("tab:".count))) {
            onDropTab?(uuid, nodes[safe: at]?.id)
            return true
        }
        return false
    }

    @objc private func hit(_ sender: NSButton) {
        onOpen?(sender.tag)
    }

    /// Lifts a tile off the grid, with the tile itself as the picture.
    private func beginDrag(_ tile: FavoriteTile) {
        guard let node = tile.node, let event = NSApp.currentEvent else { return }
        let entry = NSPasteboardItem()
        entry.setString("node:" + node.id, forType: FavoritesGrid.dragType)
        let item = NSDraggingItem(pasteboardWriter: entry)
        item.setDraggingFrame(tile.frame, contents: tile.picture())
        beginDraggingSession(with: [item], event: event, source: self)
    }
}

extension FavoritesGrid: NSDraggingSource {
    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }
}

@MainActor
final class FavoriteTile: NSButton {
    var node: Node? { didSet { refresh() } }
    var isActive = false { didSet { refresh() } }
    var onMenu: ((NSPoint) -> Void)?
    var onDragOut: ((FavoriteTile) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        bezelStyle = .inline
        imagePosition = .imageOnly
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
    }

    required init?(coder: NSCoder) { fatalError() }

    private func refresh() {
        guard let node else { return }
        layer?.backgroundColor = (isActive ? Theme.tileHover : Theme.tile).cgColor
        toolTip = node.label
        let fallback = Icons.letter(for: node.label.isEmpty ? (node.url ?? "?") : node.label, size: 24)
        image = Favicons.shared.icon(node.favicon) { [weak self] found in
            found.size = NSSize(width: 24, height: 24)
            self?.image = found
        } ?? fallback
        image?.size = NSSize(width: 24, height: 24)
    }

    override func rightMouseDown(with event: NSEvent) {
        onMenu?(convert(event.locationInWindow, from: nil))
    }

    /// A press that travels turns into a drag; one that doesn't is a click,
    /// which NSButton handles as usual.
    override func mouseDown(with event: NSEvent) {
        let start = event.locationInWindow
        var dragging = false
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp { break }
            let moved = hypot(next.locationInWindow.x - start.x, next.locationInWindow.y - start.y)
            if moved > 4 {
                dragging = true
                break
            }
        }
        if dragging {
            onDragOut?(self)
        } else {
            // Replay the click the ordinary way.
            super.mouseDown(with: event)
        }
    }

    /// What the pointer carries while dragging: a picture of the tile.
    func picture() -> NSImage {
        let image = NSImage(size: bounds.size)
        image.lockFocus()
        if let context = NSGraphicsContext.current?.cgContext { layer?.render(in: context) }
        image.unlockFocus()
        return image
    }
}

// MARK: - a small convenience

extension NSButton {
    /// Copies the look set up by the factory, since NSButton can't be
    /// returned into an existing instance.
    func configure(from other: NSButton) {
        isBordered = other.isBordered
        bezelStyle = other.bezelStyle
        image = other.image
        contentTintColor = other.contentTintColor
        toolTip = other.toolTip
        target = other.target
        action = other.action
        imagePosition = .imageOnly
    }
}

// MARK: - small pieces

/// A label that lets clicks through to whatever is behind it, so the address
/// can sit on top of the button that opens the address editor.
final class PassthroughLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The sidebar list scrolls up and down only. A sideways swipe is the
/// sidebar's to handle, so hand those events on rather than eating them.
final class VerticalScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) {
            nextResponder?.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}

/// One space in the footer row, Arc-style: the space you are in shows its
/// first letter in a rounded tile, the others are quiet dots that brighten
/// under the pointer.
@MainActor
final class SpaceButton: NSButton {
    var letter = "?"
    var isCurrent = false
    var isIncognito = false
    private var hovering = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        title = ""
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow],
            owner: self
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isCurrent else { return drawDot() }
        let tile = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 7, yRadius: 7)
        Theme.tileHover.setFill()
        tile.fill()
        Theme.hairline.setStroke()
        tile.lineWidth = 1
        tile.stroke()
        if isIncognito {
            let size: CGFloat = 15
            let box = NSRect(
                x: bounds.midX - size / 2, y: bounds.midY - size / 2,
                width: size, height: size
            )
            let glyph = NSImage(systemSymbolName: "eyeglasses", accessibilityDescription: nil)?
                .withSymbolConfiguration(
                    NSImage.SymbolConfiguration(pointSize: size, weight: .medium)
                        .applying(NSImage.SymbolConfiguration(paletteColors: [Theme.text]))
                )
            glyph?.draw(in: box)
            return
        }
        let text = letter as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .bold),
            .foregroundColor: Theme.text,
        ]
        let size = text.size(withAttributes: attributes)
        text.draw(
            at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2),
            withAttributes: attributes
        )
    }

    /// Not the current space: a 5pt dot, hollow when the space is incognito.
    private func drawDot() {
        let side: CGFloat = 5
        let box = NSRect(
            x: bounds.midX - side / 2, y: bounds.midY - side / 2,
            width: side, height: side
        )
        let dot = NSBezierPath(ovalIn: box)
        let strength: CGFloat = hovering ? 0.5 : 0.22
        if isIncognito {
            NSColor(white: 1, alpha: strength).setStroke()
            dot.lineWidth = 1.2
            dot.stroke()
        } else {
            NSColor(white: 1, alpha: strength).setFill()
            dot.fill()
        }
    }
}

/// An outline view that draws no disclosure triangles.
///
/// Clicking a folder already opens and shuts it, and the icon already says
/// which way it is, so AppKit's triangle is a second control for the same
/// thing — and on a sidebar that is often 200 points wide it eats the left
/// edge before any title starts.
///
/// Hiding it is the sanctioned move: NSOutlineView.h documents
/// `frameOfOutlineCellAtRow:` as a subclass override point, and says an
/// empty rect means no outline cell is drawn for that row.
///
/// The delegate's `shouldShowOutlineCellForItem:` reaches the same place —
/// per the same header, returning NO is defined as making
/// `frameOfOutlineCellAtRow:` return NSZeroRect — but it also stops the row
/// being collapsed from the keyboard. Overriding here keeps the arrow keys.
///
/// Hiding the triangle does not hand back the space it was holding:
/// measured at `indentationPerLevel` 14, a top-level row's cell starts at
/// x=26 whether the triangle is drawn or not, and a dead gutter is the
/// whole thing we are trying to be rid of. Reclaiming it means placing the
/// cell. `frameOfCell(atColumn:row:)` is public but, unlike the method
/// above, is not documented as an override point, so it is overridden
/// conservatively: it only ever moves a cell left, and anything AppKit
/// declines to place — it returns NSZeroRect for an out-of-range row — is
/// handed back untouched. If a future AppKit stops asking, the gutter
/// comes back; nothing breaks.
final class PlainOutlineView: NSOutlineView {
    override func frameOfOutlineCell(atRow row: Int) -> NSRect { .zero }

    override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
        let frame = super.frameOfCell(atColumn: column, row: row)
        let depth = level(forRow: row)
        guard frame != .zero, depth >= 0 else { return frame }
        let wanted = CGFloat(depth) * indentationPerLevel
        guard wanted < frame.origin.x else { return frame }
        return NSRect(
            x: wanted, y: frame.origin.y,
            width: frame.width + frame.origin.x - wanted, height: frame.height
        )
    }
}

/// The copy-URL button, which says it worked by becoming a checkmark.
///
/// Copying used to raise the toast at the foot of the sidebar, which is a
/// long way from the button you just clicked — far enough that it reads as
/// unrelated, so you cannot tell whether the copy took. The Electron build
/// answered at the button instead and kept the toast for the menu command,
/// and this is that: the link icon becomes a checkmark that pops in and
/// draws itself, holds, then goes back.
@MainActor
final class CopyButton: NSButton {
    private let check = CAShapeLayer()
    private var resting: NSImage?
    private var timer: Timer?

    /// How long the checkmark stays before the link icon comes back.
    private let hold: TimeInterval = 1.4

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.cornerCurve = .continuous
        check.fillColor = nil
        check.strokeColor = Theme.accent.cgColor
        check.lineWidth = 2
        check.lineCap = .round
        check.lineJoin = .round
        check.strokeEnd = 0
        check.isHidden = true
        layer?.addSublayer(check)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        // Drawn at the layer's own size so the pop turns about its middle.
        check.frame = bounds
        check.path = Self.tick(in: bounds)
    }

    /// A checkmark across the button, in layer coordinates, which run up.
    private static func tick(in box: NSRect) -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: box.width * 0.28, y: box.height * 0.52))
        path.addLine(to: CGPoint(x: box.width * 0.44, y: box.height * 0.34))
        path.addLine(to: CGPoint(x: box.width * 0.73, y: box.height * 0.68))
        return path
    }

    /// Show the checkmark. Clicking again restarts it rather than stacking.
    func flash() {
        timer?.invalidate()
        if resting == nil { resting = image }
        image = nil
        fill(Theme.accentSoft, radius: 5)

        check.removeAllAnimations()
        check.isHidden = false
        check.strokeEnd = 1

        // The stroke drawing itself in — stroke-dashoffset, in AppKit terms.
        let draw = CABasicAnimation(keyPath: "strokeEnd")
        draw.fromValue = 0
        draw.toValue = 1
        draw.duration = 0.28
        draw.beginTime = CACurrentMediaTime() + 0.06
        draw.fillMode = .backwards
        draw.timingFunction = CAMediaTimingFunction(name: .easeOut)
        check.add(draw, forKey: "draw")

        // The pop, overshooting the way the CSS spring did.
        let spring = CAMediaTimingFunction(controlPoints: 0.3, 1.6, 0.5, 1)
        for (key, from, to) in [
            ("transform.scale", 0.4, 1.0),
            ("transform.rotation.z", -20 * Double.pi / 180, 0),
            ("opacity", 0.0, 1.0),
        ] {
            let pop = CABasicAnimation(keyPath: key)
            pop.fromValue = from
            pop.toValue = to
            pop.duration = 0.32
            pop.timingFunction = spring
            check.add(pop, forKey: key)
        }

        timer = Timer.scheduledTimer(withTimeInterval: hold, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.rest() }
        }
    }

    /// Told when the checkmark has gone, so the sidebar can stop holding
    /// the address bar's buttons open.
    var onRest: (() -> Void)?

    private func rest() {
        timer?.invalidate()
        timer = nil
        onRest?()
        check.removeAllAnimations()
        check.isHidden = true
        check.strokeEnd = 0
        image = resting
        contentTintColor = Theme.textMid
        layer?.backgroundColor = NSColor.clear.cgColor
    }
}

/// The message at the foot of the sidebar — "Copied URL" and the like.
///
/// It floats over the list instead of taking a slice out of it. The first
/// Swift version shortened the scroll view to make room, so every row in the
/// sidebar jumped down and back whenever a message came and went.
///
/// Its shape is the Electron build's: a checkmark in the accent colour, the
/// text beside it, a hairline ring and a shadow to lift it off the list. The
/// text is left of centre next to its icon, which is what it was before —
/// what looked wrong was the flat centred label sitting high in a box too
/// tall for it, because AppKit draws a label's text at the top of its frame.
@MainActor
final class Toast: NSView {
    static let height: CGFloat = 36

    private let check = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var timer: Timer?

    /// How long a message stays up.
    private let hold: TimeInterval = 1.6

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = Theme.toastBack.cgColor
        layer?.cornerRadius = Theme.radius
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        layer?.borderColor = Theme.accentRing.cgColor
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.7
        layer?.shadowRadius = 12
        layer?.shadowOffset = CGSize(width: 0, height: -8)
        isHidden = true
        alphaValue = 0

        check.image = Icons.symbol("checkmark", size: 12, weight: .semibold)
        check.contentTintColor = Theme.accent
        check.imageScaling = .scaleProportionallyDown
        addSubview(check)

        label.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        label.textColor = Theme.text
        label.lineBreakMode = .byTruncatingTail
        label.cell?.truncatesLastVisibleLine = true
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let inset: CGFloat = 12
        let glyph: CGFloat = 14
        check.frame = NSRect(
            x: inset, y: (bounds.height - glyph) / 2, width: glyph, height: glyph
        )
        // Given exactly one line's height and centred in the row, so the text
        // sits on the middle instead of riding the top of an oversized box.
        let line = ceil(label.font?.boundingRectForFont.height ?? 15)
        let textX = inset + glyph + 8
        label.frame = NSRect(
            x: textX, y: (bounds.height - line) / 2,
            width: max(0, bounds.width - textX - inset), height: line
        )
    }

    func show(_ text: String) {
        label.stringValue = text
        timer?.invalidate()
        isHidden = false
        needsLayout = true

        // Fades in and rises the last few points, as the Electron one did.
        layer?.removeAnimation(forKey: "rise")
        let rise = CABasicAnimation(keyPath: "transform.translation.y")
        rise.fromValue = -6
        rise.toValue = 0
        rise.duration = 0.18
        rise.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer?.add(rise, forKey: "rise")

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            animator().alphaValue = 1
        }

        timer = Timer.scheduledTimer(withTimeInterval: hold, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        }
    }

    private func dismiss() {
        timer?.invalidate()
        timer = nil
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            animator().alphaValue = 0
        } completionHandler: {
            MainActor.assumeIsolated { [weak self] in self?.isHidden = true }
        }
    }
}
