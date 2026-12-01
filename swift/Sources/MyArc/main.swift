import AppKit

// No storyboard, no nib: the app is put together in code, which is why it
// starts in a few milliseconds.

MainActor.assumeIsolated {
    let delegate = AppDelegate()
    let application = NSApplication.shared
    application.delegate = delegate
    application.setActivationPolicy(.regular)
    // Held until the process ends; the delegate owns everything else.
    withExtendedLifetime(delegate) { application.run() }
}
