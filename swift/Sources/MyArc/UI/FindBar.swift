import WebKit

// ⌘F: a find bar over the top right of the page, ⌘G / ⇧⌘G to step.
//
// WebKit's find API reports whether there was a match, not how many, so the
// bar says "no results" rather than counting them.

@MainActor
final class FindBar: FlippedView {
    private unowned let browser: BrowserWindow
    weak var tab: Tab?

    let field = NSTextField()
    private let status = NSTextField(labelWithString: "")
    private let previous = NSButton()
    private let next = NSButton()
    private let close = NSButton()

    init(browser: BrowserWindow) {
        self.browser = browser
        super.init(frame: .zero)
        fill(Theme.raised, radius: 10)
        layer?.borderWidth = 1
        layer?.borderColor = Theme.hairline.cgColor
        layer?.shadowOpacity = 0.4
        layer?.shadowRadius = 16

        field.font = Theme.rowFont
        field.textColor = Theme.text
        field.backgroundColor = .clear
        field.isBordered = false
        field.focusRingType = .none
        field.placeholderString = "Find on page"
        field.delegate = self
        addSubview(field)

        status.font = NSFont.systemFont(ofSize: 11)
        status.textColor = Theme.textDim
        addSubview(status)

        button(previous, "chevron.up", "Previous (⇧⌘G)", #selector(stepBack))
        button(next, "chevron.down", "Next (⌘G)", #selector(stepForward))
        button(close, "xmark", "Done (esc)", #selector(done))
    }

    required init?(coder: NSCoder) { fatalError() }

    private func button(_ button: NSButton, _ symbol: String, _ tooltip: String, _ action: Selector) {
        button.isBordered = false
        button.bezelStyle = .inline
        button.image = Icons.symbol(symbol, size: 11)
        button.contentTintColor = Theme.textMid
        button.toolTip = tooltip
        button.target = self
        button.action = action
        addSubview(button)
    }

    override func layout() {
        super.layout()
        let size: CGFloat = 24
        let y = (bounds.height - size) / 2
        close.frame = NSRect(x: bounds.width - size - 8, y: y, width: size, height: size)
        next.frame = NSRect(x: close.frame.minX - size, y: y, width: size, height: size)
        previous.frame = NSRect(x: next.frame.minX - size, y: y, width: size, height: size)
        let statusWidth: CGFloat = status.stringValue.isEmpty ? 0 : 70
        status.frame = NSRect(x: previous.frame.minX - statusWidth - 4, y: y + 5, width: statusWidth, height: 14)
        field.frame = NSRect(x: 12, y: y + 3, width: max(0, status.frame.minX - 18), height: 18)
    }

    @objc private func stepForward() { step(forward: true) }
    @objc private func stepBack() { step(forward: false) }
    @objc private func done() { browser.closeFind() }

    func step(forward: Bool) {
        let text = field.stringValue
        guard !text.isEmpty, let tab else { return }
        let configuration = WKFindConfiguration()
        configuration.backwards = !forward
        configuration.caseSensitive = false
        configuration.wraps = true
        tab.webView.find(text, configuration: configuration) { [weak self] result in
            MainActor.assumeIsolated {
                self?.status.stringValue = result.matchFound ? "" : "No results"
                self?.needsLayout = true
            }
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { return browser.closeFind() }
        super.keyDown(with: event)
    }
}

extension FindBar: NSTextFieldDelegate {
    func controlTextDidChange(_ notification: Notification) {
        step(forward: true)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): step(forward: true); return true
        case #selector(NSResponder.cancelOperation(_:)): browser.closeFind(); return true
        default: return false
        }
    }
}

// MARK: - Developer Mode's address bar

/// Turned on per site from the site menu: an address bar above the page you
/// can edit, and a button that opens the Web Inspector.
@MainActor
final class DevBar: FlippedView {
    private unowned let browser: BrowserWindow
    private let lock = NSImageView()
    private let field = NSTextField()
    private let copy = NSButton()
    private let inspect = NSButton()

    init(browser: BrowserWindow) {
        self.browser = browser
        super.init(frame: .zero)

        lock.imageScaling = .scaleProportionallyDown
        addSubview(lock)

        field.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        field.textColor = Theme.text
        field.backgroundColor = .clear
        field.isBordered = false
        field.focusRingType = .none
        field.target = self
        field.action = #selector(go)
        addSubview(field)

        for (button, symbol, tooltip, action) in [
            (copy, "square.on.square", "Copy URL (⇧⌘C)", #selector(copyURL)),
            (inspect, "ladybug", "Inspect (⌥⌘I)", #selector(openInspector)),
        ] as [(NSButton, String, String, Selector)] {
            button.isBordered = false
            button.bezelStyle = .inline
            button.image = Icons.symbol(symbol, size: 12)
            button.contentTintColor = Theme.textMid
            button.toolTip = tooltip
            button.target = self
            button.action = action
            addSubview(button)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func reload() {
        guard let tab = browser.activeTab else { return }
        if window?.firstResponder !== field.currentEditor() { field.stringValue = tab.url }
        let secure = tab.url.hasPrefix("https://")
        lock.image = Icons.symbol(secure ? "lock" : "lock.open", size: 11)
        lock.contentTintColor = secure ? Theme.textMid : NSColor.systemOrange
    }

    override func layout() {
        super.layout()
        let size: CGFloat = 22
        let y = (bounds.height - size) / 2
        lock.frame = NSRect(x: 4, y: y + 3, width: 16, height: 16)
        inspect.frame = NSRect(x: bounds.width - size - 4, y: y, width: size, height: size)
        copy.frame = NSRect(x: inspect.frame.minX - size - 2, y: y, width: size, height: size)
        field.frame = NSRect(x: 24, y: y + 3, width: max(0, copy.frame.minX - 28), height: 16)
    }

    @objc private func go() {
        browser.open(field.stringValue, newTab: false)
    }

    @objc private func copyURL() {
        guard let url = browser.activeTab?.url else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
        browser.notify("Copied URL")
    }

    @objc private func openInspector() {
        browser.toggleInspector()
    }
}
