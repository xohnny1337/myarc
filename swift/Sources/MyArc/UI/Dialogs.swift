import AppKit

// The sheets a page or the app puts up. Every one says which host is asking,
// so a page can't pass its dialog off as the browser's.

@MainActor
enum Dialogs {
    private static func sheet(_ message: String, host: String?) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = host.map { $0.isEmpty ? "This page says" : "\($0) says" } ?? "This page says"
        alert.informativeText = message
        return alert
    }

    static func alert(_ message: String, host: String?, window: NSWindow?) async {
        let sheet = sheet(message, host: host)
        sheet.addButton(withTitle: "OK")
        await run(sheet, in: window)
    }

    static func confirm(_ message: String, host: String?, window: NSWindow?) async -> Bool {
        let sheet = sheet(message, host: host)
        sheet.addButton(withTitle: "OK")
        sheet.addButton(withTitle: "Cancel")
        return await run(sheet, in: window) == .alertFirstButtonReturn
    }

    static func prompt(_ message: String, defaultText: String?, host: String?, window: NSWindow?) async -> String? {
        let sheet = sheet(message, host: host)
        sheet.addButton(withTitle: "OK")
        sheet.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = defaultText ?? ""
        sheet.accessoryView = field
        let response = await run(sheet, in: window)
        return response == .alertFirstButtonReturn ? field.stringValue : nil
    }

    /// A question of the browser's own, with a "remember this" tick.
    static func ask(
        message: String,
        detail: String?,
        buttons: [String],
        remember: String? = nil,
        style: NSAlert.Style = .warning,
        window: NSWindow?
    ) async -> (button: Int, remembered: Bool) {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = message
        if let detail { alert.informativeText = detail }
        buttons.forEach { alert.addButton(withTitle: $0) }
        if let remember {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = remember
            alert.suppressionButton?.state = .on
        }
        let response = await run(alert, in: window)
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return (index, alert.suppressionButton?.state == .on)
    }

    private static func run(_ alert: NSAlert, in window: NSWindow?) async -> NSApplication.ModalResponse {
        guard let window, window.isVisible else { return alert.runModal() }
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { response in
                continuation.resume(returning: response)
            }
        }
    }
}
