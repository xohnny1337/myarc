import AppKit

// ⌘T and ⌘L: one field over the page. Type to search open tabs, bookmarks
// and history, or enter an address.

@MainActor
final class CommandBar: FlippedView {
    struct Item {
        enum Kind { case tab, bookmark, history }
        var kind: Kind
        var tabID: UUID?
        var bookmarkID: String?
        var title: String
        var url: String
        var favicon: String?
        var path: String?
    }

    private unowned let browser: BrowserWindow
    let field = NSTextField()
    private let panel = FlippedView()
    private let table = NSTableView()
    private let scroll = NSScrollView()

    private var all: [Item] = []
    private var shown: [Item] = []
    private var editing = false
    /// Set when the result should open beside the current page, not over it.
    var intoNewPane = false

    private let maxShown = 12
    private let rowHeight: CGFloat = 36

    init(browser: BrowserWindow) {
        self.browser = browser
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor

        panel.fill(Theme.raised, radius: 12)
        panel.layer?.borderWidth = 1
        panel.layer?.borderColor = Theme.hairline.cgColor
        panel.layer?.shadowOpacity = 0.5
        panel.layer?.shadowRadius = 30
        panel.layer?.shadowOffset = CGSize(width: 0, height: -10)
        addSubview(panel)

        field.font = NSFont.systemFont(ofSize: 18)
        field.textColor = Theme.text
        field.backgroundColor = .clear
        field.isBordered = false
        field.focusRingType = .none
        field.placeholderString = "Search or enter an address"
        field.delegate = self
        field.target = self
        field.action = #selector(commit)
        panel.addSubview(field)

        table.headerView = nil
        table.backgroundColor = .clear
        table.rowHeight = rowHeight
        table.selectionHighlightStyle = .regular
        table.style = .plain
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(commit)
        table.action = #selector(rowClicked)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        table.addTableColumn(column)

        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        panel.addSubview(scroll)
    }

    required init?(coder: NSCoder) { fatalError() }

    func present(editing url: String?, items: [Item]) {
        self.all = items
        self.editing = url != nil
        field.stringValue = url ?? ""
        filter()
        if editing { field.selectText(nil) }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let width = min(640, max(360, bounds.width - 160))
        let listHeight = CGFloat(shown.count) * rowHeight
        let height = 58 + (shown.isEmpty ? 0 : listHeight + 8)
        panel.frame = NSRect(
            x: (bounds.width - width) / 2,
            y: max(60, bounds.height * 0.18),
            width: width, height: height
        )
        field.frame = NSRect(x: 18, y: 16, width: width - 36, height: 26)
        scroll.frame = NSRect(x: 8, y: 54, width: width - 16, height: shown.isEmpty ? 0 : listHeight)
        scroll.isHidden = shown.isEmpty
    }

    // MARK: - filtering

