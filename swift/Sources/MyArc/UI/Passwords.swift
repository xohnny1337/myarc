import AppKit

// The passwords panel: what MyArc has saved, searchable, and a way to see or
// copy one — after the Mac has asked who you are.
//
// Nothing here holds a secret in a property. A row is a `Kept`, which has no
// password in it; the password is read from the keychain at the moment it is
// shown or copied, and the revealed one is dropped again on the next click,
// the next search, or after half a minute.

@MainActor
final class PasswordsPanel: NSObject, NSWindowDelegate {
    static let shared = PasswordsPanel()

    private var window: NSWindow?
    private let search = NSTextField()
    private let table = NSTableView()
    private let scroll = VerticalScrollView()
    private let count = NSTextField(labelWithString: "")
    private let reveal = NSButton()
    private let copy = NSButton()
    private let remove = NSButton()
    private let importButton = NSButton()

    private var all: [Kept] = []
    private var shown: [Kept] = []

    /// The one password on screen, and which row it belongs to. Cleared on
    /// any change of selection or list, and by `hideTimer`.
    private var revealed: (id: String, password: String)?
    private var hideTimer: Timer?

    private let rowHeight: CGFloat = 44

    // MARK: - showing it

    func show() {
        if window == nil { build() }
        load()
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(search)
    }

    private func build() {
        let box = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 460),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        // As everywhere else in this app: ARC owns it, so AppKit must not
        // release it again when it closes.
        box.isReleasedWhenClosed = false
        box.title = "Passwords"
        box.minSize = NSSize(width: 480, height: 320)
        box.backgroundColor = Theme.bg
        box.appearance = NSAppearance(named: .darkAqua)
        box.titlebarAppearsTransparent = true
        box.delegate = self
        box.center()

        let root = FlippedView(frame: box.contentLayoutRect)
        root.fill(Theme.bg)
        root.autoresizingMask = [.width, .height]
        box.contentView = root

        let field = FlippedView()
        field.fill(Theme.raised, radius: 6)
        field.layer?.borderWidth = 1
        field.layer?.borderColor = Theme.hairline.cgColor
        root.addSubview(field)
        searchBox = field

        search.font = Theme.rowFont
        search.textColor = Theme.text
        search.backgroundColor = .clear
        search.isBordered = false
        search.focusRingType = .none
        search.placeholderString = "Search sites and accounts"
        search.delegate = self
        field.addSubview(search)

        count.font = Theme.smallFont
        count.textColor = Theme.textDim
        root.addSubview(count)

        table.headerView = nil
        table.backgroundColor = .clear
        table.rowHeight = rowHeight
        table.style = .plain
        table.selectionHighlightStyle = .regular
        table.allowsEmptySelection = true
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(revealClicked)
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main")))

        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        root.addSubview(scroll)

        button(reveal, "Reveal", #selector(revealClicked))
        button(copy, "Copy Password", #selector(copyClicked))
        button(remove, "Delete", #selector(removeClicked))
        button(importButton, "Import…", #selector(importClicked))
        [reveal, copy, remove, importButton].forEach { root.addSubview($0) }

        window = box
        NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification, object: root, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.layout() } }
        root.postsFrameChangedNotifications = true
        layout()
    }

    private var searchBox: NSView?

    private func button(_ button: NSButton, _ title: String, _ action: Selector) {
        button.title = title
        button.bezelStyle = .rounded
        button.font = Theme.smallFont
        button.target = self
        button.action = action
    }

    private func layout() {
        guard let root = window?.contentView else { return }
        let width = root.bounds.width
        let pad = Theme.gap * 1.5

        searchBox?.frame = NSRect(x: pad, y: pad, width: width - pad * 2 - 150, height: 28)
        search.frame = NSRect(x: 8, y: 5, width: (searchBox?.frame.width ?? 0) - 16, height: 18)
        count.frame = NSRect(x: width - pad - 142, y: pad + 7, width: 142, height: 14)
        count.alignment = .right

        let buttonTop = root.bounds.height - pad - 24
        scroll.frame = NSRect(
            x: pad, y: pad + 28 + Theme.gap,
            width: width - pad * 2,
            height: max(0, buttonTop - (pad + 28 + Theme.gap) - Theme.gap)
        )

        var x = pad
        for item in [reveal, copy, remove] {
            item.frame = NSRect(x: x, y: buttonTop, width: 118, height: 24)
            x += 118 + Theme.gap
        }
        importButton.frame = NSRect(x: width - pad - 100, y: buttonTop, width: 100, height: 24)
    }

    func windowWillClose(_ notification: Notification) {
        // Nothing revealed survives the panel being shut.
        forgetRevealed()
        search.stringValue = ""
    }

    // MARK: - the list

    /// Read afresh from the keychain. Attributes only: no secret is read to
    /// draw this list, which is both why it is quick and why it asks nothing.
    func load() {
        forgetRevealed()
        all = Vault.all()
        filter()
    }

    private func filter() {
        let query = search.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        shown = query.isEmpty
            ? all
            : all.filter { $0.host.lowercased().contains(query) || $0.user.lowercased().contains(query) }
        table.reloadData()
        let total = all.count
        count.stringValue = query.isEmpty
            ? "\(total) saved \(total == 1 ? "password" : "passwords")"
            : "\(shown.count) of \(total)"
        updateButtons()
    }

    private var selected: Kept? { shown[safe: table.selectedRow] }

    private func updateButtons() {
        let has = selected != nil
        [reveal, copy, remove].forEach { $0.isEnabled = has }
        reveal.title = revealed != nil && revealed?.id == selected?.id ? "Hide" : "Reveal"
    }

    private func forgetRevealed() {
        hideTimer?.invalidate()
        hideTimer = nil
        guard revealed != nil else { return }
        revealed = nil
        table.reloadData()
    }

    // MARK: - buttons

    @objc private func revealClicked() {
        guard let kept = selected else { return }
        if revealed?.id == kept.id { forgetRevealed(); updateButtons(); return }
        ask("reveal the password for \(kept.host)") { [weak self] in
            guard let self, let password = Vault.secret(of: kept) else {
                self?.trouble("That password couldn't be read from the keychain.")
                return
            }
            self.revealed = (kept.id, password)
            self.table.reloadData()
            self.updateButtons()
            // Not left on screen: half a minute, then it goes.
            self.hideTimer?.invalidate()
            self.hideTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { _ in
                MainActor.assumeIsolated { self.forgetRevealed(); self.updateButtons() }
            }
        }
    }

    @objc private func copyClicked() {
        guard let kept = selected else { return }
        ask("copy the password for \(kept.host)") { [weak self] in
            guard let self, let password = Vault.secret(of: kept) else {
                self?.trouble("That password couldn't be read from the keychain.")
                return
            }
            let board = NSPasteboard.general
            board.clearContents()
            // Marked so the clipboard managers that respect it don't keep a
            // copy, as password managers do.
            board.setString(password, forType: .string)
            board.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
            let stamp = board.changeCount
            self.count.stringValue = "Copied — clears in a minute"
            // Taken back out after a minute, unless something else has
            // copied since.
            Timer.scheduledTimer(withTimeInterval: 60, repeats: false) { _ in
                MainActor.assumeIsolated {
                    if NSPasteboard.general.changeCount == stamp { NSPasteboard.general.clearContents() }
                    self.filter()
                }
            }
        }
    }

    @objc private func removeClicked() {
        guard let kept = selected else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete the password for \(kept.host)?"
        alert.informativeText = kept.user.isEmpty
            ? "It is removed from the keychain. This can't be undone."
            : "The one saved for \(kept.user) is removed from the keychain. This can't be undone."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        guard let window else { return }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                if Vault.forget(kept) {
                    self.load()
                } else {
                    self.trouble("The keychain wouldn't delete that password.")
                }
            }
        }
    }

    @objc private func importClicked() {
        PasswordImport.run(from: window) { [weak self] in self?.load() }
    }

    /// Touch ID, the watch, or the Mac's own password — then the work.
    private func ask(_ reason: String, _ then: @escaping () -> Void) {
        [reveal, copy, remove].forEach { $0.isEnabled = false }
        Vault.prove(reason) { [weak self] ok in
            guard let self else { return }
            self.updateButtons()
            guard ok else { return }
            then()
        }
    }

    private func trouble(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        if let window { alert.beginSheetModal(for: window) { _ in } } else { alert.runModal() }
    }
}

