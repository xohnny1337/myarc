import CryptoKit
import WebKit

// The filter lists — the same EasyList and EasyPrivacy uBlock Origin uses —
// converted into WebKit content rules and compiled once.
//
// WebKit's own blocker is the engine, so a list has to be translated into its
// rule format rather than interpreted at run time. That costs one conversion
// when a list is fetched and nothing afterwards: no JavaScript in the page,
// no request round-trip through the app.
//
// The rules are built as JSON text rather than as dictionaries. A hundred and
// twenty thousand Swift dictionaries cost most of a gigabyte to hold and
// another copy to serialize; the same rules as text are a few tens of
// megabytes, and WebKit wants text anyway.
//
// WebKit takes at most 150,000 rules per compiled list, so a converted list
// is cut into chunks, and every chunk carries every exception, because an
// exception can only undo rules in the list it is in.

enum Rules {
    private static let chunkLimit = 150_000
    private static let maxChunks = 8
    private static let selectorsPerRule = 1_000

    private static let resourceTypes: [String: [String]] = [
        "script": ["script"], "image": ["image"], "stylesheet": ["style-sheet"],
        "font": ["font"], "media": ["media"], "xmlhttprequest": ["raw", "fetch"],
        "xhr": ["raw", "fetch"], "subdocument": ["child-document"], "popup": ["popup"],
        "websocket": ["websocket"], "other": ["other"], "ping": ["ping"],
    ]

    /// Rules are emitted in this order inside every chunk: an exception undoes
    /// what came before it, so exceptions go last.
    private enum Kind: Int, CaseIterable {
        case generic, genericException, site, cosmeticException, block, exception
        var isException: Bool { self == .genericException || self == .cosmeticException || self == .exception }
    }

    /// What WebKit matches on. Only the fields these lists actually use.
    private struct Trigger {
        var urlFilter = ".*"
        var caseSensitive = false
        var topCaseSensitive = false
        var loadType: String?
        var resourceTypes: [String] = []
        var ifDomain: [String] = []
        var unlessDomain: [String] = []
        var ifTopURL: [String] = []

        var hasDomains: Bool { !ifDomain.isEmpty || !unlessDomain.isEmpty }

        func json() -> String {
            var parts = ["\"url-filter\":\(quote(urlFilter))"]
            if caseSensitive { parts.append("\"url-filter-is-case-sensitive\":true") }
            if topCaseSensitive { parts.append("\"top-url-filter-is-case-sensitive\":true") }
            if let loadType { parts.append("\"load-type\":[\(quote(loadType))]") }
            if !resourceTypes.isEmpty { parts.append("\"resource-type\":\(list(resourceTypes))") }
            if !ifDomain.isEmpty { parts.append("\"if-domain\":\(list(ifDomain))") }
            if !unlessDomain.isEmpty { parts.append("\"unless-domain\":\(list(unlessDomain))") }
            if !ifTopURL.isEmpty { parts.append("\"if-top-url\":\(list(ifTopURL))") }
            return "{" + parts.joined(separator: ",") + "}"
        }
    }

    private enum Action {
        case block
        case ignorePrevious
        case hide(String)

        func json() -> String {
            switch self {
            case .block: return "{\"type\":\"block\"}"
            case .ignorePrevious: return "{\"type\":\"ignore-previous-rules\"}"
            case .hide(let selector): return "{\"type\":\"css-display-none\",\"selector\":\(quote(selector))}"
            }
        }
    }

    private static func rule(_ trigger: Trigger, _ action: Action) -> String {
        "{\"trigger\":\(trigger.json()),\"action\":\(action.json())}"
    }

    /// JSON string escaping, by hand, because this runs 120,000 times.
    static func quote(_ text: String) -> String {
        var out = "\""
        out.reserveCapacity(text.utf8.count + 2)
        for character in text.unicodeScalars {
            switch character {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if character.value < 0x20 {
                    out += String(format: "\\u%04x", character.value)
                } else {
                    out.unicodeScalars.append(character)
                }
            }
        }
        return out + "\""
    }

