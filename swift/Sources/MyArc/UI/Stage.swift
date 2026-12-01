import AppKit

/// A view whose origin is the top left, so the layout maths reads the same
/// way the CSS it replaces did.
class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// The pages, side by side. One pane is the plain case; two to four are a
/// split. Each pane holds a tab's web view; the dividers between them drag.
@MainActor
final class Stage: FlippedView {
    enum Axis { case horizontal, vertical }

    /// Past four, each page is too narrow to read in most windows.
    static let most = 4

    private(set) var panes: [Tab] = []
    private(set) var sizes: [Double] = []
    var axis: Axis = .horizontal { didSet { needsLayout = true } }
    private(set) var focused = 0

    /// A pane was clicked, so it takes the keys and the sidebar follows it.
    var onFocus: ((Int) -> Void)?
    /// The divider was dragged; sizes have already changed.
    var onResize: (() -> Void)?

    private var dividers: [Divider] = []
    /// Extra room at the top of the stage: Developer Mode's address bar.
    var inset: CGFloat = 0 { didSet { needsLayout = true } }

    var isSplit: Bool { panes.count > 1 }
    var focusedTab: Tab? { panes.indices.contains(focused) ? panes[focused] : nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - what's shown

    func show(_ tabs: [Tab], sizes: [Double]? = nil, focused: Int = 0) {
        let wanted = Array(tabs.prefix(Stage.most))
        // Take out the web views of panes that are going away.
        for tab in panes where !wanted.contains(where: { $0 === tab }) {
            tab.webView.removeFromSuperview()
        }
        panes = wanted
        self.sizes = Stage.clamp(sizes ?? Stage.even(wanted.count), count: wanted.count)
        self.focused = min(max(0, focused), max(0, wanted.count - 1))
        for tab in panes where tab.webView.superview !== self {
            addSubview(tab.webView)
        }
        rebuildDividers()
        needsLayout = true
    }

    /// Replaces the focused pane, which is what clicking a tab does.
    func replaceFocused(with tab: Tab) {
        guard !panes.isEmpty else { return show([tab]) }
        var next = panes
        next[focused] = tab
        show(next, sizes: sizes, focused: focused)
    }

    /// Adds a pane beside the focused one. Nothing when it's full.
    @discardableResult
    func add(_ tab: Tab) -> Bool {
        guard panes.count < Stage.most, !panes.contains(where: { $0 === tab }) else { return false }
        var next = panes
        next.insert(tab, at: min(focused + 1, next.count))
        show(next, focused: min(focused + 1, next.count - 1))
        return true
    }

    /// Takes a pane out. The last one standing stops being a split.
    func remove(at index: Int) {
        guard panes.indices.contains(index), panes.count > 1 else { return }
        var next = panes
        next.remove(at: index)
        var shares = sizes
        if shares.indices.contains(index) { shares.remove(at: index) }
        show(next, sizes: shares, focused: min(index, next.count - 1))
    }

    func remove(_ tab: Tab) {
        guard let index = panes.firstIndex(where: { $0 === tab }) else { return }
        if panes.count == 1 {
            tab.webView.removeFromSuperview()
            panes = []
            sizes = []
            rebuildDividers()
        } else {
            remove(at: index)
        }
    }

    func focus(_ index: Int) {
        guard panes.indices.contains(index), index != focused else { return }
        focused = index
        needsLayout = true
        onFocus?(index)
    }

    func index(of tab: Tab) -> Int? {
        panes.firstIndex { $0 === tab }
    }

    // MARK: - layout

    override func layout() {
        super.layout()
        let gap = Theme.gap
        guard !panes.isEmpty else { return }

        let top = inset
        let area = NSRect(
            x: 0, y: top,
            width: max(0, bounds.width),
            height: max(0, bounds.height - top)
        )
        let across = axis == .horizontal
        // The gaps between panes come out of the room the panes share.
        let spacing = gap * CGFloat(panes.count - 1)
        let span = max(0, (across ? area.width : area.height) - spacing)

        var offset: CGFloat = across ? area.minX : area.minY
        for (index, tab) in panes.enumerated() {
            let share = CGFloat(sizes.indices.contains(index) ? sizes[index] : 1 / Double(panes.count))
            // The last pane takes what's left, so rounding never shows a seam.
            let length = index == panes.count - 1
                ? (across ? area.maxX - offset : area.maxY - offset)
                : (span * share).rounded()
            let frame = across
                ? NSRect(x: offset, y: area.minY, width: length, height: area.height)
                : NSRect(x: area.minX, y: offset, width: area.width, height: length)
            tab.webView.frame = frame
            if index < dividers.count {
                dividers[index].frame = across
                    ? NSRect(x: frame.maxX, y: area.minY, width: gap, height: area.height)
                    : NSRect(x: area.minX, y: frame.maxY, width: area.width, height: gap)
            }
            offset += length + gap
        }

        // A split marks which pane has the keys; one pane needs no mark.
        for (index, tab) in panes.enumerated() {
            let lit = isSplit && index == focused
            tab.webView.layer?.borderWidth = lit ? 1 : 0
            tab.webView.layer?.borderColor = lit ? Theme.accentRing.cgColor : nil
        }
    }

    private func rebuildDividers() {
        dividers.forEach { $0.removeFromSuperview() }
        dividers = []
        guard panes.count > 1 else { return }
        for index in 0..<(panes.count - 1) {
            let divider = Divider(index: index, axis: axis)
            divider.onDrag = { [weak self] index, delta in self?.drag(index, by: delta) }
            divider.onDone = { [weak self] in self?.onResize?() }
            addSubview(divider)
            dividers.append(divider)
        }
    }

    private func drag(_ index: Int, by delta: CGFloat) {
        let across = axis == .horizontal
        let span = across ? bounds.width : bounds.height - inset
        guard span > 0, sizes.indices.contains(index), sizes.indices.contains(index + 1) else { return }
        let step = Double(delta / span)
        // A divider moves room from one neighbour to the other, and nowhere
        // else: the panes further along keep their shares.
        let least = Stage.least(panes.count)
        let pair = sizes[index] + sizes[index + 1]
        let first = min(pair - least, max(least, sizes[index] + step))
        sizes[index] = first
        sizes[index + 1] = pair - first
        needsLayout = true
    }

    // MARK: - shares

    static func even(_ count: Int) -> [Double] {
        Array(repeating: 1 / Double(max(1, count)), count: count)
    }

    /// The narrowest a pane gets: a fifth of the stage for two, a tenth for
    /// three or four.
    static func least(_ count: Int) -> Double { count <= 2 ? 0.2 : 0.1 }

    static func clamp(_ sizes: [Double], count: Int) -> [Double] {
        guard count > 0 else { return [] }
        var shares = sizes.count == count ? sizes : even(count)
        shares = shares.map { $0.isFinite && $0 > 0 ? $0 : 1 / Double(count) }
        let total = shares.reduce(0, +)
        guard total > 0 else { return even(count) }
        shares = shares.map { $0 / total }
        guard count > 1 else { return shares }
        // Raise any pane under its least share, taking the difference from
        // the ones with room to spare, in proportion.
        let least = least(count)
        let short = shares.reduce(0) { $0 + max(0, least - $1) }
        guard short > 0 else { return shares }
        let spare = shares.reduce(0) { $0 + max(0, $1 - least) }
        guard spare > 0 else { return even(count) }
        return shares.map { $0 < least ? least : $0 - ($0 - least) / spare * short }
    }
}

/// The gap between two panes, which drags.
@MainActor
private final class Divider: FlippedView {
    let index: Int
    let axis: Stage.Axis
    var onDrag: ((Int, CGFloat) -> Void)?
    var onDone: (() -> Void)?
    private var last: NSPoint?

    init(index: Int, axis: Stage.Axis) {
        self.index = index
        self.axis = axis
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: axis == .horizontal ? .resizeLeftRight : .resizeUpDown)
    }

    override func mouseDown(with event: NSEvent) {
        // Window coordinates: the divider itself moves as it's dragged, so
        // its own are no use as a reference.
        last = event.locationInWindow
    }

    override func mouseDragged(with event: NSEvent) {
        guard let previous = last else { return }
        let now = event.locationInWindow
        // The window is unflipped, so dragging down is a falling y.
        let delta = axis == .horizontal ? now.x - previous.x : previous.y - now.y
        last = now
        onDrag?(index, delta)
    }

    override func mouseUp(with event: NSEvent) {
        last = nil
        onDone?()
    }
}
