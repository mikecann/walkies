import Foundation

// The What's new tour's data and rules. The release notes are `shared/whats-new.json`,
// bundled with the app (Android reads the same file), one entry per app version. Feature
// requests that shipped on Chef (Seth's feedback board) since you last looked are added
// to the end as pages of their own. Everything here is plain values, so the tests can
// check every rule without the app.

/// One app version's notes: a page per change, and maybe a web page with the rest.
nonisolated struct WhatsNewRelease: Decodable, Equatable, Sendable {
    var version: String
    var detailsUrl: URL?
    var pages: [WhatsNewPage]

    private enum CodingKeys: String, CodingKey { case version, detailsUrl, pages }

    init(version: String, detailsUrl: URL? = nil, pages: [WhatsNewPage]) {
        self.version = version
        self.detailsUrl = detailsUrl
        self.pages = pages
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(String.self, forKey: .version)
        // null or "" means there's no page to link to.
        detailsUrl = try container.decodeIfPresent(String.self, forKey: .detailsUrl)
            .flatMap { $0.isEmpty ? nil : URL(string: $0) }
        pages = try container.decode([WhatsNewPage].self, forKey: .pages)
    }
}

/// One change: its picture and what it says.
nonisolated struct WhatsNewPage: Decodable, Equatable, Sendable {
    /// Which picture goes above the words. Each is drawn in code over the treasure map.
    enum Art: String, Decodable, Sendable {
        /// A trail drawing itself to a folded map.
        case trailToMap
        /// Hex tiles popping in, with the spyglass.
        case hexGrid
        /// Clouds sliding off a trail, with the walking shoe.
        case cloudsClearing
        /// Two phones, a pin vanishing from both.
        case twoPhones
        /// A trail to the lightbulb: something someone asked for on Chef.
        case request

        /// An art kind this version doesn't know draws as the plain one.
        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Art(rawValue: raw) ?? .request
        }
    }

    var art: Art
    var text: String
    /// A few plain words said first, for pages that aren't from the release notes.
    var label: String?

    /// What's read out and shown: the label, if any, then the text.
    var words: String {
        guard let label else { return text }
        return "\(label): \(text)"
    }
}

/// `chef:whatsNew` row: a feature request that shipped, in the words Mike wrote for it.
nonisolated struct ChefShippedRequest: Decodable, Equatable, Sendable {
    var id: String
    var text: String
    var shippedAtMs: Double

    private enum CodingKeys: String, CodingKey {
        case id, text
        case shippedAtMs = "at"
    }
}

/// What a tour shows, and what seeing it covers.
nonisolated struct WhatsNewTour: Equatable, Sendable, Identifiable {
    let id = UUID()
    var pages: [WhatsNewPage]
    var detailsUrl: URL?
    /// When Chef was asked what shipped, if it answered. Dismissing marks everything up to
    /// then as seen, as ChefKit's own sheet did.
    var chefFetchedAtMs: Double?
}

/// What this phone has already been shown, kept in UserDefaults.
nonisolated struct WhatsNewSeen: Codable, Equatable, Sendable {
    /// The app version whose notes were last seen. Nil on a phone that had Walkies before
    /// the tour existed, so the first tour still shows it.
    var version: String?
    /// Chef requests that shipped up to here have been seen (ms since 1970).
    var chefShippedAtMs: Double?
}

nonisolated enum WhatsNewRules {
    /// "You asked for this": the plain words before a shipped Chef request.
    static let chefLabel = "You asked for this"
    /// Where ChefKit kept the last time its own What's new sheet was seen (ms since 1970).
    static let chefKitSeenKey = "ChefKit.whatsNewSeen.chef"

    static func listReleases(from data: Data) -> [WhatsNewRelease] {
        struct File: Decodable { var releases: [WhatsNewRelease] }
        return (try? JSONDecoder().decode(File.self, from: data))?.releases ?? []
    }

    /// -1, 0 or 1, comparing dotted versions by number: 1.0.10 is after 1.0.9, and 1.1 is 1.1.0.
    static func compareVersions(_ a: String, _ b: String) -> Int {
        let left = a.split(separator: ".").map { Int($0) ?? 0 }
        let right = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(left.count, right.count) {
            let l = i < left.count ? left[i] : 0
            let r = i < right.count ? right[i] : 0
            if l != r { return l < r ? -1 : 1 }
        }
        return 0
    }

    /// The newest release this app version has, for Settings' "What's new".
    static func findLatestRelease(in releases: [WhatsNewRelease], appVersion: String) -> WhatsNewRelease? {
        releases
            .filter { compareVersions($0.version, appVersion) <= 0 && !$0.pages.isEmpty }
            .max { compareVersions($0.version, $1.version) < 0 }
    }

    /// The newest release this app version has, if it's newer than the one last seen.
    static func findUnseenRelease(in releases: [WhatsNewRelease], appVersion: String, seenVersion: String?) -> WhatsNewRelease? {
        guard let latest = findLatestRelease(in: releases, appVersion: appVersion) else { return nil }
        guard let seenVersion else { return latest }
        return compareVersions(latest.version, seenVersion) > 0 ? latest : nil
    }

    /// A page for each request that shipped after `seenAtMs`, oldest first, once each.
    static func listChefPages(_ requests: [ChefShippedRequest], after seenAtMs: Double) -> [WhatsNewPage] {
        var ids = Set<String>()
        return requests
            .filter { $0.shippedAtMs > seenAtMs }
            .sorted { $0.shippedAtMs < $1.shippedAtMs }
            .compactMap { request in
                let text = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty, ids.insert(request.id).inserted else { return nil }
                return WhatsNewPage(art: .request, text: text, label: chefLabel)
            }
    }

    /// The release's pages then Chef's, or nil when there's nothing to show.
    static func findTour(release: WhatsNewRelease?, chefPages: [WhatsNewPage], chefFetchedAtMs: Double?) -> WhatsNewTour? {
        let pages = (release?.pages ?? []) + chefPages
        guard !pages.isEmpty else { return nil }
        return WhatsNewTour(pages: pages, detailsUrl: release?.detailsUrl, chefFetchedAtMs: chefFetchedAtMs)
    }

    /// What counts as seen when the tour first looks on this phone. A fresh install has seen
    /// everything up to now. A phone that had Walkies before the tour has seen no release
    /// notes yet, and whatever ChefKit's own sheet last showed.
    static func getSeenAtLaunch(stored: WhatsNewSeen?, chefKitSeenAtMs: Double?, isFreshInstall: Bool,
                                appVersion: String, nowMs: Double) -> WhatsNewSeen {
        if let stored { return stored }
        if isFreshInstall { return WhatsNewSeen(version: appVersion, chefShippedAtMs: nowMs) }
        return WhatsNewSeen(version: nil, chefShippedAtMs: chefKitSeenAtMs ?? nowMs)
    }

    /// Seen once a tour's dismissed: this version's notes, and Chef's up to when it was asked.
    /// Neither ever goes backwards.
    static func getSeenAfterDismissing(_ tour: WhatsNewTour, seen: WhatsNewSeen, appVersion: String) -> WhatsNewSeen {
        var next = seen
        if next.version.map({ compareVersions(appVersion, $0) > 0 }) ?? true { next.version = appVersion }
        if let fetchedAtMs = tour.chefFetchedAtMs {
            next.chefShippedAtMs = max(fetchedAtMs, seen.chefShippedAtMs ?? 0)
        }
        return next
    }
}
