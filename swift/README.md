# MyArc, in Swift

The same browser, on WebKit instead of Chromium. No bundled engine, one
process, and the window drawn in AppKit.

Measured on this Mac, same bookmarks, same restored session:

| | Swift | Electron |
| --- | --- | --- |
| On disk | **1.9 MB** | 266 MB |
| Memory, idle | **103 MB** | 183 MB |
| Processes | **1** | 16 |

## Building

Needs Xcode 16.3 or later and macOS 15.4 or later (`WKWebExtension`, which
Chrome extensions need, arrived in 15.4).

```bash
cd swift && ./scripts/bundle.sh
```

That writes `build/MyArc.app`, ad-hoc signed, ready to run. `./scripts/bundle.sh debug`
is the faster build. `swift build` alone compiles without making a bundle.

To check it still works:

```bash
cd swift && ./scripts/smoke-test.sh
```

## What carries over

It reads the Electron build's own files, so an existing install keeps its
sidebar: `bookmarks.json` (spaces, favorites, nested folders), `session.json`
(open tabs) and `history*.json`, all in `~/Library/Application Support/MyArc`.
Both the packaged and the `npm start` folder are checked.

Sign-ins do not carry over. Those were Chromium's cookies; WebKit keeps its
own, so every space starts signed out once.

## What's new

- **Split view.** ⌥⌘S puts the next tab beside this one, up to four side by
  side. Drag the gaps to resize, ⌃⌘S flips between columns and rows, ⌥⌘W
  closes a pane and keeps the tab. The outlined pane is the one the keys go to.
- **Ads stopped before the page loads.** A `WKContentRuleList` is enforced
  inside WebKit's networking, so a blocked request is never made — no
  JavaScript in the page, no request passing through the app. A built-in list
  of ad and tracking domains is compiled at launch and works offline;
  EasyList and EasyPrivacy are fetched, converted and compiled on top of it
  (~120,000 rules), refreshed every three days.
- **Chrome extensions.** Paste a Chrome Web Store link or id, or point at an
  unpacked folder. A `.crx` is checked the way Chrome checks it — the public
  key in the signed header has to hash to the id that was asked for, and sign
  the zip that came with it — then unpacked and handed to WebKit.

## What changed because the engine changed

- **Google sign-in just works.** The Electron build had to pretend to be
  Firefox on `accounts.google.com`, strip Chromium APIs, and disable passkeys.
  WebKit *is* Safari's engine, so there is nothing to pretend; that whole file
  is gone, and passkeys go through the Mac's own sheet.
- **Swipe back and forward** is WebKit's own gesture, one line, instead of the
  wheel-event tracking in `tab-preload.js`.
- **Find in page** says whether there was a match, not how many. WebKit's find
  API doesn't count them.
- **The inspector** is Safari's Web Inspector, in its own window, not docked
  beside the page. Right-click › Inspect Element always works; the Developer
  Mode button asks WebKit's private inspector object and says so plainly if
  that ever stops working.
- **Updates** download the new `.dmg` and open it, rather than installing
  themselves. Sparkle would be a framework and a signing key for something one
  request does.

## Shape of the code

```
Sources/MyArc/
  App/          launch, menu bar, updates, --snapshot and --selftest
  Model/        bookmarks and spaces, history, session, Arc import
  Browser/      window, tabs, profiles, blocker, filters, extensions, CRX
  UI/           sidebar, command bar, find bar, split stage, icons
```

`Model` knows nothing about AppKit, `Browser` owns the WebKit side, and `UI`
draws. The window is `BrowserWindow`, which is what the menus and the sidebar
both talk to.

## Flags

```bash
MyArc https://example.com              open a URL on launch
MyArc --split <url> <url>              open them side by side
MyArc --snapshot out.png 6             save a picture of the window, then quit
MyArc --selftest                       check the blocker and the wiring
```

## Rough edges

- **Converting the filter lists costs ~680 MB for about a minute**, every
  three days, when EasyList is refetched. Most of that is WebKit's own rule
  compiler. Day to day the app sits at ~100 MB. Doing the conversion in a
  short-lived helper process would hand the memory straight back.
- **Favorites don't reorder by dragging yet.** Dragging works in the folder
  tree and the tab list; the favorites grid is click and context menu only.
- **Renaming is a dialog, not an inline field.**
- **Extensions get the permissions their manifest asks for**, without a
  prompt. Fine for extensions you chose; worth a consent sheet before this is
  handed to anyone else.
- **Complicated extensions may not work.** WebKit implements the extension
  APIs; it does not implement Chrome's quirks, and the reference browser
  carries thousands of lines of shims for the gap. None of that is here.
- **One window.** ⌘N isn't wired up.
