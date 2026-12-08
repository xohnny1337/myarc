import WebKit

// The right-click menu on a page.
//
// WebKit builds a menu of its own, and a good one: in a text field it has
// the spelling suggestions, undo and the clipboard items, on an image it has
// Copy Image, and it adds Inspect Element when the view is inspectable.
// What it has no idea about is that this app has tabs and spaces, so its
// link items open windows instead of tabs, and there is nothing for Save as
// PDF or searching for the selected words. So rather than replace the menu,
// this adds the missing items to it and drops the ones that would do the
// wrong thing.
//
// Which items to add depends on what is under the pointer, and WebKit does
// not say. The page itself knows, so a small script in every frame keeps the
// link, image, selection and field under the pointer up to date, and the
// right-click reads whatever it last reported.

/// What the pointer was last over, as the page reported it.
struct PageHit: Sendable {
    var link: String?
    var image: String?
    var selection: String = ""
    var isEditable = false

    /// Nothing under the pointer but the page itself.
    var isBarePage: Bool {
        link == nil && image == nil && selection.isEmpty && !isEditable
    }
}

/// A web view that knows which tab it belongs to, so the menu can act on it.
@MainActor
final class PageWebView: WKWebView {
    /// What the page last said was under the pointer.
    var hit = PageHit()
    /// Open a URL in a new tab; the flag is whether to switch to it.
    var onOpenTab: ((URL, Bool) -> Void)?
    /// Save the page as a PDF, which the window does because it owns the
    /// save panel.
    var onSavePDF: (() -> Void)?

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)

        // A text field: WebKit's own menu is already the right one.
        guard !hit.isEditable else { return }

        if let link = hit.link, let url = URL(string: link) {
            // WebKit's item opens a window. This app has tabs.
            remove(.init("WKMenuItemIdentifierOpenLinkInNewWindow"), from: menu)
            var top: [NSMenuItem] = [
                item("Open Link in New Tab") { [weak self] in self?.onOpenTab?(url, false) },
                item("Open Link Here") { [weak self] in self?.load(URLRequest(url: url)) },
            ]
            // Copy Link is WebKit's when it has one, ours when it hasn't.
            if find(.init("WKMenuItemIdentifierCopyLink"), in: menu) == nil {
                top.append(item("Copy Link") { Clipboard.write(link) })
            }
            top.append(.separator())
            insert(top, atTopOf: menu)
        }

        if let image = hit.image, let url = URL(string: image) {
            var top: [NSMenuItem] = [
                item("Open Image in New Tab") { [weak self] in self?.onOpenTab?(url, false) }
            ]
            if find(.init("WKMenuItemIdentifierCopyImageURL"), in: menu) == nil {
                top.append(item("Copy Image Address") { Clipboard.write(image) })
            }
            top.append(.separator())
            insert(top, atTopOf: menu)
        }

        let selection = hit.selection.trimmingCharacters(in: .whitespacesAndNewlines)
        if !selection.isEmpty, let url = Address.search(selection) {
            let shown = selection.count > 30 ? selection.prefix(30) + "…" : selection[...]
            insert(
                [item("Search Google for “\(shown)”") { [weak self] in self?.onOpenTab?(url, true) }],
                atTopOf: menu
            )
        }

        if hit.isBarePage {
            // Back, Forward and Reload are already WebKit's. Put Save as PDF
            // after them, where the Electron build had it.
            let separator = NSMenuItem.separator()
            let save = item("Save as PDF…") { [weak self] in self?.onSavePDF?() }
            let inspect = find(.init("WKMenuItemIdentifierInspectElement"), in: menu)
            let at = inspect.flatMap { menu.index(of: $0) } ?? menu.items.count
            menu.insertItem(separator, at: max(0, at))
            menu.insertItem(save, at: max(0, at))
        }

        tidy(menu)
    }

    // MARK: - menu plumbing

    private func item(_ title: String, _ action: @escaping () -> Void) -> NSMenuItem {
        let made = NSMenuItem(title: title, action: #selector(MenuAction.fire), keyEquivalent: "")
        let target = MenuAction(action)
        made.target = target
        made.representedObject = target // the menu item is all that holds it
        return made
    }

    private func find(_ id: NSUserInterfaceItemIdentifier, in menu: NSMenu) -> NSMenuItem? {
        menu.items.first { $0.identifier == id }
    }

    private func remove(_ id: NSUserInterfaceItemIdentifier, from menu: NSMenu) {
        if let found = find(id, in: menu) { menu.removeItem(found) }
    }

    private func insert(_ items: [NSMenuItem], atTopOf menu: NSMenu) {
        for (offset, item) in items.enumerated() { menu.insertItem(item, at: offset) }
    }

    /// Drops a leading separator and any doubled one, the way the Electron
    /// build filtered its template.
    private func tidy(_ menu: NSMenu) {
        var index = 0
        var previousWasSeparator = true // so a separator first is dropped
        while index < menu.items.count {
            let isSeparator = menu.items[index].isSeparatorItem
            if isSeparator && previousWasSeparator {
                menu.removeItem(at: index)
                continue
            }
            previousWasSeparator = isSeparator
            index += 1
        }
        if let last = menu.items.last, last.isSeparatorItem { menu.removeItem(last) }
    }
}

