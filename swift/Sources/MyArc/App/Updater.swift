import AppKit
import Security

// Updates from GitHub Releases.
//
// No Sparkle: that's a framework and a signing key to carry for something
// this app can do with one request. The releases API is asked what the
// latest tag is; if it's newer than this build, the matching .dmg is
// downloaded, checked, and put in place of this app, which then restarts
// into the new version.
//
// The check before anything is replaced is the part that matters. The
// downloaded app has to be signed by the same team as the app that is
// running, with a signature Apple's notary vouches for. An app that fails
// that is never copied anywhere: the disk image is handed to Finder
// instead, and you decide what to do with it. The same happens when the
// running app can't be replaced — installed somewhere read-only, say — so
// a failed install always leaves you holding the download rather than a
// half-written app.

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
                detail: "You're on \(currentVersion). MyArc will download it, replace itself and restart.",
                buttons: ["Install and Restart", "Later"],
                style: .informational,
                window: NSApp.keyWindow
            )
            guard answer.button == 0 else { return }
            notify("Downloading MyArc \(latest)…")
            await fetch(downloadURL, version: latest, notify)
        }
    }

    private func fetch(_ url: URL, version: String, _ notify: @escaping (String) -> Void) async {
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
        notify("Installing MyArc \(version)…")
        await install(target, version: version, notify)
    }

    // MARK: - putting the new app in place

    /// Mounts the disk image, checks what is inside it, and swaps it for
    /// this app. Anything that goes wrong hands the disk image to Finder
    /// and says why, which is what this used to do for every update.
    private func install(_ dmg: URL, version: String, _ notify: @escaping (String) -> Void) async {
        let here = Bundle.main.bundleURL
        guard here.pathExtension == "app" else {
            return handOver(dmg, "This build can't install itself", notify)
        }

        let mountPoint = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MyArcUpdate-" + UUID().uuidString)
        guard run("/usr/bin/hdiutil", [
            "attach", dmg.path, "-nobrowse", "-readonly", "-mountpoint", mountPoint.path,
        ]) else {
            return handOver(dmg, "Couldn't open the download", notify)
        }
        defer { run("/usr/bin/hdiutil", ["detach", mountPoint.path, "-quiet"]) }

        let inside = (try? FileManager.default.contentsOfDirectory(
            at: mountPoint, includingPropertiesForKeys: nil
        )) ?? []
        guard let fresh = inside.first(where: { $0.pathExtension == "app" }) else {
            return handOver(dmg, "The download had no app in it", notify)
        }
        guard trusts(fresh) else {
            return handOver(dmg, "That download isn't signed by MyArc — not installing it", notify)
        }

        // Staged beside the app being replaced, so the swap is a rename
        // within one volume rather than a copy that could half-finish.
        let staged = here.deletingLastPathComponent()
            .appendingPathComponent(".MyArc-" + version + ".app")
        try? FileManager.default.removeItem(at: staged)
        guard (try? FileManager.default.copyItem(at: fresh, to: staged)) != nil else {
            return handOver(dmg, "Couldn't write next to MyArc — install it yourself", notify)
        }
        guard (try? FileManager.default.replaceItem(
            at: here, withItemAt: staged, backupItemName: nil,
            options: [.usingNewMetadataOnly], resultingItemURL: nil
        )) != nil else {
            try? FileManager.default.removeItem(at: staged)
            return handOver(dmg, "Couldn't replace MyArc — install it yourself", notify)
        }

        try? FileManager.default.removeItem(at: dmg)
        restart(into: here)
    }

    /// True when the app at `url` is signed by the same team as this one,
    /// with a signature Apple's notary has stamped.
    private func trusts(_ url: URL) -> Bool {
        guard let mine = team(of: Bundle.main.bundleURL), !mine.isEmpty else { return false }
        var candidate: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &candidate) == errSecSuccess,
              let code = candidate
        else { return false }

        // The same two things Gatekeeper asks on a first launch: ours, and
        // notarised.
        let identifier = Bundle.main.bundleIdentifier ?? "com.xohnny.myarc"
        let rule = "anchor apple generic"
            + " and identifier \"\(identifier)\""
            + " and certificate leaf[subject.OU] = \"\(mine)\""
            + " and notarized"
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement
        else { return false }
        return SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    /// The team the app at `url` is signed by, or nil if it isn't signed.
    private func team(of url: URL) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(
            code, SecCSFlags(rawValue: kSecCSSigningInformation), &information
        ) == errSecSuccess, let dictionary = information as? [String: Any] else { return nil }
        return dictionary[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// Waits for this process to go, then opens whatever replaced it.
    private func restart(into app: URL) {
        let pid = ProcessInfo.processInfo.processIdentifier
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = [
            "-c",
            "while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done; /usr/bin/open \(quoted(app.path))",
        ]
        try? task.run()
        NSApp.terminate(nil)
    }

    /// The old way out: leave the disk image open in Finder and say why.
    private func handOver(_ dmg: URL, _ reason: String, _ notify: @escaping (String) -> Void) {
        NSWorkspace.shared.open(dmg)
        notify(reason)
    }

    @discardableResult
    private func run(_ tool: String, _ arguments: [String]) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: tool)
        task.arguments = arguments
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return false }
        task.waitUntilExit()
        return task.terminationStatus == 0
    }

    private func quoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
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
