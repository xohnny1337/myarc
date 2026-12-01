import WebKit

// What takes pages away again.
//
// Two things ask for it. A timer, which every minute looks for tabs nobody
// has touched in a while and discards them; and the system, which says when
// memory is short and gets every background tab discarded at once.
//
// A tab that is on screen is never a candidate, nor is one playing audio or
// video or holding the camera. Everything else keeps its place in the
// sidebar and loses only the WebContent process behind it, which is the
// whole point: that process is the expensive thing, not the row.

@MainActor
final class Reaper {
    static let shared = Reaper()

    /// Every tab in every window. The app fills this in.
    var allTabs: () -> [Tab] = { [] }
    /// Tabs that must keep their page: the active one, and anything in a
    /// pane of a split.
    var onScreen: () -> Set<UUID> = { [] }
    /// Told after a sweep, so the sidebar can redraw the rows it dimmed.
    var onSwept: (() -> Void)?

    /// How long a tab has to go untouched. Zero turns the timer off; the
    /// memory-pressure source still works.
    var idleMinutes: Double = Reaper.defaultIdleMinutes
    static let defaultIdleMinutes: Double = 30

    private var timer: Timer?
    private var pressure: DispatchSourceMemoryPressure?
    private var sweeping = false

    private init() {}

    func start() {
        stop()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sweep(everything: false) }
        }
        watchPressure()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        pressure?.cancel()
        pressure = nil
    }

    /// The system saying memory is short. Warning takes every background
    /// page; critical also throws away what WebKit and we were caching.
    private func watchPressure() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated {
                let critical = source.data.contains(.critical)
                self.sweep(everything: true)
                Favicons.shared.drop()
                if critical { Task { await Profiles.purgeCaches() } }
            }
        }
        source.resume()
        pressure = source
    }

    /// `everything` ignores how long a tab has been idle: under memory
    /// pressure every background page goes, however recently it was used.
    func sweep(everything: Bool) {
        guard !sweeping else { return }
        let interval = idleMinutes * 60
        guard everything || interval > 0 else { return }

        let safe = onScreen()
        let candidates = allTabs().filter { tab in
            guard tab.isLive, !safe.contains(tab.id) else { return false }
            return everything || tab.isIdle(for: interval)
        }
        guard !candidates.isEmpty else { return }

        sweeping = true
        Task { @MainActor in
            defer { sweeping = false }
            var took = false
            for tab in candidates where await !tab.isBusy() {
                tab.unload()
                took = true
            }
            if took { onSwept?() }
        }
    }
}
