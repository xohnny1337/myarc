import Foundation

// Bookmarks, folders and spaces, in the same bookmarks.json the Electron
// build wrote: one `spaces` array, each with a flat `favorites` list and a
// `pinned` tree. Keeping the format means an existing install's sidebar
// comes over untouched. (Sign-ins don't: those were Chromium's.)

/// A bookmark or a folder. One class for both, so the JSON round-trips
/// exactly as it was written, extra keys and all.
final class Node: Codable {
    let id: String
    var type: String // "bookmark" | "folder"
    var title: String?
    var url: String?
    var favicon: String?
    var name: String?
    var open: Bool?
    var children: [Node]?

    var isFolder: Bool { type == "folder" }
    var label: String {
        get { (isFolder ? name : title) ?? "" }
        set { if isFolder { name = newValue } else { title = newValue } }
    }
    var kids: [Node] {
        get { children ?? [] }
        set { children = newValue }
    }

    private init(id: String, type: String) {
        self.id = id
        self.type = type
    }

    static func bookmark(_ title: String, _ url: String, favicon: String? = nil) -> Node {
        let node = Node(id: UUID().uuidString, type: "bookmark")
        node.title = title
        node.url = url
        node.favicon = favicon
        return node
    }

    static func folder(_ name: String, _ children: [Node] = []) -> Node {
        let node = Node(id: UUID().uuidString, type: "folder")
        node.name = name
        node.open = true
        node.children = children
        return node
    }

    /// Every bookmark id at or under this node.
    var bookmarkIDs: [String] {
        isFolder ? kids.flatMap(\.bookmarkIDs) : [id]
    }

    func contains(_ other: String) -> Bool {
        kids.contains { $0.id == other || $0.contains(other) }
    }
}

/// A space is a profile: its own favorites, folders, tabs, history and
/// sign-ins. `partition` nil means the first space, on the default store.
final class Space: Codable {
    let id: String
    var name: String
    var partition: String?
    var favorites: [Node]
    var pinned: [Node]
    var permissions: [String: [String: Bool]]?
    var incognito: Bool?

    var isIncognito: Bool { incognito == true }

    init(name: String, partition: String? = nil, favorites: [Node] = [], pinned: [Node] = [], incognito: Bool = false) {
        let id = UUID().uuidString
        self.id = id
        self.name = name
        self.partition = partition
        self.favorites = favorites
        self.pinned = pinned
        self.incognito = incognito ? true : nil
    }

    /// For a space restored from file, keeping its id.
    init(id: String, name: String, partition: String?) {
        self.id = id
        self.name = name
        self.partition = partition
        self.favorites = []
        self.pinned = []
    }
}

/// Where a node is being put: a zone, optionally inside a folder, optionally
/// before a sibling.
struct Target {
    enum Zone { case favorites, pinned }
    var zone: Zone = .pinned
    var parentID: String?
    var beforeID: String?
}

final class StoreData: Codable {
    var spaces: [Space] = []
    var activeSpaceId: String?
    var sidebarWidth: Double?
    var adblockOff: [String]?
    var devSites: [String]?
    /// Minutes a background tab may go untouched before its page is
    /// taken away. Zero turns it off.
    var tabUnloadMinutes: Double?
}

final class Store {
    let file: URL
    var data: StoreData

    /// Incognito: a space that only ever lives in memory.
    var temporary: Space?
    var returnSpaceID: String?

    init(file: URL) {
        self.file = file
        self.data = Store.load(file) ?? Store.seed()
    }

    // MARK: - file

    private static func load(_ file: URL) -> StoreData? {
        guard let bytes = try? Data(contentsOf: file) else { return nil }
        guard let data = try? JSONDecoder().decode(StoreData.self, from: bytes), !data.spaces.isEmpty else {
            // Keep an unreadable file instead of silently overwriting it.
            try? FileManager.default.moveItem(
                at: file,
                to: file.appendingPathExtension("corrupt-\(Int(Date().timeIntervalSince1970 * 1000))")
            )
            return nil
        }
        if data.activeSpaceId == nil { data.activeSpaceId = data.spaces.first?.id }
        return data
    }

    private static func seed() -> StoreData {
        let first = Space(
            name: "Personal",
            partition: nil,
            favorites: [
                .bookmark("GitHub", "https://github.com/"),
                .bookmark("Gmail", "https://mail.google.com/"),
                .bookmark("Calendar", "https://calendar.google.com/"),
                .bookmark("YouTube", "https://www.youtube.com/"),
            ]
        )
        let data = StoreData()
        data.spaces = [first]
        data.activeSpaceId = first.id
        return data
    }

    func save() {
        // Never persist incognito as the space to come back to.
        let onTemporary = temporary != nil && data.activeSpaceId == temporary?.id
        let restore = data.activeSpaceId
        if onTemporary { data.activeSpaceId = returnSpaceID ?? data.spaces.first?.id }
        defer { if onTemporary { data.activeSpaceId = restore } }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        guard let bytes = try? encoder.encode(data) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = file.appendingPathExtension("tmp")
        guard (try? bytes.write(to: tmp)) != nil else { return }
        _ = try? FileManager.default.replaceItemAt(file, withItemAt: tmp)
    }

    // MARK: - spaces

    var space: Space {
        if let temporary, data.activeSpaceId == temporary.id { return temporary }
        return data.spaces.first { $0.id == data.activeSpaceId } ?? data.spaces[0]
    }

    /// Every space the sidebar should show, incognito last.
    var allSpaces: [Space] { data.spaces + (temporary.map { [$0] } ?? []) }

