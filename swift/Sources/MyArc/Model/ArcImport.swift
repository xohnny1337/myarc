import Foundation

// Reads Arc's sidebar into MyArc spaces:
//   Arc space title    -> space name
//   Arc "pinned" area  -> folders and bookmarks
//   Arc favorites      -> favorites (Arc keeps them per profile, so every
//                         space on that profile gets them)
// Arc's unpinned tabs are temporary, like MyArc's tab list, and aren't
// imported. Sign-ins can't be: each space starts signed out.

enum ArcImport {
    struct ArcSpace {
        var name: String
        var favorites: [Node]
        var pinned: [Node]
    }

    enum Trouble: LocalizedError {
        case missing, unreadable

        var errorDescription: String? {
            switch self {
            case .missing: return "Arc isn't installed on this Mac, or it has never been opened."
            case .unreadable: return "Arc's sidebar file exists but isn't in a format MyArc understands."
            }
        }
    }

    static var sidebarFile: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Arc/StorableSidebar.json")
    }

    /// Arc stores several maps as flat [key, value, key, value, …] lists.
    private static func pairs(_ list: [Any]?) -> [(Any, Any)] {
        guard let list else { return [] }
        var out: [(Any, Any)] = []
        var index = 0
        while index + 1 < list.count {
            out.append((list[index], list[index + 1]))
            index += 2
        }
        return out
    }

    private static func isWebURL(_ url: Any?) -> Bool {
        guard let url = url as? String else { return false }
        return url.range(of: "^https?://", options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func read(_ file: URL? = nil) throws -> [ArcSpace] {
        let file = file ?? sidebarFile
        guard FileManager.default.fileExists(atPath: file.path) else { throw Trouble.missing }
        guard let data = try? Data(contentsOf: file),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let sidebar = json["sidebar"] as? [String: Any],
              let containers = sidebar["containers"] as? [[String: Any]],
              let container = containers.first(where: { $0["spaces"] is [Any] && $0["items"] is [Any] })
        else { throw Trouble.unreadable }

        var items: [String: [String: Any]] = [:]
        for (key, value) in pairs(container["items"] as? [Any]) {
            if let id = key as? String, let item = value as? [String: Any] { items[id] = item }
        }

        func children(of item: [String: Any]?, depth: Int) -> [Node] {
            guard let ids = item?["childrenIds"] as? [Any] else { return [] }
            return ids.compactMap { id in
                guard let id = id as? String else { return nil }
                return convert(id, depth: depth + 1)
            }
        }

        func convert(_ id: String, depth: Int) -> Node? {
            guard depth <= 20, let item = items[id] else { return nil }
            let data = item["data"] as? [String: Any] ?? [:]
            let title = item["title"] as? String

            if let tab = data["tab"] as? [String: Any] {
                guard isWebURL(tab["savedURL"]), let url = tab["savedURL"] as? String else { return nil }
                let name = title ?? (tab["savedTitle"] as? String) ?? url
                return .bookmark(name.isEmpty ? url : name, url)
            }
            if data["list"] != nil {
                let folder = Node.folder(title?.isEmpty == false ? title! : "Folder", children(of: item, depth: depth))
                folder.open = false
                return folder
            }
            return nil
        }

        // Favorites live per Arc profile.
        var favoritesByProfile: [String: String] = [:]
        for (profile, containerID) in pairs(container["topAppsContainerIDs"] as? [Any]) {
            guard let containerID = containerID as? String,
                  let key = try? JSONSerialization.data(withJSONObject: profile, options: [.fragmentsAllowed])
            else { continue }
            favoritesByProfile[String(decoding: key, as: UTF8.self)] = containerID
        }

        var spaces: [ArcSpace] = []
        for (_, value) in pairs(container["spaces"] as? [Any]) {
            guard let space = value as? [String: Any] else { continue }
            let ids = (space["containerIDs"] as? [Any])?.compactMap { $0 as? String } ?? []
            var pinned: [Node] = []
            if let at = ids.firstIndex(of: "pinned"), let pinnedID = ids[safe: at + 1] {
                pinned = children(of: items[pinnedID], depth: 0)
            }
            var favorites: [Node] = []
            if let profile = space["profile"],
               let key = try? JSONSerialization.data(withJSONObject: profile, options: [.fragmentsAllowed]),
               let containerID = favoritesByProfile[String(decoding: key, as: UTF8.self)] {
                favorites = children(of: items[containerID], depth: 0).filter { !$0.isFolder }
            }
            let name = (space["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Arc Space \(spaces.count + 1)"
            spaces.append(ArcSpace(name: name, favorites: favorites, pinned: pinned))
        }
        return spaces
    }

    /// How many bookmarks are at or under these nodes.
    static func count(_ nodes: [Node]) -> Int {
        nodes.reduce(0) { $0 + ($1.isFolder ? count($1.kids) : 1) }
    }
}
