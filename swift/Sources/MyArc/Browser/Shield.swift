import CryptoKit
import WebKit

// Ad and tracker blocking, stopped before the page loads.
//
// A WKContentRuleList is compiled once and enforced inside WebKit's own
// networking: a blocked request is never made, and a hidden slot never gets
// a frame. That is the whole reason this is cheaper than Electron's blocker,
// which had to run JavaScript in every page and answer every request from
// the main process.
//
// Two lists are compiled: a built-in one (below), always available and
// offline, and whatever filter lists have been fetched and converted
// (FilterList). Both are added to a tab's user content controller unless
// blocking is off for the site in front.

@MainActor
final class Shield {
    static let shared = Shield()

    private let store = WKContentRuleListStore.default()
    private var builtIn: WKContentRuleList?
    private var fetched: [WKContentRuleList] = []
    private var compiling = false

    /// Set when compiling failed. Nothing is blocked while this is non-nil,
    /// which is worth saying out loud rather than failing quietly.
    private(set) var trouble: String?

    var enabled = true
    /// Hosts blocking is off for. Backed by bookmarks.json's `adblockOff`.
    var isPaused: (String?) -> Bool = { _ in false }

    private final class Page {
        var host: String?
        var applied: [WKContentRuleList] = []
    }

    private let pages = NSMapTable<WKUserContentController, Page>.weakToStrongObjects()

    // Pages that start loading before the list is ready make their first
    // requests unblocked, which is exactly the requests worth blocking. The
    // first loads of a launch wait for it, up to a second.
    private var held: [() -> Void] = []
    private var settled = false

