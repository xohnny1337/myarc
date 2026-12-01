import CryptoKit
import Foundation
import Security

// Chrome extensions, from the Chrome Web Store.
//
// A store extension is a .crx: a zip with a signed header in front. It is
// fetched from the same update endpoint every Chromium browser asks, the
// header is checked, and the zip is unpacked into MyArc's own folder for
// WebKit to load.
//
// The check that matters: a Chrome extension's id is not a chosen name, it
// is the first sixteen bytes of the SHA-256 of its public key written as the
// letters a–p. So the header has to carry a public key that hashes to the id
// that was asked for, and a signature by that key over the zip that came
// with it. A file altered on the way, or one extension passed off under
// another's id, fails one or the other.

enum Crx {
    enum Refused: LocalizedError {
        case notAnID, download(Int), empty, notCrx, badSignature, unpack, theme

        var errorDescription: String? {
            switch self {
            case .notAnID: return "That isn't a Chrome Web Store link or extension id"
            case .download(let code): return "The Chrome Web Store answered \(code)"
            case .empty: return "The Chrome Web Store has nothing for that id"
            case .notCrx: return "What came back isn't a Chrome extension"
            case .badSignature: return "The extension's signature doesn't hold up"
            case .unpack: return "The extension couldn't be unpacked"
            case .theme: return "Chrome themes aren't supported — MyArc draws its own window"
            }
        }
    }

    /// The Chrome version the store is told it's talking to. Some extensions
    /// set a minimum and the store refuses older callers. Chrome stable as
    /// of writing; worth bumping every few releases.
    static let chromeVersion = "156.0.0.0"

    // MARK: - ids and links

    private static let idPattern = try! NSRegularExpression(pattern: "(?<![a-z])([a-p]{32})(?![a-z])")

    /// Thirty-two letters a–p, wherever they are: a bare id, or a store link.
    static func id(in text: String) -> String? {
        let lower = text.lowercased()
        let range = NSRange(lower.startIndex..., in: lower)
        guard let match = idPattern.firstMatch(in: lower, range: range),
              let found = Range(match.range(at: 1), in: lower)
        else { return nil }
        return String(lower[found])
    }

    static func downloadURL(for id: String) -> URL {
        var parts = URLComponents(string: "https://clients2.google.com/service/update2/crx")!
        parts.queryItems = [
            URLQueryItem(name: "response", value: "redirect"),
            URLQueryItem(name: "prodversion", value: chromeVersion),
            URLQueryItem(name: "acceptformat", value: "crx3"),
            URLQueryItem(name: "x", value: "id=\(id)&installsource=ondemand&uc"),
        ]
        return parts.url!
    }

    // MARK: - fetching