    private static func list(_ items: [String]) -> String {
        "[" + items.map(quote).joined(separator: ",") + "]"
    }

    struct Converted {
        /// Each chunk is a complete JSON array, ready for WebKit.
        var chunks: [String]
        var count: Int
        var skipped: Int
    }

    static func convert(_ text: String) -> Converted {
        var groups = [[String]](repeating: [], count: Kind.allCases.count)
        var generic: [String] = []
        var count = 0
        var skipped = 0
        let lines = text.split(whereSeparator: \.isNewline)

        // Exceptions are repeated in every chunk, so reserve their room first.
        var exceptions = 0
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("@@") else { continue }
            if !unsupportedCosmetic(line), !line.contains("##"),
               let (kind, rules) = network(line), rules.count < chunkLimit - exceptions {
                groups[kind.rawValue] += rules
                exceptions += rules.count
            } else {
                skipped += 1
            }
        }

        let capacity = chunkLimit - exceptions
        let limit = capacity * maxChunks

        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("!") || line.hasPrefix("@@")
                || (line.hasPrefix("[") && line.lowercased().hasPrefix("[adblock")) { continue }
            guard count < limit || (!generic.isEmpty && generic.count < selectorsPerRule) else {
                skipped += 1
                continue
            }
            if unsupportedCosmetic(line) {
                skipped += 1
            } else if let split = line.range(of: "##") {
                let sites = String(line[..<split.lowerBound])
                let selector = String(line[split.upperBound...]).trimmingCharacters(in: .whitespaces)
                guard supported(selector) else { skipped += 1; continue }
                if sites.isEmpty {
                    // Generic hiding: many selectors share one rule.
                    if generic.count == selectorsPerRule {
                        groups[Kind.generic.rawValue].append(cosmetic(generic.joined(separator: ", "), Trigger()))
                        generic.removeAll(keepingCapacity: true)
                    }
                    if generic.isEmpty { count += 1 }
                    generic.append(selector)
                } else if count < limit, var trigger = domains(sites, separator: ",") {
                    trigger.urlFilter = ".*"
                    groups[Kind.site.rawValue].append(cosmetic(selector, trigger))
                    count += 1
                } else {
                    skipped += 1
                }
            } else if let (kind, rules) = network(line), rules.count <= limit - count {
                groups[kind.rawValue] += rules
                count += rules.count
            } else {
                skipped += 1
            }
        }
        if !generic.isEmpty {
            groups[Kind.generic.rawValue].append(cosmetic(generic.joined(separator: ", "), Trigger()))
        }
        guard count + exceptions > 0 else { return Converted(chunks: [], count: 0, skipped: skipped) }

        let chunkCount = max(1, (count + capacity - 1) / capacity)
        var offsets = [Int](repeating: 0, count: groups.count)
        var chunks: [String] = []
        chunks.reserveCapacity(chunkCount)

        for _ in 0..<chunkCount {
            var available = capacity
            var body = ""
            var first = true
            func append(_ rules: ArraySlice<String>) {
                for rule in rules {
                    if first { first = false } else { body += "," }
                    body += rule
                }
            }
            for kind in Kind.allCases {
                let index = kind.rawValue
                if kind.isException {
                    append(groups[index][...])
                } else {
                    let start = offsets[index]
                    let end = min(groups[index].count, start + available)
                    append(groups[index][start..<end])
                    offsets[index] = end
                    available -= end - start
                }
            }
            chunks.append("[" + body + "]")
        }
        return Converted(chunks: chunks, count: count + exceptions, skipped: skipped)
    }

    // MARK: - cosmetic

    /// Procedural and scriptlet syntax, none of which WebKit's blocker has.
    private static func unsupportedCosmetic(_ line: String) -> Bool {
        ["#@#", "#?#", "#$#", "#%#", "#@?#", "#@$#", "#@%#"].contains { line.contains($0) }
    }

    private static func supported(_ selector: String) -> Bool {
        let unsupported = [":has-text(", ":contains(", ":matches-", ":upward(", ":xpath(",
                           ":min-text-length(", ":watch-attr(", ":remove(", ":style(",
                           ":nth-ancestor(", ":contains-", ":-abp-"]
        let lower = selector.lowercased()
        return !selector.isEmpty && !selector.hasPrefix("+js") && !selector.hasPrefix("^")
            && !unsupported.contains(where: lower.contains)
    }

    private static func cosmetic(_ selector: String, _ trigger: Trigger) -> String {
        var trigger = trigger
        trigger.urlFilter = ".*"
        return rule(trigger, .hide(selector))
    }

    // MARK: - network

    private static func domains(_ text: String, separator: Character) -> Trigger? {
        var includes: [String] = []
        var excludes: [String] = []
        for item in text.lowercased().split(separator: separator, omittingEmptySubsequences: false) {
            let negated = item.hasPrefix("~")
            let host = negated ? item.dropFirst() : item[...]
            guard validDomain(host) else { return nil }
            if negated { excludes += [String(host), "*" + host] } else { includes += [String(host), "*" + host] }
        }
        // WebKit takes one or the other, never both.
        guard includes.isEmpty || excludes.isEmpty else { return nil }
        var trigger = Trigger()
        trigger.ifDomain = includes
        trigger.unlessDomain = excludes
        return trigger
    }

    private static func validDomain(_ host: Substring) -> Bool {
        !host.isEmpty && !host.hasPrefix(".") && !host.hasSuffix(".") && !host.contains("..")
            && host.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) }
    }

    private static func network(_ line: String) -> (Kind, [String])? {
        let exception = line.hasPrefix("@@")
        let filter = exception ? line.dropFirst(2) : line[...]
        // Options start at the first $ that isn't inside a /regex/.
        let regexEnd = filter.hasPrefix("/") ? filter.lastIndex(of: "/") : nil
        let from = regexEnd.map { filter.index(after: $0) } ?? filter.startIndex
        let optionStart = filter[from...].firstIndex(of: "$")
        let pattern = filter[..<(optionStart ?? filter.endIndex)]
        let options = optionStart
            .map { filter[filter.index(after: $0)...].lowercased().split(separator: ",", omittingEmptySubsequences: false) } ?? []
        guard let patterns = patterns(for: pattern) else { return nil }

        var trigger = Trigger()
        var types: Set<String> = []
        var scope: Kind?

        for option in options {
            switch option {
            case "third-party", "3p":
                guard trigger.loadType == nil else { return nil }
                trigger.loadType = "third-party"
            case "~third-party", "1p":
                guard trigger.loadType == nil else { return nil }
                trigger.loadType = "first-party"
            case "match-case":
                trigger.caseSensitive = true
            case "important":
                break // WebKit has no priorities; the rule still blocks
            case "document", "elemhide", "generichide":
                guard exception, scope == nil else { return nil }
                scope = option == "document" ? .exception : (option == "elemhide" ? .cosmeticException : .genericException)
            case let value where value.hasPrefix("domain="):
                guard !trigger.hasDomains,
                      let domains = domains(String(value.dropFirst("domain=".count)), separator: "|")
                else { return nil }
                trigger.ifDomain = domains.ifDomain
                trigger.unlessDomain = domains.unlessDomain
            default:
                guard let mapped = resourceTypes[String(option)] else { return nil }
                types.formUnion(mapped)
            }
        }

        let action: Action = exception ? .ignorePrevious : .block

        if let scope {
            // A whole-page exception is keyed on the top URL, and WebKit
            // allows only one top-level condition alongside it.
            guard types.isEmpty, !trigger.hasDomains, trigger.loadType == nil else { return nil }
            if trigger.caseSensitive {
                trigger.caseSensitive = false
                trigger.topCaseSensitive = true
            }
            trigger.urlFilter = ".*"
            trigger.ifTopURL = patterns
            return (scope, [rule(trigger, action)])
        }
        if !types.isEmpty { trigger.resourceTypes = types.sorted() }
        return (exception ? .exception : .block, patterns.map { pattern in
            var match = trigger
            match.urlFilter = pattern
            return rule(match, action)
        })
    }

    /// An Adblock pattern as one or more WebKit url-filter regexes.
    private static func patterns(for filter: Substring) -> [String]? {
        guard !filter.isEmpty, filter.utf8.allSatisfy({ (32...126).contains($0) }) else { return nil }
        if filter.count > 2, filter.hasPrefix("/"), filter.hasSuffix("/") {
            let regex = String(filter.dropFirst().dropLast())
            return supportedRegex(regex) ? [regex] : nil
        }
        var rest = filter
        var prefix = ""
        var hostLength = 0
        var domainOnly = false

        if rest.hasPrefix("||") {
            rest = rest.dropFirst(2)
            let host = rest.prefix { $0.isLetter || $0.isNumber || ".-_*".contains($0) }
            guard host.contains(where: { $0.isLetter || $0.isNumber }),
                  validDomain(Substring(host.replacingOccurrences(of: "*", with: "x")))
            else { return nil }
            hostLength = host.count
            domainOnly = rest.dropFirst(hostLength) == "^"
            prefix = "^[a-z][a-z0-9+.\\-]*://([^/?#@]+@)?([^/:?#@]+\\.)?"
        } else if rest.hasPrefix("|") {
            rest = rest.dropFirst()
            prefix = "^"
        }

        let anchoredEnd = rest.hasSuffix("|")
        if anchoredEnd { rest = rest.dropLast() }
        guard !rest.isEmpty, !rest.contains("|") else { return nil }
        let trailingSeparator = rest.hasSuffix("^")
        if trailingSeparator { rest = rest.dropLast() }
        guard rest.contains(where: { $0 != "*" && $0 != "^" }) else { return nil }

        let separator = "[^A-Za-z0-9_.%\\-]"
        var pattern = prefix
        var wildcard = false
        for (offset, character) in rest.enumerated() {
            switch character {
            case "*":
                if !wildcard { pattern += offset < hostLength ? "[^/:?#@]*" : ".*" }
            case "^":
                pattern += separator
            default:
                if "\\.[]{}()+?$".contains(character) { pattern += "\\" }
                pattern.append(character)
            }
            wildcard = character == "*"
        }
        let end = anchoredEnd ? "$" : ""
        if domainOnly {
            // Require the path boundary even after a port, so a URL with
            // credentials in it can't match the host.
            return [pattern + "(:[0-9]+)?[/?#]"]
        }
        // WebKit has no alternation, so a trailing separator becomes two
        // rules: a boundary character, or the end of the URL.
        return trailingSeparator ? [pattern + separator + end, pattern + "$"] : [pattern + end]
    }

    /// WebKit's url-filter takes a subset of regex. Admit only what it runs.
    private static func supportedRegex(_ regex: String) -> Bool {
        let atom = #"(?:\\[\\./\[\]{}()*+?$^\-|]|[^\[\]\\(){}|^$*+?]|\[\^?(?:[A-Za-z0-9_.:/?=&%#@]|-)+\])"#
        let subset = #"^\^?(?:"# + atom + #"[?+*]?)+\$?$"#
        guard regex.utf8.count <= 512, regex.range(of: subset, options: .regularExpression) != nil,
              let expression = try? NSRegularExpression(pattern: regex)
        else { return false }
        return expression.firstMatch(in: "", range: NSRange(location: 0, length: 0)) == nil
    }
}

