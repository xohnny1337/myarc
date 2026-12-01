import WebKit

// A space is a profile. Each gets its own WKWebsiteDataStore, which is what
// keeps work and personal sign-ins apart: cookies, local storage and caches
// live per store, and WebKit keeps them on disk under the space's own id.
//
// The first space (partition nil in bookmarks.json) uses the default store,
// so it keeps whatever it already had. Incognito gets a non-persistent
// store, which writes nothing to disk and is gone when it's released.

@MainActor
enum Profiles {
    private static var stores: [String: WKWebsiteDataStore] = [:]

    static func store(for space: Space) -> WKWebsiteDataStore {
        if let found = stores[space.id] { return found }
        let made: WKWebsiteDataStore
        if space.isIncognito {
            made = .nonPersistent()
        } else if space.partition == nil {
            made = .default()
        } else if let uuid = UUID(uuidString: space.id) {
            made = WKWebsiteDataStore(forIdentifier: uuid)
        } else {
            made = .default()
        }
        stores[space.id] = made
        return made
    }

    /// Everything a space stored: cookies, storage and caches.
    static func clearAll(for space: Space) async {
        let store = store(for: space)
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        await store.removeData(ofTypes: types, modifiedSince: .distantPast)
    }

    static func clearCache(for space: Space) async {
        let store = store(for: space)
        let types: Set<String> = [
            WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache,
            WKWebsiteDataTypeOfflineWebApplicationCache,
        ]
        await store.removeData(ofTypes: types, modifiedSince: .distantPast)
    }

    static func clearCookiesAndStorage(for space: Space) async {
        let store = store(for: space)
        var types = WKWebsiteDataStore.allWebsiteDataTypes()
        types.remove(WKWebsiteDataTypeDiskCache)
        types.remove(WKWebsiteDataTypeMemoryCache)
        await store.removeData(ofTypes: types, modifiedSince: .distantPast)
    }

    /// One site's data, for "sign out of just this site".
    static func clearSite(_ host: String, for space: Space) async {
        let store = store(for: space)
        let site = host.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await store.dataRecords(ofTypes: types)
        let mine = records.filter { record in
            let name = record.displayName.lowercased()
            return name == site || site.hasSuffix(name) || name.hasSuffix(site)
        }
        guard !mine.isEmpty else { return }
        await store.removeData(ofTypes: types, for: mine)
    }

    /// A deleted space's store is removed from disk entirely.
    static func forget(_ space: Space) {
        stores.removeValue(forKey: space.id)
        guard space.partition != nil, let uuid = UUID(uuidString: space.id) else { return }
        WKWebsiteDataStore.remove(forIdentifier: uuid) { _ in }
    }
}
