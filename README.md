# MyArc

A minimal WebKit browser for macOS, written in Swift after Arc's sidebar. It has a favorites grid, nested bookmark folders, and spaces that keep work and personal accounts apart.

It uses the WebKit already in macOS — the engine Safari runs on — so there is no second copy of Chromium to download, update and keep in memory: about 2 MB on disk, and one process.

## Download

| Platform | Download |
| --- | --- |
| macOS (Apple Silicon) | [MyArc-mac-arm64.dmg](https://github.com/xohnny1337/myarc/releases/latest/download/MyArc-mac-arm64.dmg) |
| macOS (Intel) | [MyArc-mac-x64.dmg](https://github.com/xohnny1337/myarc/releases/latest/download/MyArc-mac-x64.dmg) |

These links always point to the newest build. Older versions are on the [Releases](https://github.com/xohnny1337/myarc/releases) page. The app is signed and notarized by Apple.

## Features

- **Sidebar**: favorites as a grid of icons, bookmarks in folders you can nest, and your open tabs below. Drag to reorder, pin, or move items into folders. Drag the sidebar's edge to resize it.
- **Spaces**: each space is its own profile, with its own favorites, folders, tabs, history and sign-ins. You can be signed in to a work Google account in one space and a personal one in another. Switch spaces from the footer or by swiping sideways with two fingers over the sidebar.
- **Incognito**: <kbd>⇧⌘N</kbd> opens a temporary space with only tabs. It keeps no history and stores nothing on disk, and everything in it is gone once you leave it.
- **Command bar**: <kbd>⌘T</kbd> and <kbd>⌘L</kbd> open it. Type to search your open tabs, bookmarks and history, or enter an address or a search.
- **Developer Mode**: turned on per site from the site menu. It shows an address bar above the page that you can edit, and a button that opens Chrome's inspector docked next to the page.
- **Tab restore**: each space reopens the tabs you had open when you quit. Restored tabs load when you open them.
- **Ad and tracker blocking**: built in, using the same filter lists as uBlock Origin. Turn it off for a site from the site menu.
- **Find in page**: <kbd>⌘F</kbd>, then <kbd>⌘G</kbd> / <kbd>⇧⌘G</kbd> for the next or previous match.
- **Import from Arc**: File > Import from Arc… lets you pick which spaces, folders and tabs to bring over.
- **Clear browsing data**: per space or per site, and clear history from the last 24 hours, 7 days, or all time.
- **Default browser**: MyArc > Set as Default Browser… makes links from other apps open in MyArc.
- **Auto-update**: new versions download in the background, and the sidebar offers to restart into them.
- **Permissions**: sites have to ask before using your camera, microphone, location, notifications or clipboard. You can have your answer remembered per site, separately in each space.
- **Dark theme** throughout.

## Keyboard shortcuts

| Shortcut | Action |
| --- | --- |
| <kbd>⌘T</kbd> | New tab (command bar) |
| <kbd>⌘L</kbd> | Edit the current address |
| <kbd>⌘W</kbd> | Close tab |
| <kbd>⌘F</kbd> | Find in page |
| <kbd>⌘G</kbd> / <kbd>⇧⌘G</kbd> | Next / previous match |
| <kbd>⌘S</kbd> | Show or hide the sidebar |
| <kbd>⇧⌘C</kbd> | Copy the current URL |
| <kbd>⇧⌘N</kbd> | New incognito space |
| <kbd>⌥⌘N</kbd> | New folder |
| <kbd>⌘D</kbd> / <kbd>⇧⌘D</kbd> | Pin tab / add tab to favorites |
| <kbd>⌘1</kbd>–<kbd>⌘9</kbd> | Open favorites 1–9 |
| <kbd>⌘[</kbd> / <kbd>⌘]</kbd> | Back / forward |
| <kbd>⌘R</kbd> / <kbd>⇧⌘R</kbd> | Reload / hard reload (skips the cache) |
| <kbd>⌥⌘I</kbd> | Inspector |
| <kbd>⌘P</kbd> | Save the page as a PDF |
| <kbd>⇧⌘⌫</kbd> | Clear browsing data |

## Development

You need Xcode 16.3 or later, and macOS 15.4 or later to run it.

```bash
cd swift
./scripts/bundle.sh debug   # builds build/MyArc.app
open build/MyArc.app
```

`./scripts/smoke-test.sh` builds it and checks the things that are easy to
believe are working when they aren't: that the window draws, that a page
loads, that the ad blocker blocks, and that two windows keep their own
spaces and tabs.

`swift/README.md` has the rest: what the rewrite changed, how the pieces fit
together, and what is still rough.

| Path | Contents |
| --- | --- |
| `main.js` | Starts the app |
| `lib/browser.js` | Window, tabs, spaces, incognito |
| `lib/menu.js` | App menu |
| `lib/store.js` | Bookmarks and spaces (`bookmarks.json`) |
| `lib/history.js` | Browsing history, one file per space |
| `lib/permissions.js` | Permission prompts |
| `lib/google-signin.js` | Workarounds that let Google sign-in work |
| `lib/adblock.js` | Ad and tracker blocking |
| `lib/arc-import.js` | Import from Arc |
| `lib/updater.js` | Auto-update from GitHub Releases |
| `renderer/` | Sidebar, command bar, find bar and import UI |

Data lives in `~/Library/Application Support/MyArc`.

## Releases

Every push to `main` runs [`.github/workflows/release.yml`](.github/workflows/release.yml). It builds the macOS app for Apple Silicon and Intel, signs and notarizes each one, and publishes them as release `v1.0.<run number>`. To push without making a release, put `[skip ci]` in the commit message.

The macOS build is signed and notarized using these repository secrets:

| Secret | Contents |
| --- | --- |
| `MAC_CERT_P12_BASE64` | Developer ID Application certificate (.p12, base64) |
| `MAC_CERT_PASSWORD` | Password for the .p12 |
| `APPLE_API_KEY_P8` | App Store Connect API key (.p8) |
| `APPLE_API_KEY_ID` | That key's ID |
| `APPLE_API_ISSUER` | App Store Connect issuer ID |

Without these secrets, the macOS build still works. It's ad-hoc signed and not notarized, so macOS asks users to confirm the first time they open it.

## Known limitations

- **No Safe Browsing.** There are no warnings for phishing or malware sites.
- **Only the installed app auto-updates** and can be set as the default browser. A build you run from `swift/build` does neither.