    static func fetch(_ id: String) async throws -> Data {
        var request = URLRequest(url: downloadURL(for: id))
        request.timeoutInterval = 60
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw Refused.download(http.statusCode)
        }
        guard !data.isEmpty else { throw Refused.empty }
        return data
    }

    /// Fetch, check and unpack in one go. Returns the folder it landed in.
    static func install(_ id: String, into folder: URL) async throws -> URL {
        let crx = try await fetch(id)
        let zip = try verifiedZip(crx, id: id)
        try unpack(zip, into: folder)
        if isTheme(folder) {
            try? FileManager.default.removeItem(at: folder)
            throw Refused.theme
        }
        return folder
    }

    static func isTheme(_ folder: URL) -> Bool {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("manifest.json")),
              let manifest = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return false }
        return manifest["theme"] != nil
    }

    static func manifestName(_ folder: URL) -> String? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("manifest.json")),
              let manifest = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        return manifest["name"] as? String
    }

    // MARK: - the signed header

    /// The zip inside a CRX3, once its signature checks out against `id`.
    static func verifiedZip(_ crx: Data, id: String) throws -> Data {
        let bytes = [UInt8](crx)
        guard bytes.count > 12, Array(bytes[0..<4]) == Array("Cr24".utf8) else { throw Refused.notCrx }
        guard le32(bytes, 4) == 3 else { throw Refused.notCrx } // CRX3 only
        let headerSize = Int(le32(bytes, 8))
        guard 12 + headerSize <= bytes.count else { throw Refused.notCrx }
        let header = Array(bytes[12..<(12 + headerSize)])
        let zip = Data(bytes[(12 + headerSize)...])

        // CrxFileHeader: field 2 = RSA proofs, 10000 = signed header data,
        // inside which field 1 is the crx id.
        let fields = protobuf(header)
        guard let signedHeader = fields.first(where: { $0.0 == 10000 })?.1,
              let crxID = protobuf(signedHeader).first(where: { $0.0 == 1 })?.1,
              letters(crxID) == id
        else { throw Refused.badSignature }

        // What the signature covers: a fixed prefix, the signed header's
        // length and bytes, then the zip.
        var message = Data("CRX3 SignedData".utf8)
        message.append(0)
        var length = UInt32(signedHeader.count).littleEndian
        withUnsafeBytes(of: &length) { message.append(contentsOf: $0) }
        message.append(Data(signedHeader))
        message.append(zip)

        // The store adds a proof of its own; the one that counts is the proof
        // whose key hashes to this id.
        let proofs = fields.filter { $0.0 == 2 }.map { protobuf($0.1) }
        let owned = proofs.contains { proof in
            guard let key = proof.first(where: { $0.0 == 1 })?.1,
                  let signature = proof.first(where: { $0.0 == 2 })?.1,
                  letters(Array(SHA256.hash(data: Data(key)).prefix(16))) == id
            else { return false }
            return verify(spki: Data(key), signature: Data(signature), message: message)
        }
        guard owned else { throw Refused.badSignature }
        return zip
    }

    /// Unpacks a zip into `folder`, which is replaced whole.
    static func unpack(_ zip: Data, into folder: URL) throws {
        let files = FileManager.default
        let scratch = files.temporaryDirectory.appendingPathComponent("myarc-crx-\(UUID().uuidString)")
        try files.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: scratch) }

        let archive = scratch.appendingPathComponent("x.zip")
        try zip.write(to: archive)
        let out = scratch.appendingPathComponent("out", isDirectory: true)

        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", archive.path, out.path]
        try ditto.run()
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0,
              files.fileExists(atPath: out.appendingPathComponent("manifest.json").path)
        else { throw Refused.unpack }

        // Nothing an extension needs is a symbolic link, and a link among
        // its files would point anywhere on disk: refuse the package whole.
        if let walk = files.enumerator(at: out, includingPropertiesForKeys: [.isSymbolicLinkKey]) {
            while let item = walk.nextObject() as? URL {
                if (try? item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                    throw Refused.unpack
                }
            }
        }

        try? files.removeItem(at: folder)
        try files.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.moveItem(at: out, to: folder)
    }

    // MARK: - pieces

    private static func le32(_ b: [UInt8], _ at: Int) -> UInt32 {
        UInt32(b[at]) | UInt32(b[at + 1]) << 8 | UInt32(b[at + 2]) << 16 | UInt32(b[at + 3]) << 24
    }

    /// The id's letters: each half-byte becomes a letter from a (0) to p (15).
    static func letters(_ bytes: [UInt8]) -> String {
        String(bytes.flatMap { [$0 >> 4, $0 & 0x0f] }.map { Character(UnicodeScalar(UInt8(97) + $0)) })
    }

    /// Length-delimited protobuf fields, which is all a CRX header holds.
    private static func protobuf(_ b: [UInt8]) -> [(Int, [UInt8])] {
        var out: [(Int, [UInt8])] = []
        var i = 0
        func varint() -> Int? {
            var value = 0, shift = 0
            while i < b.count {
                let byte = Int(b[i]); i += 1
                value |= (byte & 0x7f) << shift
                if byte & 0x80 == 0 { return value }
                shift += 7
                if shift > 56 { return nil }
            }
            return nil
        }
        while i < b.count {
            guard let key = varint() else { break }
            let field = key >> 3, wire = key & 7
            switch wire {
            case 0: _ = varint()
            case 1: i += 8
            case 2:
                guard let length = varint(), i + length <= b.count else { return out }
                out.append((field, Array(b[i..<(i + length)])))
                i += length
            case 5: i += 4
            default: return out
            }
        }
        return out
    }

    /// An RSA public key as Chrome writes it (SubjectPublicKeyInfo DER),
    /// against a PKCS#1 v1.5 SHA-256 signature.
    private static func verify(spki: Data, signature: Data, message: Data) -> Bool {
        var format = SecExternalFormat.formatOpenSSL
        var type = SecExternalItemType.itemTypePublicKey
        var items: CFArray?
        guard SecItemImport(spki as CFData, nil, &format, &type, [], nil, nil, &items) == errSecSuccess,
              let key = (items as? [Any])?.first as! SecKey?
        else { return false }
        return SecKeyVerifySignature(
            key, .rsaSignatureMessagePKCS1v15SHA256,
            message as CFData, signature as CFData, nil
        )
    }
}