/// Fetches the lists, converts them, compiles them, and keeps the compiled
/// result in WebKit's store so a launch costs nothing.
@MainActor
final class FilterList {
    static let shared = FilterList()

    struct Source {
        var name: String
        var url: URL
    }

    /// The two lists uBlock Origin enables by default that WebKit's rule
    /// format can express.
    static let sources: [Source] = [
        Source(name: "EasyList", url: URL(string: "https://easylist.to/easylist/easylist.txt")!),
        Source(name: "EasyPrivacy", url: URL(string: "https://easylist.to/easylist/easyprivacy.txt")!),
    ]

    private let defaults = UserDefaults.standard
    private let identifiersKey = "filters.identifiers"
    private let fetchedKey = "filters.fetchedAt"
    private let countKey = "filters.ruleCount"
    private let refreshAfter: TimeInterval = 3 * 24 * 60 * 60

    private(set) var status: String?
    private var working = false

    var ruleCount: Int { defaults.integer(forKey: countKey) }

    /// Loads what was compiled last time, then refreshes it if it's stale.
    func restore(_ done: @escaping ([WKContentRuleList]) -> Void) {
        let identifiers = defaults.stringArray(forKey: identifiersKey) ?? []
        guard let store = WKContentRuleListStore.default(), !identifiers.isEmpty else {
            done([])
            refreshIfStale()
            return
        }
        Task { @MainActor in
            var lists: [WKContentRuleList] = []
            for identifier in identifiers {
                do {
                    if let list = try await store.contentRuleList(forIdentifier: identifier) {
                        lists.append(list)
                    } else {
                        print("filters: \(identifier) not in the store")
                    }
                } catch {
                    print("filters: \(identifier) -> \(error.localizedDescription)")
                }
            }
            // A partial set is no set: an exception missing from one chunk
            // would leave a site broken with no way to tell.
            done(lists.count == identifiers.count ? lists : [])
            self.refreshIfStale()
        }
    }

