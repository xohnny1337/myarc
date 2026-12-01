import WebKit

// Sites have to ask before using the camera, microphone or location. The
// answer can be remembered per site, separately in each space — the same
// `permissions` map the Electron build kept in bookmarks.json.

@MainActor
final class Permissions {
    static let shared = Permissions()

    enum Kind: String {
        case camera = "media:video"
        case microphone = "media:audio"
        case cameraAndMicrophone = "media:both"
        case location = "geolocation"

        var asks: String {
            switch self {
            case .camera: return "use your camera"
            case .microphone: return "use your microphone"
            case .cameraAndMicrophone: return "use your camera and microphone"
            case .location: return "know your location"
            }
        }

        var name: String {
            switch self {
            case .camera: return "Camera"
            case .microphone: return "Microphone"
            case .cameraAndMicrophone: return "Camera and microphone"
            case .location: return "Location"
            }
        }

        /// What's written down. Camera and microphone asked for together are
        /// still two answers, so each can be changed on its own.
        var keys: [String] {
            self == .cameraAndMicrophone ? [Kind.camera.rawValue, Kind.microphone.rawValue] : [rawValue]
        }
    }

    var store: Store?
    var window: () -> NSWindow? = { nil }

    /// One prompt at a time per site and permission, however often it asks.
    private var pending: [String: Task<WKPermissionDecision, Never>] = [:]

    func decide(kind: Kind, origin: WKSecurityOrigin, spaceID: String) async -> WKPermissionDecision {
        let origin = "\(origin.protocol)://\(origin.host)" + (origin.port == 0 ? "" : ":\(origin.port)")
        guard let store, let space = store.space(spaceID) else { return .deny }

        let saved = space.permissions?[origin] ?? [:]
        if kind.keys.contains(where: { saved[$0] == false }) { return .deny }
        if kind.keys.allSatisfy({ saved[$0] == true }) { return .grant }

        let id = "\(spaceID) \(origin) \(kind.rawValue)"
        if let running = pending[id] { return await running.value }
        let task = Task { @MainActor () -> WKPermissionDecision in
            await prompt(kind: kind, origin: origin, space: space)
        }
        pending[id] = task
        let decision = await task.value
        pending.removeValue(forKey: id)
        return decision
    }

    private func prompt(kind: Kind, origin: String, space: Space) async -> WKPermissionDecision {
        let host = URL(string: origin)?.host() ?? origin
        let manySpaces = (store?.data.spaces.count ?? 1) > 1
        let answer = await Dialogs.ask(
            message: "\(host) wants to \(kind.asks)",
            detail: manySpaces ? "In the “\(space.name)” space." : nil,
            buttons: ["Allow", "Block"],
            remember: "Remember my choice for this site",
            style: .informational,
            window: window()
        )
        let allowed = answer.button == 0
        if answer.remembered { remember(kind.keys, origin: origin, space: space, allowed: allowed) }
        return allowed ? .grant : .deny
    }

    private func remember(_ keys: [String], origin: String, space: Space, allowed: Bool) {
        var all = space.permissions ?? [:]
        var site = all[origin] ?? [:]
        keys.forEach { site[$0] = allowed }
        all[origin] = site
        space.permissions = all
        store?.save()
    }

    /// For the site menu: what this site was allowed or blocked here.
    func list(spaceID: String, url: String?) -> [(key: String, name: String, allowed: Bool)] {
        guard let store, let space = store.space(spaceID),
              let url = URL(string: url ?? ""), let host = url.host(), let scheme = url.scheme
        else { return [] }
        let origin = "\(scheme)://\(host)" + ((url.port.map { ":\($0)" }) ?? "")
        return (space.permissions?[origin] ?? [:]).map { key, allowed in
            let name = Kind(rawValue: key)?.name ?? key
            return (key, name, allowed)
        }.sorted { $0.name < $1.name }
    }

    func reset(spaceID: String, url: String?) {
        guard let store, let space = store.space(spaceID),
              let url = URL(string: url ?? ""), let host = url.host(), let scheme = url.scheme
        else { return }
        let origin = "\(scheme)://\(host)" + ((url.port.map { ":\($0)" }) ?? "")
        space.permissions?.removeValue(forKey: origin)
        store.save()
    }
}