extension PasswordsPanel: NSTextFieldDelegate {
    func controlTextDidChange(_ notification: Notification) {
        forgetRevealed()
        filter()
    }
}

extension PasswordsPanel: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let kept = shown[safe: row] else { return nil }
        let secret = revealed?.id == kept.id ? revealed?.password : nil
        return PasswordRow(kept: kept, secret: secret)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        // A revealed password belongs to the row it was shown on, and to no
        // other: moving away puts it away.
        if let revealed, revealed.id != selected?.id { forgetRevealed() }
        updateButtons()
    }
}

/// One saved sign-in: the site, the account under it, and either when it was
/// last used or — while it is revealed — the password itself.
@MainActor
final class PasswordRow: NSTableCellView {
    private let icon = NSImageView()
    private let site = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let note = NSTextField(labelWithString: "")

    init(kept: Kept, secret: String?) {
        super.init(frame: .zero)

        icon.image = Icons.letter(for: kept.host)
        icon.imageScaling = .scaleProportionallyDown
        addSubview(icon)

        site.stringValue = kept.host
        site.font = Theme.rowFont
        site.textColor = Theme.text
        site.lineBreakMode = .byTruncatingTail
        addSubview(site)

        if let secret {
            detail.stringValue = secret
            detail.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            detail.textColor = Theme.text
            detail.isSelectable = true
        } else {
            detail.stringValue = kept.user.isEmpty ? "No account name" : kept.user
            detail.font = NSFont.systemFont(ofSize: 11)
            detail.textColor = Theme.textDim
        }
        detail.lineBreakMode = .byTruncatingTail
        addSubview(detail)

        // "http" is not a label for its own sake: a password saved from a
        // page served in the clear is one anybody on the way could have
        // read, and MyArc will never offer it on a secure page.
        var right: [String] = []
        if kept.clear { right.append("http") }
        if let used = kept.used { right.append(Self.when(used)) }
        note.stringValue = right.joined(separator: " · ")
        note.font = NSFont.systemFont(ofSize: 11)
        note.textColor = Theme.textDim
        note.alignment = .right
        addSubview(note)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        icon.frame = NSRect(x: 8, y: (bounds.height - 18) / 2, width: 18, height: 18)
        let noteWidth: CGFloat = note.stringValue.isEmpty ? 0 : 120
        let width = max(0, bounds.width - 40 - noteWidth)
        site.frame = NSRect(x: 34, y: bounds.height / 2 + 1, width: width, height: 16)
        detail.frame = NSRect(x: 34, y: bounds.height / 2 - 17, width: width, height: 15)
        note.frame = NSRect(x: bounds.width - 8 - noteWidth, y: (bounds.height - 14) / 2, width: noteWidth, height: 14)
    }

    /// When it was last used. A sign-in a moment ago reads as "just now"
    /// rather than the formatter's "in 0 seconds", and a clock that has
    /// wandered can't make a saved password sound like next week.
    private static func when(_ date: Date) -> String {
        let seconds = Date().timeIntervalSince(date)
        guard seconds > 60 else { return "just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}
