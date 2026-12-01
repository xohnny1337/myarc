import Foundation

// session.json: the tabs each space had open, so they come back after a
// quit. Same shape the Electron build wrote. A restored tab is asleep —
// listed in the sidebar, costing nothing — until you open it.

struct SavedTab: Codable {
    var url: String
    var title: String?
    var favicon: String?
    var bookmarkId: String?
}

struct SavedSpace: Codable {
    var active: Int
    var tabs: [SavedTab]
}

struct SavedSession: Codable {
    var activeSpaceId: String?
    var spaces: [String: SavedSpace]
}

enum SessionFile {
    static func read() -> SavedSession? {
        guard let bytes = try? Data(contentsOf: Paths.session) else { return nil }
        return try? JSONDecoder().decode(SavedSession.self, from: bytes)
    }

    static func write(_ session: SavedSession) {
        guard let bytes = try? JSONEncoder().encode(session) else { return }
        let tmp = Paths.session.appendingPathExtension("tmp")
        guard (try? bytes.write(to: tmp)) != nil else { return }
        _ = try? FileManager.default.replaceItemAt(Paths.session, withItemAt: tmp)
    }
}