/// Carries a closure for a menu item, since NSMenuItem wants a target and a
/// selector.
@MainActor
private final class MenuAction: NSObject {
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func fire() { action() }
}

enum Clipboard {
    static func write(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

// MARK: - what the page reports

enum PageMenu {
    static let handlerName = "myarcHit"

    /// Runs in every frame. WebKit tells us nothing about what was clicked,
    /// so the page keeps us posted: the nearest link and image to the
    /// pointer, whether it is in a field, and what is selected. Tracking
    /// `mouseover` rather than the right-click itself means the answer is
    /// already here when the menu is built, instead of racing it.
    static let script = """
    (function () {
      let last = '';
      function report(event) {
        const target = event.target;
        const element = target instanceof Element ? target : null;
        const link = element ? element.closest('a[href]') : null;
        const image = element ? element.closest('img[src], image[href]') : null;
        const field = element ? element.closest('input, textarea, [contenteditable=""], [contenteditable="true"]') : null;
        const editable =
          !!field &&
          !(field.tagName === 'INPUT' &&
            !['text', 'search', 'url', 'email', 'tel', 'password', 'number', ''].includes((field.type || '').toLowerCase()));
        const hit = {
          link: link ? link.href : null,
          image: image ? (image.currentSrc || image.src || image.getAttribute('href')) : null,
          selection: String(window.getSelection() || ''),
          editable: editable,
        };
        const encoded = JSON.stringify(hit);
        if (encoded === last) return;
        last = encoded;
        window.webkit.messageHandlers.\(handlerName).postMessage(hit);
      }
      // mouseover catches the pointer arriving on an element; contextmenu
      // catches a right-click that never moved, and keyboard-opened menus.
      document.addEventListener('mouseover', report, true);
      document.addEventListener('contextmenu', report, true);
      document.addEventListener('selectionchange', function () {
        if (document.activeElement) report({ target: document.activeElement });
      }, true);
    })();
    """
}

/// Takes the page's reports without the content controller holding on to the
/// tab, which would be a cycle.
@MainActor
final class PageHitRelay: NSObject, WKScriptMessageHandler {
    weak var view: PageWebView?

    func userContentController(
        _ controller: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard let body = message.body as? [String: Any] else { return }
        var hit = PageHit()
        hit.link = body["link"] as? String
        hit.image = body["image"] as? String
        hit.selection = body["selection"] as? String ?? ""
        hit.isEditable = body["editable"] as? Bool ?? false
        view?.hit = hit
    }
}
