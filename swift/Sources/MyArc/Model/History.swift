import Foundation

// Visited pages, one entry per URL, in the same history.json the Electron
// build wrote. One history per space, so spaces don't see each other's
// browsing. Incognito gets a sink that keeps nothing.

struct Visit: Codable {
    var url: String
    var title: String
    var favicon: String?
    var visits: Int
    var lastVisit: Double // ms since the epoch, as JavaScript wrote it
}

class History {
    private let file: URL
    private var entries: [String: Visit] = [:]
    private var order: [String] = [] // oldest visit first
    private var dirty = false
    private var timer: Timer?

    private let maxEntries = 5000
    private let saveDelay: TimeInterval = 1

    init(file: URL) {
        self.file = file
        if let bytes = try? Data(contentsOf: file),
           let saved = try? JSONDecoder().decode([Visit].self, from: bytes) {
            for entry in saved {
                entries[entry.url] = entry
                order.append(entry.url)
            }
        }
    }

    func visit(_ url: String, title: String? = nil) {
        guard let key = Address.key(url) else { return }
        var entry = entries[key] ?? Visit(url: key, title: "", favicon: nil, visits: 0, lastVisit: 0)
        entry.visits += 1
        entry.lastVisit = Date().timeIntervalSince1970 * 1000
        if let title, !title.isEmpty { entry.title = title }
        entries[key] = entry
        order.removeAll { $0 == key }
        order.append(key)
        prune()
        scheduleSave()
    }

    func update(_ url: String?, title: String? = nil, favicon: String? = nil) {
        guard let url, let key = Address.key(url), var entry = entries[key] else { return }
        if let title, !title.isEmpty { entry.title = title }
        if let favicon { entry.favicon = favicon }
        entries[key] = entry
        scheduleSave()
    }

    /// Frequently and recently visited first.
    func ranked(limit: Int = 2000) -> [Visit] {
        let now = Date().timeIntervalSince1970 * 1000
        let week = 7.0 * 24 * 60 * 60 * 1000
        return entries.values
            .sorted { a, b in
                let scoreA = Double(a.visits) / (1 + (now - a.lastVisit) / week)
                let scoreB = Double(b.visits) / (1 + (now - b.lastVisit) / week)
                return scoreA > scoreB
            }
            .prefix(limit)
            .map { $0 }
    }

    func clear() {
        entries.removeAll()
        order.removeAll()
        saveNow()
    }

    /// Forget pages last visited at or after `since`.
    func clear(since: Double) {
        for (key, entry) in entries where entry.lastVisit >= since {
            entries.removeValue(forKey: key)
            order.removeAll { $0 == key }
        }
        saveNow()
    }

    private func prune() {
        while entries.count > maxEntries, let oldest = order.first {
            entries.removeValue(forKey: oldest)
            order.removeFirst()
        }
    }

    private func scheduleSave() {
        dirty = true
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: saveDelay, repeats: false) { [weak self] _ in
            self?.saveNow()
        }
    }

    func saveNow() {
        timer?.invalidate()
        timer = nil
        guard dirty else { return }
        dirty = false
        let list = order.compactMap { entries[$0] }
        guard let bytes = try? JSONEncoder().encode(list) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = file.appendingPathExtension("tmp")
        guard (try? bytes.write(to: tmp)) != nil else { return }
        _ = try? FileManager.default.replaceItemAt(file, withItemAt: tmp)
    }
}

/// Incognito keeps nothing.
final class NoHistory: History {
    init() { super.init(file: URL(fileURLWithPath: "/dev/null")) }
    override func visit(_ url: String, title: String? = nil) {}
    override func update(_ url: String?, title: String? = nil, favicon: String? = nil) {}
    override func ranked(limit: Int = 2000) -> [Visit] { [] }
    override func saveNow() {}
}

final class Histories {
    private var loaded: [String: History] = [:]

    func history(for space: Space) -> History {
        if space.isIncognito { return NoHistory() }
        if let found = loaded[space.id] { return found }
        let made = History(file: Paths.history(for: space))
        loaded[space.id] = made
        return made
    }

    /// A deleted space's history goes with it.
    func forget(_ space: Space) {
        loaded[space.id]?.clear()
        loaded.removeValue(forKey: space.id)
        try? FileManager.default.removeItem(at: Paths.history(for: space))
    }

    func saveAll() {
        loaded.values.forEach { $0.saveNow() }
    }
}
