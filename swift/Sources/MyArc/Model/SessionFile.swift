import Foundation

// session.json: the tabs each window had open, so they come back after a
// quit. A restored tab is asleep — listed in the sidebar, costing nothing —
// until you open it.
//
// The file the Electron build wrote had one set of spaces, because there was
// only ever one window. That shape still reads: it comes back as a single
// window, and the next save writes the new one.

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

/// One window: the space it was showing, and the tabs it held in each space.
struct SavedWindow: Codable {
    var activeSpaceId: String?
    var spaces: [String: SavedSpace]
    /// Where it was on screen, so it comes back where you left it.
    var frame: [Double]?
}

struct SavedSession: Codable {
    var windows: [SavedWindow]

    private enum CodingKeys: String, CodingKey {
        case windows
        // The one-window file.
        case activeSpaceId, spaces
    }

    init(windows: [SavedWindow]) {
        self.windows = windows
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if let windows = try values.decodeIfPresent([SavedWindow].self, forKey: .windows) {
            self.windows = windows
            return
        }
        // The older file: everything in it was one window's worth.
        let spaces = try values.decodeIfPresent([String: SavedSpace].self, forKey: .spaces) ?? [:]
        let active = try values.decodeIfPresent(String.self, forKey: .activeSpaceId)
        self.windows = spaces.isEmpty ? [] : [SavedWindow(activeSpaceId: active, spaces: spaces, frame: nil)]
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(windows, forKey: .windows)
    }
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
