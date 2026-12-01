import AppKit

// The small pictures: SF Symbols for the chrome, and site icons, which have
// to be fetched and remembered because WebKit doesn't hand them over.

@MainActor
enum Icons {
    static func symbol(_ name: String, size: CGFloat = 14, weight: NSFont.Weight = .medium) -> NSImage? {
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
    }

    /// The fallback a site gets before (or instead of) its own icon: its
    /// first letter on a flat tile, the way Arc draws one.
    static func letter(for text: String, size: CGFloat = 16) -> NSImage {
        let letter = String(text.first.map(String.init) ?? "?").uppercased()
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            Theme.tileHover.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: size * 0.6, weight: .semibold),
                .foregroundColor: Theme.textMid,
                .paragraphStyle: style,
            ]
            let drawn = NSAttributedString(string: letter, attributes: attributes)
            let height = drawn.size().height
            drawn.draw(in: NSRect(x: 0, y: (rect.height - height) / 2, width: rect.width, height: height))
            return true
        }
        return image
    }
}

/// Site icons, kept in memory and on disk so a restart doesn't refetch them.
///
/// A site's icon file is often far larger than the 16 points it is drawn at
/// — 512×512 PNGs are common — so what is kept is a redrawn copy at the
/// size the sidebar uses, not the file. The cache is an NSCache with a cost
/// limit, so a long session with hundreds of sites in it gives the icons
/// back rather than keeping every one for ever.
@MainActor
final class Favicons {
    static let shared = Favicons()

    /// 16 points, drawn for a 2× screen.
    private static let side: CGFloat = 32
    /// Roughly 500 icons at 32×32 RGBA.
    private static let budget = 2 * 1024 * 1024

    private let cache: NSCache<NSString, NSImage> = {
        let made = NSCache<NSString, NSImage>()
        made.countLimit = 600
        made.totalCostLimit = Favicons.budget
        return made
    }()
    private var running: Set<String> = []

    private var folder: URL { Paths.favicons }

    /// The icon for this URL if it's to hand, else nil and `then` later.
    func icon(_ url: String?, then: @escaping (NSImage) -> Void) -> NSImage? {
        guard let url, !url.isEmpty else { return nil }
        if let found = cache.object(forKey: url as NSString) { return found }

        let file = folder.appendingPathComponent(key(url))
        if let data = try? Data(contentsOf: file), let image = NSImage(data: data) {
            let small = Favicons.shrink(image)
            keep(small, for: url)
            return small
        }
        fetch(url, then: then)
        return nil
    }

    /// Everything the cache was holding, under memory pressure. The files
    /// are still on disk, so the rows fill in again as they are drawn.
    func drop() {
        cache.removeAllObjects()
    }

    private func keep(_ image: NSImage, for url: String) {
        let side = Int(Favicons.side)
        cache.setObject(image, forKey: url as NSString, cost: side * side * 4)
    }

    /// A fresh bitmap at icon size, so a 512-pixel PNG doesn't sit in
    /// memory to be drawn into sixteen points.
    private static func shrink(_ image: NSImage) -> NSImage {
        let box = NSSize(width: side, height: side)
        let small = NSImage(size: box, flipped: false) { rect in
            image.draw(in: rect, from: .zero, operation: .copy, fraction: 1)
            return true
        }
        small.size = NSSize(width: 16, height: 16)
        return small
    }

    private func fetch(_ url: String, then: @escaping (NSImage) -> Void) {
        guard !running.contains(url), let target = URL(string: url) else { return }
        running.insert(url)
        Task { @MainActor in
            defer { running.remove(url) }
            var request = URLRequest(url: target)
            request.timeoutInterval = 15
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  !data.isEmpty, let image = NSImage(data: data), image.isValid
            else { return }
            let small = Favicons.shrink(image)
            keep(small, for: url)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? data.write(to: folder.appendingPathComponent(key(url)))
            then(small)
        }
    }

    private func key(_ url: String) -> String {
        // A file name from the URL, with nothing in it that means anything to
        // the file system.
        let allowed = url.unicodeScalars.map { scalar -> Character in
            let character = Character(scalar)
            return character.isLetter || character.isNumber ? character : "-"
        }
        return String(allowed.suffix(120)) + ".img"
    }
}

/// An icon with a label, which is every row in the sidebar.
@MainActor
final class Row: NSTableCellView {
    let icon = NSImageView()
    let label = NSTextField(labelWithString: "")
    let spinner = NSProgressIndicator()
    private var trailing: NSButton?
    var onTrailing: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous

        icon.imageScaling = .scaleProportionallyDown
        addSubview(icon)

        label.font = Theme.rowFont
        label.textColor = Theme.text
        label.lineBreakMode = .byTruncatingTail
        label.cell?.truncatesLastVisibleLine = true
        addSubview(label)
        // The outline view edits this field in place when a row is renamed.
        textField = label

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        addSubview(spinner)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// A button at the right end of the row, shown on hover (the close ×).
    func addTrailing(_ symbol: String, tooltip: String) {
        let button = NSButton(frame: .zero)
        button.isBordered = false
        button.bezelStyle = .inline
        button.image = Icons.symbol(symbol, size: 10)
        button.contentTintColor = Theme.textDim
        button.toolTip = tooltip
        button.target = self
        button.action = #selector(trailingHit)
        button.isHidden = true
        addSubview(button)
        trailing = button
    }

    @objc private func trailingHit() { onTrailing?() }

    func setHovered(_ hovered: Bool) {
        guard trailing?.isHidden == hovered else { return }
        trailing?.isHidden = !hovered
        needsLayout = true
    }

    /// The close button appears under the pointer, not on every row at once.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        guard trailing != nil else { return }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }

    override func layout() {
        super.layout()
        let inset: CGFloat = 6
        icon.frame = NSRect(x: inset, y: (bounds.height - 16) / 2, width: 16, height: 16)
        spinner.frame = icon.frame
        let right = trailing == nil || trailing!.isHidden ? inset : 24
        if let trailing {
            trailing.frame = NSRect(x: bounds.width - 22, y: (bounds.height - 16) / 2, width: 16, height: 16)
        }
        label.frame = NSRect(
            x: inset + 22, y: (bounds.height - 16) / 2 - 1,
            width: max(0, bounds.width - inset - 22 - right), height: 17
        )
    }

    /// Turns the row's label into something you can type in.
    func beginEditing(_ id: String, delegate: NSTextFieldDelegate) {
        label.identifier = NSUserInterfaceItemIdentifier(id)
        label.delegate = delegate
        label.isEditable = true
        label.isSelectable = true
        label.isBordered = false
        label.drawsBackground = true
        label.backgroundColor = Theme.raised
        label.focusRingType = .none
        window?.makeFirstResponder(label)
        label.currentEditor()?.selectAll(nil)
    }

    func endEditing() {
        label.isEditable = false
        label.isSelectable = false
        label.drawsBackground = false
        label.delegate = nil
    }

    func show(loading: Bool) {
        if loading {
            icon.isHidden = true
            spinner.startAnimation(nil)
        } else {
            icon.isHidden = false
            spinner.stopAnimation(nil)
        }
    }
}
