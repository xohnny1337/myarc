import AppKit

// The blackout palette from the Electron sidebar's CSS, one place.
enum Theme {
    static let gap: CGFloat = 8
    static let radius: CGFloat = 8
    static let sidebarDefault: CGFloat = 260
    static let sidebarMin: CGFloat = 200
    static let sidebarMax: CGFloat = 480
    static let devBar: CGFloat = 40
    static let toolbarHeight: CGFloat = 44

    static let bg = NSColor.black
    static let raised = NSColor(white: 0.067, alpha: 1)
    static let text = NSColor(white: 1, alpha: 0.92)
    static let textMid = NSColor(white: 1, alpha: 0.70)
    static let textDim = NSColor(white: 1, alpha: 0.46)
    static let hover = NSColor(white: 1, alpha: 0.05)
    static let activeRow = NSColor(white: 1, alpha: 0.09)
    static let tile = NSColor(white: 1, alpha: 0.045)
    static let tileHover = NSColor(white: 1, alpha: 0.08)
    static let hairline = NSColor(white: 1, alpha: 0.07)
    static let line = NSColor(white: 1, alpha: 0.08)
    static let accent = NSColor(white: 0.96, alpha: 1)
    static let toastBack = NSColor(white: 0.067, alpha: 0.97)
    static let accentSoft = NSColor(white: 1, alpha: 0.10)
    static let accentRing = NSColor(white: 1, alpha: 0.30)

    static let rowFont = NSFont.systemFont(ofSize: 13)
    static let smallFont = NSFont.systemFont(ofSize: 12)
    static let titleFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
}

extension NSView {
    /// A layer-backed view with a flat fill, the way the CSS rows are drawn.
    func fill(_ color: NSColor, radius: CGFloat = 0) {
        wantsLayer = true
        layer?.backgroundColor = color.cgColor
        layer?.cornerRadius = radius
        layer?.cornerCurve = .continuous
    }
}