    private func refreshIfStale() {
        let last = defaults.double(forKey: fetchedKey)
        let age = Date().timeIntervalSince1970 - last
        if last == 0 || age > refreshAfter { refresh() }
    }

    /// Fetch, convert and compile. Safe to call again; it won't overlap.
    func refresh(_ done: (@MainActor (String) -> Void)? = nil) {
        guard !working else { return }
        working = true
        status = "Updating filter lists…"

        Task { @MainActor in
            defer { working = false }
            var text = ""
            for source in FilterList.sources {
                do {
                    var request = URLRequest(url: source.url)
                    request.timeoutInterval = 60
                    let (data, response) = try await URLSession.shared.data(for: request)
                    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                          let body = String(data: data, encoding: .utf8)
                    else { throw URLError(.badServerResponse) }
                    text += body + "\n"
                } catch {
                    self.status = "Couldn't fetch \(source.name)"
                    done?(self.status!)
                    return
                }
            }

            // Converting a few megabytes of filters is real work; keep it off
            // the main thread so the window stays live.
            let converted = await Task.detached(priority: .utility) { Rules.convert(text) }.value
            guard !converted.chunks.isEmpty, let store = WKContentRuleListStore.default() else {
                self.status = "Nothing in those lists could be converted"
                done?(self.status!)
                return
            }

            var identifiers: [String] = []
            var lists: [WKContentRuleList] = []
            for (index, json) in converted.chunks.enumerated() {
                let hash = SHA256.hash(data: Data(json.utf8))
                    .map { String(format: "%02x", $0) }.joined().prefix(16)
                let identifier = "myarc-filters-\(hash)-\(index)"
                if let found = try? await store.contentRuleList(forIdentifier: identifier) {
                    identifiers.append(identifier)
                    lists.append(found)
                    continue
                }
                do {
                    let compiled = try await store.compileContentRuleList(
                        forIdentifier: identifier, encodedContentRuleList: json
                    )
                    if let compiled {
                        identifiers.append(identifier)
                        lists.append(compiled)
                    }
                } catch {
                    self.status = "Compiling the filter lists failed"
                    done?(self.status!)
                    return
                }
            }

            self.defaults.set(identifiers, forKey: self.identifiersKey)
            self.defaults.set(Date().timeIntervalSince1970, forKey: self.fetchedKey)
            self.defaults.set(converted.count, forKey: self.countKey)
            Shield.shared.setFetched(lists)

            // Throw away chunks from an older build of the lists.
            let keep = Set(identifiers)
            store.getAvailableContentRuleListIdentifiers { old in
                for identifier in old ?? [] where identifier.hasPrefix("myarc-filters-") && !keep.contains(identifier) {
                    store.removeContentRuleList(forIdentifier: identifier) { _ in }
                }
            }

            let rules = converted.count
            self.status = "\(rules.formatted()) rules from \(FilterList.sources.count) lists"
            done?(self.status!)
        }
    }
}
