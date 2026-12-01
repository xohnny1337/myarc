import AppKit

// Updates from GitHub Releases.
//
// No Sparkle: that's a framework and a signing key to carry for something
// this app can do with one request. The releases API is asked what the
// latest tag is; if it's newer than this build, the matching .dmg is
// downloaded and opened, and you drag it over as you did the first time.
// Nothing is installed behind your back.

@MainActor
final class Updater {
    static let shared = Updater()

    private let repository = "xohnny1337/myarc"
    private let checkEvery: TimeInterval = 4 * 60 * 60
    private var timer: Timer?
    private var checking = false

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    func start(_ notify: @escaping (String) -> Void) {
        guard Bundle.main.bundleIdentifier != nil, !isRunningFromSource else { return }
        check(byUser: false, notify)
        timer = Timer.scheduledTimer(withTimeInterval: checkEvery, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check(byUser: false, notify) }
        }
    }

    /// `swift run` has no bundle to replace, so it never offers.
    private var isRunningFromSource: Bool {
        !Bundle.main.bundlePath.hasSuffix(".app")
    }

    func check(byUser: Bool, _ notify: @escaping (String) -> Void) {
        if isRunningFromSource {
            if byUser { notify("Updates only work in the installed app") }
            return
        }
        guard !checking else { return }
        checking = true

        Task { @MainActor in
            defer { checking = false }
            guard let url = URL(string: "https://api.github.com/repos/\(repository)/releases/latest") else { return }
            var request = URLRequest(url: url)
            request.timeoutInterval = 30
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")

            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let tag = json["tag_name"] as? String
            else {
                if byUser { notify("Couldn't check for updates") }
                return
            }

            let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            guard isNewer(latest, than: currentVersion) else {
                if byUser { notify("MyArc is up to date") }
                return
            }

            // Prefer the build for this Mac's architecture.
            #if arch(arm64)
            let wanted = "arm64"
            #else
            let wanted = "x64"
            #endif
            let assets = (json["assets"] as? [[String: Any]]) ?? []
            let dmgs = assets.compactMap { $0["browser_download_url"] as? String }.filter { $0.hasSuffix(".dmg") }
            guard let download = dmgs.first(where: { $0.contains(wanted) }) ?? dmgs.first,
                  let downloadURL = URL(string: download)
            else {
                notify("MyArc \(latest) is out, but has no download for this Mac")
                return
            }

            let answer = await Dialogs.ask(
                message: "MyArc \(latest) is available",
                detail: "You're on \(currentVersion). The download opens in Finder; drag MyArc over the old one.",
                buttons: ["Download", "Later"],
                style: .informational,
                window: NSApp.keyWindow
            )
            guard answer.button == 0 else { return }
            notify("Downloading MyArc \(latest)…")
            await fetch(downloadURL, notify)
        }
    }

    private func fetch(_ url: URL, _ notify: @escaping (String) -> Void) async {
        guard let (temporary, _) = try? await URLSession.shared.download(from: url) else {
            notify("The download failed")
            return
        }
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let target = downloads.appendingPathComponent(url.lastPathComponent)
        try? FileManager.default.removeItem(at: target)
        guard (try? FileManager.default.moveItem(at: temporary, to: target)) != nil else {
            notify("Couldn't save the download")
            return
        }
        NSWorkspace.shared.open(target)
        notify("Downloaded to your Downloads folder")
    }

    /// Compares dotted versions a piece at a time.
    private func isNewer(_ candidate: String, than current: String) -> Bool {
        let left = candidate.split(separator: ".").map { Int($0) ?? 0 }
        let right = current.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(left.count, right.count) {
            let a = left[safe: index] ?? 0
            let b = right[safe: index] ?? 0
            if a != b { return a > b }
        }
        return false
    }
}
