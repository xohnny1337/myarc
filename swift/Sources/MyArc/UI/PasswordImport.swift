import AppKit

// "Import Passwords…": pick a browser on this Mac, let macOS ask once about
// that browser's encryption key, and put what comes back in the keychain
// under MyArc's own name.
//
// The reading is done off the main thread — it copies a database, opens it,
// and decrypts every row — and only the counting comes back.

@MainActor
enum PasswordImport {
    static func run(from window: NSWindow?, done: @escaping () -> Void) {
        let sources = ChromiumImport.installed()
        guard !sources.isEmpty else {
            let present = ChromiumImport.known.filter(\.appInstalled).map(\.name)
            say(
                "No browser with saved passwords was found on this Mac.",
                detail: present.isEmpty
                    ? "MyArc can import from Arc, Chrome, Dia, Brave and Edge."
                    : "\(list(present)) \(present.count == 1 ? "is" : "are") installed, but no profile with "
                      + "saved passwords was found in \(present.count == 1 ? "its" : "their") data folder.",
                in: window
            )
            return
        }

        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 220, height: 25))
        picker.addItems(withTitles: sources.map(\.name))

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Import saved passwords"
        alert.informativeText = """
        The passwords are copied into the macOS keychain under MyArc's own name. \
        macOS asks once for the other browser's encryption key — choose Allow when it does. \
        Nothing is written to the other browser.
        """
        alert.accessoryView = picker
        alert.addButton(withTitle: "Import")
        alert.addButton(withTitle: "Cancel")

        answer(alert, in: window) { response in
            guard response == .alertFirstButtonReturn,
                  let source = sources[safe: picker.indexOfSelectedItem] else { return }
            start(source, from: window, done: done)
        }
    }

    private static func start(_ source: ChromiumImport.Source, from window: NSWindow?, done: @escaping () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome: Result<(saved: Int, failed: Int, found: ChromiumImport.Found), Error>
            do {
                outcome = .success(try ChromiumImport.take(source))
            } catch {
                outcome = .failure(error)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    switch outcome {
                    case .failure(let error):
                        say(
                            "Couldn't import from \(source.name).",
                            detail: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription,
                            in: window
                        )
                    case .success(let result):
                        report(source, result, in: window)
                        done()
                    }
                }
            }
        }
    }

    private static func report(
        _ source: ChromiumImport.Source,
        _ result: (saved: Int, failed: Int, found: ChromiumImport.Found),
        in window: NSWindow?
    ) {
        var notes: [String] = []
        if result.failed > 0 {
            notes.append("\(result.failed) couldn't be written to the keychain.")
        }
        if result.found.undecrypted > 0 {
            notes.append("\(result.found.undecrypted) didn't decrypt with the key \(source.name) gave us — "
                         + "those are kept in a format MyArc can't read.")
        }
        if result.found.skipped > 0 {
            notes.append("\(result.found.skipped) were for something other than a website (an app's sign-in, say) "
                         + "and were left behind.")
        }
        if result.saved == 0 && notes.isEmpty {
            say("\(source.name) has no saved passwords to import.", detail: nil, in: window)
            return
        }
        say(
            result.saved == 1
                ? "Imported 1 password from \(source.name)."
                : "Imported \(result.saved) passwords from \(source.name).",
            detail: notes.isEmpty ? nil : notes.joined(separator: "\n"),
            in: window
        )
    }

    private static func list(_ names: [String]) -> String {
        guard names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
    }

    private static func say(_ message: String, detail: String?, in window: NSWindow?) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = message
        if let detail { alert.informativeText = detail }
        alert.addButton(withTitle: "OK")
        answer(alert, in: window) { _ in }
    }

    private static func answer(
        _ alert: NSAlert,
        in window: NSWindow?,
        _ done: @escaping (NSApplication.ModalResponse) -> Void
    ) {
        guard let window, window.isVisible else {
            done(alert.runModal())
            return
        }
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated { done(response) }
        }
    }
}
