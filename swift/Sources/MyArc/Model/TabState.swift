import Foundation

// Where a discarded tab's page goes while it isn't being looked at.
//
// WebKit hands over an opaque blob — the back/forward list, the scroll
// position, what was typed into forms — and takes it back later to put the
// page where it was. The blobs are the big part of a session, so they are
// kept one file per tab and read only when that tab is opened, rather than
// written into session.json where opening the file at launch would mean
// holding every tab's history in memory at once.

enum TabState {
    private static var folder: URL { Paths.tabState }

    private static func file(_ id: UUID) -> URL {
        folder.appendingPathComponent("\(id.uuidString).state")
    }

    static func write(_ state: Data, for id: UUID) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? state.write(to: file(id))
    }

    static func read(_ id: UUID) -> Data? {
        try? Data(contentsOf: file(id))
    }

    static func forget(_ id: UUID) {
        try? FileManager.default.removeItem(at: file(id))
    }

    /// Tab ids don't survive a quit, so nothing on disk at launch is of any
    /// use. Clearing it keeps the folder from growing for ever.
    static func clear() {
        try? FileManager.default.removeItem(at: folder)
    }
}
