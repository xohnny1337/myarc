import AppKit

// The menu bar, and with it every keyboard shortcut. Same keys as the
// Electron build, plus split view on ⌥⌘S.

@MainActor
final class MainMenu {
    private unowned let app: AppDelegate

    init(app: AppDelegate) {
        self.app = app
    }

    func build(favorites: [Node], spaces: [String]) -> NSMenu {
        let root = NSMenu()

        // MyArc
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About MyArc", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        item(appMenu, "Check for Updates…", #selector(AppDelegate.checkForUpdates))
        item(appMenu, "Set as Default Browser…", #selector(AppDelegate.setDefaultBrowser))
        appMenu.addItem(.separator())
        item(appMenu, "Passwords…", #selector(AppDelegate.showPasswords))
        item(appMenu, "Import Passwords…", #selector(AppDelegate.importPasswords))
        appMenu.addItem(.separator())
        item(appMenu, "Add Extension…", #selector(AppDelegate.addExtension))
        item(appMenu, "Extensions…", #selector(AppDelegate.manageExtensions))
        item(appMenu, "Update Filter Lists", #selector(AppDelegate.updateFilterLists))
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Services", action: nil, keyEquivalent: "").submenu = NSMenu()
        NSApp.servicesMenu = appMenu.items.last?.submenu
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide MyArc", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit MyArc", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        attach(root, "MyArc", appMenu)

        // File
        let file = NSMenu()
        item(file, "New Window", #selector(AppDelegate.newWindow), "n")
        item(file, "New Tab", #selector(AppDelegate.newTab), "t")
        item(file, "Reopen Closed Tab", #selector(AppDelegate.reopenClosedTab), "t", [.command, .shift])
        item(file, "Open Location", #selector(AppDelegate.openLocation), "l")
        item(file, "New Incognito Space", #selector(AppDelegate.newIncognito), "n", [.command, .shift])
        item(file, "Copy URL", #selector(AppDelegate.copyURL), "c", [.command, .shift])
        item(file, "Copy URL as Markdown", #selector(AppDelegate.copyURLAsMarkdown), "c", [.command, .option, .shift])
        item(file, "Import from Arc…", #selector(AppDelegate.importFromArc))
        item(file, "Save as PDF…", #selector(AppDelegate.savePDF), "p")
        file.addItem(.separator())
        item(file, "Close Tab", #selector(AppDelegate.closeTab), "w")
        item(file, "Clear Unpinned Tabs", #selector(AppDelegate.clearTabs), "k", [.command, .shift])
        attach(root, "File", file)

        // Edit
        let edit = NSMenu()
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        let match = edit.addItem(
            withTitle: "Paste and Match Style",
            action: #selector(NSTextView.pasteAsPlainText(_:)), keyEquivalent: "v"
        )
        match.keyEquivalentModifierMask = [.command, .option, .shift]
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        item(edit, "Find…", #selector(AppDelegate.find), "f")
        item(edit, "Find Next", #selector(AppDelegate.findNext), "g")
        item(edit, "Find Previous", #selector(AppDelegate.findPrevious), "g", [.command, .shift])
        attach(root, "Edit", edit)

        // View
        let view = NSMenu()
        item(view, "Toggle Sidebar", #selector(AppDelegate.toggleSidebar), "s")
        view.addItem(.separator())
        item(view, "Split Current Page", #selector(AppDelegate.splitPage), "s", [.command, .option])
        item(view, "Close Pane", #selector(AppDelegate.closePane), "w", [.command, .option])
        item(view, "Flip Split", #selector(AppDelegate.flipSplit), "s", [.command, .control])
        view.addItem(.separator())
        item(view, "Reload", #selector(AppDelegate.reload), "r")
        item(view, "Hard Reload", #selector(AppDelegate.hardReload), "r", [.command, .shift])
        item(view, "Back", #selector(AppDelegate.goBack), "[")
        item(view, "Forward", #selector(AppDelegate.goForward), "]")
        view.addItem(.separator())
        item(view, "Zoom In", #selector(AppDelegate.zoomIn), "+")
        item(view, "Zoom Out", #selector(AppDelegate.zoomOut), "-")
        item(view, "Actual Size", #selector(AppDelegate.resetZoom), "0")
        view.addItem(.separator())
        item(view, "Inspector", #selector(AppDelegate.toggleInspector), "i", [.command, .option])
        view.addItem(.separator())
        let fullScreen = view.addItem(
            withTitle: "Enter Full Screen",
            action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f"
        )
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        attach(root, "View", view)

        // Bookmarks
        let bookmarks = NSMenu()
        item(bookmarks, "Pin Tab", #selector(AppDelegate.pinTab), "d")
        item(bookmarks, "Add Tab to Favorites", #selector(AppDelegate.favoriteTab), "d", [.command, .shift])
        item(bookmarks, "New Folder", #selector(AppDelegate.newFolder), "n", [.command, .option])
        if !favorites.isEmpty {
            bookmarks.addItem(.separator())
            // The first nine favorites, on ⌘1–⌘9.
            for (index, favorite) in favorites.prefix(9).enumerated() {
                let entry = item(
                    bookmarks,
                    favorite.label.isEmpty ? (favorite.url ?? "Favorite") : favorite.label,
                    #selector(AppDelegate.openFavorite(_:)),
                    "\(index + 1)"
                )
                entry.tag = index
            }
        }
        attach(root, "Bookmarks", bookmarks)

        // History
        let history = NSMenu()
        item(history, "Clear Browsing History…", #selector(AppDelegate.clearHistory))
        item(history, "Clear Browsing Data…", #selector(AppDelegate.clearBrowsingData), "\u{8}", [.command, .shift])
        attach(root, "History", history)

        // Spaces — Arc's own keys for getting about without the mouse.
        let spacesMenu = NSMenu()
        item(spacesMenu, "Previous Space", #selector(AppDelegate.previousSpace),
             String(UnicodeScalar(NSLeftArrowFunctionKey)!), [.command, .option])
        item(spacesMenu, "Next Space", #selector(AppDelegate.nextSpace),
             String(UnicodeScalar(NSRightArrowFunctionKey)!), [.command, .option])
        if !spaces.isEmpty {
            spacesMenu.addItem(.separator())
            // The first nine spaces, on ⌃1–⌃9. ⌘1–⌘9 is already favorites.
            for (index, name) in spaces.prefix(9).enumerated() {
                let entry = item(
                    spacesMenu,
                    name.isEmpty ? "Space \(index + 1)" : name,
                    #selector(AppDelegate.focusSpace(_:)),
                    "\(index + 1)",
                    [.control]
                )
                entry.tag = index
            }
        }
        spacesMenu.addItem(.separator())
        item(spacesMenu, "Previous Tab", #selector(AppDelegate.previousTab),
             String(UnicodeScalar(NSUpArrowFunctionKey)!), [.command, .option])
        item(spacesMenu, "Next Tab", #selector(AppDelegate.nextTab),
             String(UnicodeScalar(NSDownArrowFunctionKey)!), [.command, .option])
        item(spacesMenu, "Last Used Tab", #selector(AppDelegate.toggleRecentTab), "\t", [.control])
        spacesMenu.addItem(.separator())
        item(spacesMenu, "Focus Left Pane", #selector(AppDelegate.focusPane(_:)), "1", [.control, .shift]).tag = 0
        item(spacesMenu, "Focus Right Pane", #selector(AppDelegate.focusPane(_:)), "2", [.control, .shift]).tag = 1
        attach(root, "Spaces", spacesMenu)

        // Window
        let windowMenu = NSMenu()
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        attach(root, "Window", windowMenu)
        NSApp.windowsMenu = windowMenu

        return root
    }

    @discardableResult
    private func item(
        _ menu: NSMenu,
        _ title: String,
        _ action: Selector,
        _ key: String = "",
        _ modifiers: NSEvent.ModifierFlags = [.command]
    ) -> NSMenuItem {
        let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
        if !key.isEmpty { entry.keyEquivalentModifierMask = modifiers }
        entry.target = app
        return entry
    }

    private func attach(_ root: NSMenu, _ title: String, _ submenu: NSMenu) {
        let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        holder.submenu = submenu
        root.addItem(holder)
    }
}
