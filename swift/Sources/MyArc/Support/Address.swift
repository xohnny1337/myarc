import Foundation

// Turning what you typed into a URL, and reading hosts back out. Same rules
// as the Electron build's toURL() so the command bar behaves identically.
enum Address {
    static let searchPrefix = "https://www.google.com/search?q="

    static func url(from input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        // Anything with whitespace in it is a search, not an address.
        if text.rangeOfCharacter(from: .whitespaces) != nil { return search(text) }

        if matches(text, #"^[a-z][a-z\d+.-]*://"#) || matches(text, #"^(about|data|file|view-source):"#) {
            return URL(string: text)
        }
        if matches(text, #"^(localhost|127\.0\.0\.1|\[::1\])(:\d+)?(/|$)"#) {
            return URL(string: "http://" + text)
        }
        if matches(text, #"^[^/]+\.[a-z]{2,}(:\d+)?(/|$)"#) || matches(text, #"^\d{1,3}(\.\d{1,3}){3}(:\d+)?(/|$)"#) {
            return URL(string: "https://" + text)
        }
        return search(text)
    }

    static func search(_ text: String) -> URL? {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.~")
        let escaped = text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
        return URL(string: searchPrefix + escaped)
    }

    /// The host of an http(s) URL, or nil for anything else.
    static func host(of url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host(), !host.isEmpty
        else { return nil }
        return host.lowercased()
    }

    static func host(of string: String?) -> String? {
        guard let string, let url = URL(string: string) else { return nil }
        return host(of: url)
    }

    /// Same site ignoring a leading www., for keeping a bookmark's icon.
    static func sameSite(_ a: String?, _ b: String?) -> Bool {
        guard let a = host(of: a)?.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression),
              let b = host(of: b)?.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
        else { return false }
        return a == b
    }

    /// What the address bar shows: the host, bare, with the path dimmed away.
    static func pretty(_ string: String?) -> String {
        guard let string, !string.isEmpty else { return "Search or Enter URL" }
        guard let url = URL(string: string) else { return string }
        if url.scheme == "file" { return url.lastPathComponent }
        guard let host = url.host() else { return string }
        let path = url.path()
        let shown = host.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
        return path.isEmpty || path == "/" ? shown : shown + path
    }

    /// History and the command bar key pages by URL without the fragment.
    static func key(_ string: String) -> String? {
        guard var parts = URLComponents(string: string), let scheme = parts.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = parts.host, !host.isEmpty,
              host != "accounts.google.com" // sign-in flows are full of one-time tokens
        else { return nil }
        parts.fragment = nil
        return parts.string
    }

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}