    private func filter() {
        let query = field.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        if query.isEmpty {
            shown = Array(all.prefix(maxShown))
        } else {
            shown = all
                .compactMap { item -> (Item, Int)? in
                    guard let score = Self.score(item, query) else { return nil }
                    return (item, score)
                }
                .sorted { $0.1 > $1.1 }
                .prefix(maxShown)
                .map(\.0)
        }
        table.reloadData()
        if !shown.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false) }
        needsLayout = true
    }

    /// Plain substring matching, weighted: a title beats a URL, the start of
    /// either beats the middle, and an open tab beats a page from history.
    private static func score(_ item: Item, _ query: String) -> Int? {
        let title = item.title.lowercased()
        let url = item.url.lowercased()
        var score = 0
        if title.hasPrefix(query) { score += 100 }
        else if title.contains(query) { score += 60 }
        if url.hasPrefix(query) { score += 50 }
        else if url.contains(query) { score += 30 }
        // Every word in the query has to be somewhere, so "git pull" finds a
        // page whose title has both.
        let words = query.split(separator: " ").map(String.init)
        if words.count > 1 {
            let haystack = title + " " + url
            guard words.allSatisfy({ haystack.contains($0) }) else { return nil }
            score += 40
        }
        guard score > 0 else { return nil }
        switch item.kind {
        case .tab: score += 20
        case .bookmark: score += 10
        case .history: break
        }
        return score
    }

    // MARK: - keys

    @objc private func rowClicked() {
        guard table.clickedRow >= 0 else { return }
        table.selectRowIndexes([table.clickedRow], byExtendingSelection: false)
        commit()
    }

    @objc func commit() {
        let row = table.selectedRow
        let typed = field.stringValue.trimmingCharacters(in: .whitespaces)
        browser.hideCommandBar()

        // A picked result wins; otherwise what was typed is an address.
        if row >= 0, let item = shown[safe: row], !looksTyped(typed, item) {
            switch item.kind {
            case .tab:
                if let id = item.tabID, let tab = browser.all.first(where: { $0.id == id }) {
                    if intoNewPane {
                        tab.wake()
                        _ = browser.stage.add(tab)
                    }
                    browser.activate(tab)
                }
            case .bookmark:
                if let id = item.bookmarkID { browser.openBookmark(id) }
            case .history:
                browser.open(item.url, newTab: !editing, intoNewPane: intoNewPane)
            }
        } else if !typed.isEmpty {
            browser.open(typed, newTab: !editing, intoNewPane: intoNewPane)
        }
        intoNewPane = false
    }

    /// What was typed is clearly an address, not a search of the list.
    private func looksTyped(_ typed: String, _ item: Item) -> Bool {
        guard !typed.isEmpty else { return false }
        return typed.contains("://") || (typed.contains(".") && !typed.contains(" ") && !item.url.lowercased().contains(typed.lowercased()))
    }

    private func move(_ delta: Int) {
        guard !shown.isEmpty else { return }
        let next = (table.selectedRow + delta + shown.count) % shown.count
        table.selectRowIndexes([next], byExtendingSelection: false)
        table.scrollRowToVisible(next)
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: browser.hideCommandBar() // esc
        case 125: move(1) // down
        case 126: move(-1) // up
        default: super.keyDown(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        // A click outside the panel puts it away.
        let point = convert(event.locationInWindow, from: nil)
        if !panel.frame.contains(point) { browser.hideCommandBar() }
    }
}

extension CommandBar: NSTextFieldDelegate {
    func controlTextDidChange(_ notification: Notification) {
        filter()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)): move(1); return true
        case #selector(NSResponder.moveUp(_:)): move(-1); return true
        case #selector(NSResponder.cancelOperation(_:)): browser.hideCommandBar(); return true
        case #selector(NSResponder.insertNewline(_:)): commit(); return true
        default: return false
        }
    }
}

extension CommandBar: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let item = shown[safe: row] else { return nil }
        let hint: String
        switch item.kind {
        case .tab: hint = "Open tab"
        case .bookmark: hint = item.path?.isEmpty == false ? item.path! : "Bookmark"
        case .history: hint = Address.pretty(item.url)
        }
        let view = ResultRow(title: item.title, detail: hint)
        view.icon.image = Favicons.shared.icon(item.favicon) { [weak view] image in
            view?.icon.image = image
        } ?? Icons.letter(for: item.title)
        return view
    }
}

/// A result: the site's icon, what it's called, and where it is.
@MainActor
final class ResultRow: NSTableCellView {
    let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")

    init(title text: String, detail hint: String) {
        super.init(frame: .zero)
        icon.imageScaling = .scaleProportionallyDown
        addSubview(icon)

        title.stringValue = text
        title.font = Theme.rowFont
        title.textColor = Theme.text
        title.lineBreakMode = .byTruncatingTail
        addSubview(title)

        detail.stringValue = hint
        detail.font = NSFont.systemFont(ofSize: 11)
        detail.textColor = Theme.textDim
        detail.lineBreakMode = .byTruncatingTail
        addSubview(detail)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        icon.frame = NSRect(x: 8, y: (bounds.height - 16) / 2, width: 16, height: 16)
        let width = max(0, bounds.width - 40)
        title.frame = NSRect(x: 32, y: bounds.height / 2 - 1, width: width, height: 16)
        detail.frame = NSRect(x: 32, y: bounds.height / 2 - 15, width: width, height: 13)
    }
}
