import Foundation
import Security
import LocalAuthentication

// Where MyArc's passwords live: the macOS keychain, as internet passwords
// keyed by site and account. Nothing is written to disk by this app in any
// other form, and nothing is ever logged — not a password, not a username.
//
// This is the same coffer Safari's passwords are in, but not the same drawer:
// Apple keeps Safari's behind an entitlement no other browser gets, and
// Google's store has no API at all. So these are MyArc's own, in the system's
// vault, unlocked with the Mac and shown only after Touch ID.

/// One saved sign-in, with the secret. Only the paths that actually hand a
/// password over take this type.
struct Login: Equatable, Hashable {
    var host: String
    var user: String
    var password: String
    /// When it was last used to sign in, if known. Newest first in lists.
    var used: Date?
    /// Saved from a page served over plain http. Only these may ever be
    /// offered on such a page, and never on an https one: a password someone
    /// on the wire could already have read is not treated as if it were safe.
    /// Stored now; filling is a later change.
    var clear = false

    var id: String { host + "\u{1}" + user }
}

/// The same item as a list needs it: the site, the account and when it was
/// last used — without the secret. Reading a secret is a keychain call of its
/// own, and the panel asks for one only when a password is revealed or
/// copied; four hundred saved passwords would otherwise be four hundred calls
/// (and four hundred prompts) before the list could draw. Nothing that hands
/// a password to anything takes this type, so a row cannot be passed off as
/// though it held one.
struct Kept: Equatable, Hashable {
    var host: String
    var user: String
    var used: Date?
    var clear = false

    var id: String { host + "\u{1}" + user }
}

enum Vault {
    /// What every item of ours is tagged with. This is not decoration: server
    /// and account alone also match what *other* apps keep for the same site
    /// — git's token for github.com under your username — and an update
    /// would write a password over it. Every query here is narrowed by it.
    static let label = "MyArc"

    // MARK: - reading

    // The keychain will list many items, or hand over one secret — not both
    // in one call. Asked for every item's data at once it answers errSecParam
    // and nothing else, quietly enough that an app can save passwords it can
    // never read back. So: the list first, without secrets, then each secret
    // on its own, on demand.

    /// Every item MyArc holds, as a list needs it: no secrets.
    static func all() -> [Kept] {
        rows(where: [:]).compactMap(kept(from:)).sorted {
            if $0.host != $1.host { return $0.host < $1.host }
            return $0.user < $1.user
        }
    }

    /// What is saved for one host exactly, without secrets.
    static func kept(for host: String) -> [Kept] {
        rows(where: [kSecAttrServer as String: host])
            .compactMap(kept(from:))
            .sorted { ($0.used ?? .distantPast) > ($1.used ?? .distantPast) }
    }