    func space(_ id: String?) -> Space? {
        guard let id else { return nil }
        if temporary?.id == id { return temporary }
        return data.spaces.first { $0.id == id }
    }

    @discardableResult
    func addSpace(_ name: String) -> Space {
        let created = Space(name: name)
        created.partition = "persist:space-\(created.id)"
        data.spaces.append(created)
        return created
    }

    @discardableResult
    func removeSpace(_ id: String) -> Space? {
        guard data.spaces.count > 1, let index = data.spaces.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = data.spaces.remove(at: index)
        if data.activeSpaceId == id { data.activeSpaceId = data.spaces[max(0, index - 1)].id }
        return removed
    }

    // MARK: - bookmarks

    func node(_ id: String?) -> Node? {
        guard let id else { return nil }
        for space in allSpaces {
            if let hit = Store.find(id, in: space.favorites) ?? Store.find(id, in: space.pinned) { return hit }
        }
        return nil
    }

    private static func find(_ id: String, in list: [Node]) -> Node? {
        for node in list {
            if node.id == id { return node }
            if node.isFolder, let hit = find(id, in: node.kids) { return hit }
        }
        return nil
    }

    func isFavorite(_ id: String, in space: Space) -> Bool {
        space.favorites.contains { $0.id == id }
    }

    /// The space a node lives in.
    func spaceOf(_ id: String) -> Space? {
        allSpaces.first { Store.find(id, in: $0.favorites) != nil || Store.find(id, in: $0.pinned) != nil }
    }

    @discardableResult
    func insert(_ node: Node, _ target: Target, in space: Space) -> Bool {
        if target.zone == .favorites {
            guard !node.isFolder else { return false } // favorites are a flat grid
            place(node, in: &space.favorites, before: target.beforeID)
            return true
        }
        if let parentID = target.parentID {
            guard let parent = self.node(parentID), parent.isFolder else { return false }
            var kids = parent.kids
            place(node, in: &kids, before: target.beforeID)
            parent.children = kids
            return true
        }
        place(node, in: &space.pinned, before: target.beforeID)
        return true
    }

    private func place(_ node: Node, in list: inout [Node], before: String?) {
        let at = before.flatMap { id in list.firstIndex { $0.id == id } }
        list.insert(node, at: at ?? list.count)
    }

    @discardableResult
    func move(_ id: String, _ target: Target, in space: Space) -> Bool {
        guard id != target.beforeID, let node = self.node(id) else { return false }
        // A folder can't be dropped inside itself.
        if node.isFolder, let parentID = target.parentID, parentID == id || node.contains(parentID) { return false }
        guard remove(id) != nil else { return false }
        if insert(node, target, in: space) { return true }
        insert(node, Target(zone: .pinned), in: space) // put it back rather than lose it
        return false
    }

    @discardableResult
    func remove(_ id: String) -> Node? {
        for space in allSpaces {
            if let hit = Store.pull(id, from: &space.favorites) { return hit }
            if let hit = Store.pull(id, from: &space.pinned) { return hit }
        }
        return nil
    }

    private static func pull(_ id: String, from list: inout [Node]) -> Node? {
        if let index = list.firstIndex(where: { $0.id == id }) { return list.remove(at: index) }
        for node in list where node.isFolder {
            var kids = node.kids
            if let hit = pull(id, from: &kids) {
                node.children = kids
                return hit
            }
        }
        return nil
    }

    // MARK: - per-site switches

    func isAdblockOff(_ host: String?) -> Bool {
        guard let host else { return false }
        return (data.adblockOff ?? []).contains(host)
    }

    func toggleAdblock(_ host: String) {
        var off = Set(data.adblockOff ?? [])
        if off.contains(host) { off.remove(host) } else { off.insert(host) }
        data.adblockOff = off.sorted()
        save()
    }

    func isDevSite(_ host: String?) -> Bool {
        guard let host else { return false }
        return (data.devSites ?? []).contains(host)
    }

    func toggleDevSite(_ host: String) {
        var sites = Set(data.devSites ?? [])
        if sites.contains(host) { sites.remove(host) } else { sites.insert(host) }
        data.devSites = sites.sorted()
        save()
    }
}

/// Where MyArc keeps its files. Reads the Electron build's folder so an
/// existing install's bookmarks, history and session come over.
enum Paths {
    static let support: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let packaged = base.appendingPathComponent("MyArc", isDirectory: true)
        let dev = base.appendingPathComponent("myarc", isDirectory: true)
        // `npm start` wrote the lower-case one; prefer whichever has data.
        if !FileManager.default.fileExists(atPath: packaged.appendingPathComponent("bookmarks.json").path),
           FileManager.default.fileExists(atPath: dev.appendingPathComponent("bookmarks.json").path) {
            return dev
        }
        try? FileManager.default.createDirectory(at: packaged, withIntermediateDirectories: true)
        return packaged
    }()

    static var bookmarks: URL { support.appendingPathComponent("bookmarks.json") }
    static var session: URL { support.appendingPathComponent("session.json") }
    static var extensions: URL { support.appendingPathComponent("Extensions", isDirectory: true) }
    static var favicons: URL { support.appendingPathComponent("Favicons", isDirectory: true) }
    /// Discarded tabs' page state, one file each. Emptied at launch.
    static var tabState: URL { support.appendingPathComponent("TabState", isDirectory: true) }

    static func history(for space: Space) -> URL {
        support.appendingPathComponent(space.partition == nil ? "history.json" : "history-\(space.id).json")
    }
}
