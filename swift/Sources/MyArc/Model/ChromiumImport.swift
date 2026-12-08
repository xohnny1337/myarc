import Foundation
import Security
import SQLite3
import CommonCrypto

// Reading the passwords another browser on this Mac already holds.
//
// Every Chromium browser — Chrome, Arc, Dia, Brave, Edge — keeps them the same
// way: a SQLite file called "Login Data" inside each profile, every password
// encrypted with a key the browser itself keeps in the macOS keychain under
// "<Name> Safe Storage". macOS asks before handing that key to anyone else,
// and that one prompt is the only thing here the user has to say yes to.
// After it, this is arithmetic: the key is stretched the way Chromium
// stretches it, each password is unwrapped, and it goes into the keychain
// under MyArc's own name instead (Vault.swift).
//
// The file is copied before it is read. The browser it belongs to is usually
// running, and reading its live database underneath it is how you get a lock
// error — or its attention. Nothing here ever writes to another browser's
// files.

enum ChromiumImport {
    struct Source: Identifiable, Hashable {
        let name: String
        /// Under ~/Library/Application Support.
        let folder: String
        /// The keychain item holding the key, service and account.
        let service: String
        let account: String
        /// The app itself, so we can say "it's here but its data isn't".
        let app: String

        var id: String { name }

        var root: URL {
            FileManager.default
                .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent(folder, isDirectory: true)
        }

        /// Every profile folder that has a "Login Data" in it. Most Chromium
        /// browsers keep one per profile ("Default", "Profile 1"); Arc keeps
        /// a dozen.
        var profiles: [URL] {
            let root = self.root.resolvingSymlinksInPath()
            let inside = (try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
            )) ?? []
            return ([root] + inside).filter { folder in
                guard contains(folder, in: root) else { return false }
                return files(in: folder).contains { FileManager.default.fileExists(atPath: $0.path) }
            }
        }

        /// A profile's passwords files. Chrome signed in to a Google account
        /// without sync keeps that account's saved passwords in a second file
        /// beside the first — same shape, same key; read alone the first can
        /// be nearly empty.
        func files(in profile: URL) -> [URL] {
            ["Login Data", "Login Data For Account"].compactMap { name in
                let url = profile.appendingPathComponent(name)
                return contains(url, in: root.resolvingSymlinksInPath()) ? url : nil
            }
        }

        /// Resolve before reading: a profile or file link must not lead out
        /// of the browser's own folder.
        private func contains(_ url: URL, in root: URL) -> Bool {
            let path = url.resolvingSymlinksInPath().standardizedFileURL.path
            let base = root.standardizedFileURL.path
            return path == base || path.hasPrefix(base + "/")
        }