    /// The items' attributes — never their data — narrowed by whatever is
    /// given. `kSecReturnData` must not appear here; see the note above.
    private static func rows(where extra: [String: Any]) -> [[String: Any]] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassInternetPassword,
            kSecAttrLabel as String: label,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        extra.forEach { query[$0] = $1 }
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        guard status == errSecSuccess, let rows = out as? [[String: Any]] else {
            // Nothing saved reads as "not found". Anything else is worth a
            // line, because the panel will otherwise just say "nothing" —
            // the status code only, never an item's contents.
            if status != errSecItemNotFound { NSLog("Vault: keychain list failed (%d)", status) }
            return []
        }
        return rows
    }

    /// How an item of ours is named, for reading one secret, updating it or
    /// taking it away.
    private static func identity(host: String, user: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassInternetPassword,
            kSecAttrLabel as String: label,
            kSecAttrServer as String: host,
            kSecAttrAccount as String: user,
        ]
    }

    /// One item's secret: read when a password is revealed, copied or used,
    /// and never as part of a list.
    static func secret(of kept: Kept) -> String? {
        var query = identity(host: kept.host, user: kept.user)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        guard status == errSecSuccess, let data = out as? Data else {
            if status != errSecItemNotFound { NSLog("Vault: keychain read failed (%d)", status) }
            return nil
        }
        return decoded(data)
    }

    /// One item with its secret. One keychain read, for the one account asked
    /// about.
    static func login(_ kept: Kept) -> Login? {
        guard let password = secret(of: kept) else { return nil }
        return Login(host: kept.host, user: kept.user, password: password, used: kept.used, clear: kept.clear)
    }

    /// A password as the keychain keeps it: its UTF-8, exactly as typed.
    /// Never normalized either way — a site compares the bytes it was sent,
    /// and an é typed as one character and an é pasted as e + ◌́ are two
    /// different passwords to it.
    static func encoded(_ password: String) -> Data? { Data(password.utf8) }
    static func decoded(_ data: Data) -> String? { String(data: data, encoding: .utf8) }

    /// The account an item is saved under. A sign-in with a password box
    /// alone — a door code, a dashboard's — is saved under no name, and the
    /// keychain lists such an item with no account attribute at all rather
    /// than an empty one. Read as missing it would be saved and then never
    /// found again.
    private static func account(of row: [String: Any]) -> String {
        row[kSecAttrAccount as String] as? String ?? ""
    }

    /// One item without its secret, for the list.
    private static func kept(from row: [String: Any]) -> Kept? {
        guard let host = row[kSecAttrServer as String] as? String else { return nil }
        // The keychain has no "last used" of its own, so it rides in the
        // comment as seconds since 1970.
        let used = (row[kSecAttrComment as String] as? String)
            .flatMap(Double.init)
            .map(Date.init(timeIntervalSince1970:))
        let clear = (row[kSecAttrProtocol as String] as? String) == (kSecAttrProtocolHTTP as String)
        return Kept(host: host, user: account(of: row), used: used, clear: clear)
    }

    // MARK: - writing

    /// Save one sign-in, or update the one already saved for this site and
    /// account. True when the keychain took it.
    @discardableResult
    static func save(host: String, user: String, password: String, used: Date? = nil, clear: Bool = false) -> Bool {
        guard !host.isEmpty, !password.isEmpty, let data = encoded(password) else { return false }

        // Ours only — see the note on `label`.
        let mine = identity(host: host, user: user)

        var fields: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrLabel as String: label,
            // A web form's. This also keeps ours apart from another app's
            // item for the same server and account in the keychain's own
            // eyes: without it, adding ours can fail as a duplicate of a
            // token some other tool saved.
            kSecAttrAuthenticationType as String: kSecAttrAuthenticationTypeHTMLForm,
            kSecAttrProtocol as String: clear ? kSecAttrProtocolHTTP : kSecAttrProtocolHTTPS,
        ]
        if let used { fields[kSecAttrComment as String] = String(used.timeIntervalSince1970) }

        let status = SecItemUpdate(mine as CFDictionary, fields as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else {
            NSLog("Vault: keychain update failed (%d)", status)
            return false
        }

        var fresh = mine.merging(fields) { _, new in new }
        // On the disk unlocked with the Mac, and never in an iCloud keychain
        // or a backup of one.
        fresh[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        let added = SecItemAdd(fresh as CFDictionary, nil)
        if added != errSecSuccess { NSLog("Vault: keychain add failed (%d)", added) }
        return added == errSecSuccess
    }

    /// It was just used to sign in. Lists put it first from now on.
    static func touch(_ login: Login) {
        save(host: login.host, user: login.user, password: login.password, used: Date(), clear: login.clear)
    }

    /// Whether the keychain let it go.
    @discardableResult
    static func forget(host: String, user: String) -> Bool {
        let status = SecItemDelete(identity(host: host, user: user) as CFDictionary)
        if status != errSecSuccess, status != errSecItemNotFound {
            NSLog("Vault: keychain delete failed (%d)", status)
        }
        return status == errSecSuccess
    }

    @discardableResult
    static func forget(_ kept: Kept) -> Bool { forget(host: kept.host, user: kept.user) }

    // MARK: - showing one

    /// A password is shown to the person the Mac belongs to and to nobody
    /// else. Touch ID, the watch, or the account password — whatever the Mac
    /// itself will take.
    @MainActor
    static func prove(_ reason: String, _ done: @escaping (Bool) -> Void) {
        let context = LAContext()
        var trouble: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &trouble) else {
            done(nothingToProve(trouble))
            return
        }
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, _ in
            DispatchQueue.main.async { done(ok) }
        }
    }

    /// When the Mac cannot ask at all, only a Mac with no password set has
    /// nothing to prove. Every other reason it gives is a refusal: an error
    /// is never taken for a yes.
    static func nothingToProve(_ trouble: NSError?) -> Bool {
        trouble?.domain == LAErrorDomain && trouble?.code == LAError.Code.passcodeNotSet.rawValue
    }

    // MARK: - hosts

    /// The site a saved sign-in belongs to, from whatever an export or a
    /// browser's database calls its address. A website's, and nothing else:
    /// an Android login in a Chromium profile (android://…@com.vendor.app/)
    /// names a package, which reads as a domain somebody else owns and would
    /// then be offered to them.
    static func host(of text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return "" }
        if !value.contains("://") { value = "https://" + value }
        guard let url = URL(string: value),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host?.lowercased(), !host.isEmpty
        else { return "" }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}