    func whenReady(_ load: @escaping () -> Void) {
        guard !settled, enabled, compiling else { return load() }
        if held.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                MainActor.assumeIsolated { self?.release() }
            }
        }
        held.append(load)
    }

    private func release() {
        settled = true
        let loads = held
        held = []
        loads.forEach { $0() }
    }

    // MARK: - the built-in list

    /// Third parties whose only job is to watch or to sell. A site's own
    /// scripts are the site, and are never touched.
    private static let unwanted = [
        "doubleclick.net", "googlesyndication.com", "googleadservices.com",
        "googletagservices.com", "google-analytics.com", "googletagmanager.com",
        "adservice.google.com", "amazon-adsystem.com", "adnxs.com", "adsrvr.org",
        "criteo.com", "criteo.net", "taboola.com", "outbrain.com",
        "rubiconproject.com", "pubmatic.com", "openx.net", "casalemedia.com",
        "smartadserver.com", "sharethrough.com", "indexww.com", "bidswitch.net",
        "33across.com", "teads.tv", "moatads.com", "adroll.com",
        "scorecardresearch.com", "quantserve.com", "chartbeat.com",
        "hotjar.com", "mouseflow.com", "fullstory.com", "clarity.ms",
        "mixpanel.com", "amplitude.com", "segment.com", "segment.io",
        "branch.io", "appsflyer.com", "adjust.com", "analytics.tiktok.com",
        "connect.facebook.net", "ads-twitter.com", "analytics.twitter.com",
        "intergient.com", "btloader.com", "ad-delivery.net",
        "confiant-integrations.net", "imrworldwide.com", "smartclip.net",
    ]

    /// Slots that are reliably an advertisement and nothing else, plus the
    /// empty boxes a site holds open for one. Kept short on purpose: a
    /// generous cosmetic list is how a blocker starts eating the page.
    private static let slots = [
        ".adsbygoogle", "ins.adsbygoogle", "[id^=\"google_ads_\"]",
        "[id^=\"div-gpt-ad\"]", "[id^=\"taboola-\"]", "#taboola-below-article",
        "iframe[src*=\"doubleclick.net\"]", "iframe[src*=\"googlesyndication\"]",
        "iframe[src*=\"amazon-adsystem\"]",
        ".ad-slot", ".ad-slot-container", ".ad-leaderboard", ".ad-billboard",
        ".ad-mpu", ".ad-mrec", ".ad-unit", ".adunit", ".adslot", ".dfp-ad", ".gpt-ad",
    ]

    /// The URL filter that matches a domain and its subdomains. WebKit hands
    /// the rules a canonical URL, so the host ends at a port or a slash.
    static func networkFilter(for domain: String) -> String {
        let escaped = domain.replacingOccurrences(of: ".", with: "\\.")
        return "^https?://([^/]+\\.)?\(escaped)[:/]"
    }

    private static func builtInRules() -> [[String: Any]] {
        var rules: [[String: Any]] = unwanted.map { domain in
            [
                "trigger": ["url-filter": networkFilter(for: domain), "load-type": ["third-party"]],
                "action": ["type": "block"],
            ]
        }
        rules.append([
            "trigger": ["url-filter": ".*"],
            "action": ["type": "css-display-none", "selector": slots.joined(separator: ", ")],
        ])
        return rules
    }

    // MARK: - compiling

    func prepare() {
        compileBuiltIn()
        FilterList.shared.restore { [weak self] lists in
            self?.fetched = lists
            self?.apply()
        }
    }

    private func compileBuiltIn() {
        guard builtIn == nil, !compiling, let store else {
            if store == nil { trouble = "WebKit has nowhere to compile the block list" }
            return
        }
        guard let data = try? JSONSerialization.data(withJSONObject: Shield.builtInRules(), options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8)
        else {
            trouble = "Couldn't build the block list"
            return
        }
        // The sorted JSON is both what WebKit compiles and the identity of
        // the compiled result, so a changed list gets a new identifier and
        // an unchanged one is loaded from the store instead of rebuilt.
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let identifier = "myarc-shield-" + hash
        compiling = true

        store.lookUpContentRuleList(forIdentifier: identifier) { [weak self] found, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let found { return self.ready(found, identifier: identifier) }
                store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json) { compiled, error in
                    MainActor.assumeIsolated {
                        guard let compiled else {
                            self.compiling = false
                            self.trouble = error?.localizedDescription ?? "Compiling the block list failed"
                            self.release()
                            return
                        }
                        self.ready(compiled, identifier: identifier)
                    }
                }
            }
        }
    }

    private func ready(_ compiled: WKContentRuleList, identifier: String) {
        compiling = false
        trouble = nil
        builtIn = compiled
        apply()
        release()
        // Drop older builds of our own list; leave everyone else's alone.
        store?.getAvailableContentRuleListIdentifiers { [weak store] identifiers in
            for old in identifiers ?? [] where old != identifier && old.hasPrefix("myarc-shield-") {
                store?.removeContentRuleList(forIdentifier: old) { _ in }
            }
        }
    }

    func setFetched(_ lists: [WKContentRuleList]) {
        fetched = lists
        apply()
    }

    var isReady: Bool { builtIn != nil }
    var listCount: Int { (builtIn == nil ? 0 : 1) + fetched.count }
    var fetchedCount: Int { fetched.count }

    // MARK: - applying

    /// Register a new tab's controller, and tell it which site is in front:
    /// the host decides whether blocking is on for this page.
    func tune(_ controller: WKUserContentController, host: String?) {
        let page = pages.object(forKey: controller) ?? Page()
        page.host = host
        pages.setObject(page, forKey: controller)
        set(controller, page: page)
    }

    func protect(_ controller: WKUserContentController) {
        tune(controller, host: pages.object(forKey: controller)?.host)
    }

    private func set(_ controller: WKUserContentController, page: Page) {
        let on = enabled && !isPaused(page.host)
        let wanted = on ? ([builtIn].compactMap { $0 } + fetched) : []
        guard !page.applied.elementsEqual(wanted, by: { $0 === $1 }) else { return }
        page.applied.forEach { controller.remove($0) }
        wanted.forEach { controller.add($0) }
        page.applied = wanted
    }

    /// Re-apply to every live tab, after the list changes or a site is
    /// switched on or off.
    func apply() {
        for case let controller as WKUserContentController in pages.keyEnumerator().allObjects {
            guard let page = pages.object(forKey: controller) else { continue }
            set(controller, page: page)
        }
    }
}