        /// Whether the app is in /Applications or ~/Applications. Told apart
        /// from "no data" so the message can say which it is.
        var appInstalled: Bool {
            let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
            return [URL(fileURLWithPath: "/Applications"), home].contains {
                FileManager.default.fileExists(atPath: $0.appendingPathComponent(app).path)
            }
        }
    }

    /// The five the user actually has, or might. Folder, service and account
    /// are each browser's own and have to be exact.
    static let known: [Source] = [
        Source(name: "Arc", folder: "Arc/User Data",
               service: "Arc Safe Storage", account: "Arc", app: "Arc.app"),
        Source(name: "Chrome", folder: "Google/Chrome",
               service: "Chrome Safe Storage", account: "Chrome", app: "Google Chrome.app"),
        Source(name: "Dia", folder: "Dia/User Data",
               service: "Dia Safe Storage", account: "Dia", app: "Dia.app"),
        Source(name: "Brave", folder: "BraveSoftware/Brave-Browser",
               service: "Brave Safe Storage", account: "Brave", app: "Brave Browser.app"),
        Source(name: "Edge", folder: "Microsoft Edge",
               service: "Microsoft Edge Safe Storage", account: "Microsoft Edge", app: "Microsoft Edge.app"),
    ]

    /// Only the browsers on this Mac with passwords to read.
    static func installed() -> [Source] { known.filter { !$0.profiles.isEmpty } }

    enum Trouble: LocalizedError {
        /// The keychain wouldn't hand over the browser's key, or there isn't
        /// one. A Deny at the macOS prompt lands here.
        case noKey(String)
        /// The folder is there but nothing in it could be read.
        case unreadable(String)
        /// Installed, or at least its folder is, but no profile with
        /// passwords in it.
        case noProfiles(String)

        var errorDescription: String? {
            switch self {
            case .noKey(let name):
                return "macOS didn't hand over \(name)'s encryption key, so its passwords can't be read. "
                     + "It asks once per import — choose Allow (or Always Allow) when it does."
            case .unreadable(let name):
                return "\(name)'s password database couldn't be read. It may be in a format MyArc doesn't know, "
                     + "or macOS may not be letting MyArc read that folder."
            case .noProfiles(let name):
                return "\(name) is on this Mac, but no profile with saved passwords was found in its data folder."
            }
        }
    }

    struct Found {
        var logins: [Login] = []
        /// Sites the other browser was told never to offer to save.
        var never: [String] = []
        /// Passwords left behind for having no website to go with — an
        /// Android app's login, a blank address.
        var skipped = 0
        /// Passwords that were there and did not decrypt with the key the
        /// keychain gave us: counted and reported, not passed over in
        /// silence, so an import that brings nothing can say why.
        var undecrypted = 0
    }

    /// Everything one browser holds. The key is asked for once, here.
    static func read(_ source: Source) throws -> Found {
        let profiles = source.profiles
        guard !profiles.isEmpty else { throw Trouble.noProfiles(source.name) }
        guard let passphrase = safeStorage(source) else { throw Trouble.noKey(source.name) }
        let key = stretch(passphrase)

        var found = Found()
        var seen = Set<String>()
        var readAny = false

        for profile in profiles {
            for file in source.files(in: profile)
            where FileManager.default.fileExists(atPath: file.path) {
                guard let rows = try? rows(in: file) else { continue }
                readAny = true
                for row in rows {
                    let host = Vault.host(of: row.origin)
                    guard !host.isEmpty else {
                        if !row.never, !row.blob.isEmpty { found.skipped += 1 }
                        continue
                    }
                    if row.never {
                        found.never.append(host)
                        continue
                    }
                    guard !row.blob.isEmpty else { continue }
                    guard let password = unwrap(row.blob, key: key) else {
                        found.undecrypted += 1
                        continue
                    }
                    guard !password.isEmpty else { continue }
                    let clear = row.origin.lowercased().hasPrefix("http://")
                    let login = Login(host: host, user: row.user, password: password, used: row.used, clear: clear)
                    guard seen.insert(login.id).inserted else { continue }
                    found.logins.append(login)
                }
            }
        }
        guard readAny else { throw Trouble.unreadable(source.name) }
        return found
    }

    /// Read one browser's passwords and put them in MyArc's keychain.
    /// Existing entries for the same site and account are updated, not
    /// duplicated.
    static func take(_ source: Source) throws -> (saved: Int, failed: Int, found: Found) {
        let found = try read(source)
        var saved = 0
        var failed = 0
        for login in found.logins {
            if Vault.save(host: login.host, user: login.user, password: login.password,
                          used: login.used, clear: login.clear) {
                saved += 1
            } else {
                failed += 1
            }
        }
        return (saved, failed, found)
    }

    // MARK: - the key

    /// The browser's own key, from the user's keychain. This is the call that
    /// makes macOS ask; a Deny comes back as nil, and so does a browser whose
    /// key isn't a passphrase we can use.
    private static func safeStorage(_ source: Source) -> String? {
        var out: CFTypeRef?
        let status = SecItemCopyMatching([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: source.service,
            kSecAttrAccount as String: source.account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ] as CFDictionary, &out)
        guard status == errSecSuccess, let data = out as? Data,
              let text = String(data: data, encoding: .utf8), !text.isEmpty
        else {
            if status != errSecSuccess { NSLog("ChromiumImport: no storage key (%d)", status) }
            return nil
        }
        return text
    }

    /// Chromium's own recipe, unchanged for a decade: PBKDF2 over SHA-1, the
    /// salt "saltysalt", 1003 rounds, sixteen bytes out.
    private static func stretch(_ passphrase: String) -> [UInt8] {
        var key = [UInt8](repeating: 0, count: 16)
        let salt = Array("saltysalt".utf8)
        let pass = Array(passphrase.utf8)
        guard !pass.isEmpty else { return key }
        pass.withUnsafeBufferPointer { p in
            salt.withUnsafeBufferPointer { s in
                _ = CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    UnsafeRawPointer(p.baseAddress!).assumingMemoryBound(to: Int8.self), pass.count,
                    s.baseAddress!, salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003,
                    &key, key.count
                )
            }
        }
        return key
    }

    /// "v10" and then AES-128-CBC with an IV of sixteen spaces.
    private static func unwrap(_ blob: Data, key: [UInt8]) -> String? {
        // Encrypted, as every Chromium browser on the Mac has been since
        // 2014, or not taken at all. A profile's files can be written by
        // anything running as you; a password lying there in the clear is one
        // only such a program would have put there, for MyArc to pick up.
        guard blob.count > 3, blob.prefix(3) == Data("v10".utf8) else { return nil }
        let body = [UInt8](blob.dropFirst(3))
        guard !body.isEmpty else { return nil }
        let iv = [UInt8](repeating: 0x20, count: 16)
        var out = [UInt8](repeating: 0, count: body.count + kCCBlockSizeAES128)
        var moved = 0
        let status = CCCrypt(
            CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES128), CCOptions(kCCOptionPKCS7Padding),
            key, key.count, iv,
            body, body.count,
            &out, out.count, &moved
        )
        guard status == kCCSuccess else { return nil }
        let plain = Data(out.prefix(moved))
        if let text = String(data: plain, encoding: .utf8) { return text }
        // Newer builds put a hash of the site in front of the password. Past
        // it, the password is the same as ever.
        guard plain.count > 32 else { return nil }
        return String(data: plain.dropFirst(32), encoding: .utf8)
    }

    // MARK: - the file

    private struct Row {
        let origin: String
        let user: String
        let blob: Data
        let never: Bool
        let used: Date?
    }

    private static func rows(in file: URL) throws -> [Row] {
        // A copy, so nothing touches what the other browser is using.
        let copy = try Snapshot(of: file)
        // Held to the end: SQLite is reading the copy, and it goes when this
        // object does.
        defer { withExtendedLifetime(copy) {} }

        var db: OpaquePointer?
        guard sqlite3_open_v2(copy.file.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            throw Trouble.unreadable(file.lastPathComponent)
        }
        defer { sqlite3_close(db) }

        let sql = """
        SELECT origin_url, username_value, password_value, blacklisted_by_user, date_last_used
        FROM logins
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw Trouble.unreadable(file.lastPathComponent)
        }
        defer { sqlite3_finalize(statement) }

        var out: [Row] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let origin = sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? ""
            let user = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
            var blob = Data()
            if let bytes = sqlite3_column_blob(statement, 2) {
                blob = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 2)))
            }
            let never = sqlite3_column_int(statement, 3) != 0
            // Microseconds since 1601, Chromium's idea of a date.
            let stamp = sqlite3_column_int64(statement, 4)
            let used = stamp > 0
                ? Date(timeIntervalSince1970: Double(stamp) / 1_000_000 - 11_644_473_600)
                : nil
            out.append(Row(origin: origin, user: user, blob: blob, never: never, used: used))
        }
        return out
    }
}

/// A private copy of a SQLite file and the two files beside it, in a folder
/// of our own that goes away with this object. The -wal matters: a browser
/// that was running has rows in it that aren't in the main file yet.
final class Snapshot {
    let file: URL
    private let folder: URL

    init(of source: URL) throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("MyArc-import-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        file = folder.appendingPathComponent(source.lastPathComponent)
        do {
            try Self.copyRegular(source, to: file)
            for side in ["-wal", "-shm"] {
                try Self.copyRegular(
                    URL(fileURLWithPath: source.path + side),
                    to: URL(fileURLWithPath: file.path + side),
                    optional: true
                )
            }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// Open without following a final symlink, then copy from that
    /// descriptor. Checking a path and opening it later could copy whatever
    /// replaced it in between.
    private static func copyRegular(_ source: URL, to target: URL, optional: Bool = false) throws {
        let input = open(source.path, O_RDONLY | O_NOFOLLOW)
        guard input >= 0 else {
            if optional, errno == ENOENT { return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(input) }
        var info = stat()
        guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw POSIXError(.EINVAL)
        }
        let output = open(target.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard output >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(output) }
        guard fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    deinit { try? FileManager.default.removeItem(at: folder) }
}
