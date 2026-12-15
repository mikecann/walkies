import Foundation
import Observation
import UIKit

/// When the What's new tour comes up (WhatsNew.swift has what's in it).
///
/// - Once per launch it works out what's new: the newest release notes this version has,
///   if you haven't seen them, then any Chef requests that shipped since you last looked.
///   Walkies owns the one popup, so ChefKit's own sheet is switched off (WalkiesApp.swift).
/// - It waits until the map's on screen with nothing going on: no walk going or starting,
///   no celebration, secret, sheet or alert. If that doesn't happen this launch, it's next
///   launch.
/// - Dismissing it any way marks it seen. A fresh install has seen everything already.
/// - Settings' "What's new" plays the latest release's pages again, any time.
///
/// One of these lives for the app's run; tests make a new one for a new launch.
@Observable
final class WhatsNewPrompt {
    /// The tour's life this launch. Every move it can make is in `after(_:)`, and nothing
    /// else changes it.
    enum Phase: Equatable {
        /// Hasn't looked yet.
        case notChecked
        /// Asking Chef what's shipped.
        case checking
        /// Something's new, waiting for the map to be idle.
        case waitingForMap(WhatsNewTour)
        case showing(WhatsNewTour)
        /// Seen, or nothing new: nothing more this launch, apart from a replay.
        case finished

        enum Event: Equatable {
            case startCheck
            /// What's new, or nil if nothing is.
            case found(WhatsNewTour?)
            case mapIdle
            /// Settings' "What's new".
            case replay(WhatsNewTour)
            /// Skip, Done, a swipe down or a tap outside.
            case dismiss
        }

        /// Where the tour goes on `event`, or nil if that isn't a move it can make from here.
        func after(_ event: Event) -> Phase? {
            switch (self, event) {
            case (.notChecked, .startCheck): .checking
            case (.checking, .found(let tour?)): .waitingForMap(tour)
            case (.checking, .found(nil)): .finished
            case (.waitingForMap(let tour), .mapIdle): .showing(tour)
            case (.showing, .dismiss): .finished
            // One at a time: a replay never stacks on a tour that's showing.
            case (.showing, .replay): nil
            case (_, .replay(let tour)): .showing(tour)
            default: nil
            }
        }
    }

    /// How long the map has to be idle before the tour comes up, so it doesn't land while
    /// the map's still flying in or something else is about to open.
    static let settleDelayMs = 1_500
    /// How often to look again while something else is in the way.
    static let recheckDelayMs = 500
    /// Longest to wait for Chef before going on without it (it's asked again next launch).
    static let chefTimeoutMs = 8_000

    private static let seenKey = "whatsNewSeen"

    private let defaults: UserDefaults
    private let releases: [WhatsNewRelease]
    private let appVersion: String
    private let now: () -> Date
    private let fetchChefShipped: @Sendable (_ sinceMs: Double) async -> [ChefShippedRequest]?
    private let chefTimeoutMs: Int

    private(set) var phase: Phase = .notChecked
    /// Nil until `noteLaunch`, which has to know whether this is a fresh install.
    private(set) var seen: WhatsNewSeen?

    /// Debug only: show the tour whatever's been seen (`-forceWhatsNew`), start on a page
    /// (`-whatsNewPage 3`, from 1), and add a made-up Chef request (`-fakeChefShipped`).
    var isForced = false
    var startPage = 0
    var hasFakeChefRequest = false
    /// Never comes up by itself (screenshot mode); Settings can still play it.
    var isAutomaticOff = false

    init(defaults: UserDefaults = .standard,
         releases: [WhatsNewRelease] = WhatsNewPrompt.listBundledReleases(),
         appVersion: String = WhatsNewPrompt.getAppVersion(),
         now: @escaping () -> Date = Date.init,
         chefTimeoutMs: Int = WhatsNewPrompt.chefTimeoutMs,
         fetchChefShipped: @escaping @Sendable (_ sinceMs: Double) async -> [ChefShippedRequest]?) {
        self.defaults = defaults
        self.releases = releases
        self.appVersion = appVersion
        self.now = now
        self.fetchChefShipped = fetchChefShipped
        self.chefTimeoutMs = chefTimeoutMs
    }

    /// The tour on screen, if it's up.
    var tourOnScreen: WhatsNewTour? {
        if case .showing(let tour) = phase { tour } else { nil }
    }

    var isWaitingForMap: Bool {
        if case .waitingForMap = phase { true } else { false }
    }

    /// Settings' row: whether there are notes to play again.
    var hasLatestRelease: Bool { WhatsNewRules.findLatestRelease(in: releases, appVersion: appVersion) != nil }

    /// Once per launch, as soon as saved settings can be read: on the very first launch,
    /// before setup's done, everything so far counts as seen.
    func noteLaunch(isSetupDone: Bool) {
        guard seen == nil else { return }
        let stored = defaults.data(forKey: Self.seenKey).flatMap { try? JSONDecoder().decode(WhatsNewSeen.self, from: $0) }
        let chefKitSeenAtMs = defaults.object(forKey: WhatsNewRules.chefKitSeenKey) as? Double
        let start = WhatsNewRules.getSeenAtLaunch(
            stored: stored, chefKitSeenAtMs: chefKitSeenAtMs, isFreshInstall: !isSetupDone,
            appVersion: appVersion, nowMs: nowMs
        )
        seen = start
        if stored == nil { save(start) }
    }

    /// Works out what's new, once per launch. Does nothing until `noteLaunch`.
    func check() async {
        guard let seen, phase == .notChecked, !isAutomaticOff || isForced else { return }
        send(.startCheck)
        let release = isForced
            ? WhatsNewRules.findLatestRelease(in: releases, appVersion: appVersion)
            : WhatsNewRules.findUnseenRelease(in: releases, appVersion: appVersion, seenVersion: seen.version)
        let chefSinceMs = isForced ? 0 : seen.chefShippedAtMs ?? nowMs
        let fetchedAtMs = nowMs
        var requests = await fetchChefShippedInTime(sinceMs: chefSinceMs)
        if hasFakeChefRequest {
            // Instead of what Chef said, so screenshots always show the same page.
            requests = [ChefShippedRequest(id: "fake", text: "Walks now show how many steps you took.", shippedAtMs: fetchedAtMs)]
        }
        let chefPages = WhatsNewRules.listChefPages(requests ?? [], after: chefSinceMs)
        send(.found(WhatsNewRules.findTour(
            release: release, chefPages: chefPages, chefFetchedAtMs: requests == nil ? nil : fetchedAtMs
        )))
    }

    /// The map's been idle long enough: up it comes, if it's waiting.
    func noteMapIdle() {
        send(.mapIdle)
    }

    /// Settings' "What's new": the latest release's pages, straight away.
    func replayLatest() {
        guard let release = WhatsNewRules.findLatestRelease(in: releases, appVersion: appVersion),
              let tour = WhatsNewRules.findTour(release: release, chefPages: [], chefFetchedAtMs: nil) else { return }
        startPage = 0
        send(.replay(tour))
    }

    /// Gone, any way: everything it showed is seen.
    func dismiss() {
        guard let tour = tourOnScreen else { return }
        send(.dismiss)
        guard !isForced, let seen else { return }
        let next = WhatsNewRules.getSeenAfterDismissing(tour, seen: seen, appVersion: appVersion)
        self.seen = next
        save(next)
    }

    private func send(_ event: Phase.Event) {
        guard let next = phase.after(event) else { return }
        phase = next
    }

    private func save(_ seen: WhatsNewSeen) {
        if let data = try? JSONEncoder().encode(seen) { defaults.set(data, forKey: Self.seenKey) }
    }

    private var nowMs: Double { now().timeIntervalSince1970 * 1000 }

    /// Chef's answer, or nil if it failed or took too long.
    /// Chef's answer, or nil if it failed or took too long. The wait ends at the timeout
    /// even if the fetch never returns: it isn't waited for, just cancelled.
    private func fetchChefShippedInTime(sinceMs: Double) async -> [ChefShippedRequest]? {
        let fetch = fetchChefShipped
        let timeoutMs = chefTimeoutMs
        let answer = FirstAnswer()
        return await withCheckedContinuation { continuation in
            answer.start(continuation)
            let fetching = Task { answer.give(await fetch(sinceMs)) }
            Task {
                try? await Task.sleep(for: .milliseconds(timeoutMs))
                answer.give(nil)
                fetching.cancel()
            }
        }
    }

    /// Hands back whichever answer comes first, once.
    private nonisolated final class FirstAnswer: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<[ChefShippedRequest]?, Never>?

        func start(_ continuation: CheckedContinuation<[ChefShippedRequest]?, Never>) {
            lock.withLock { self.continuation = continuation }
        }

        func give(_ requests: [ChefShippedRequest]?) {
            let waiting = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume(returning: requests)
        }
    }

    // MARK: The app's own

    nonisolated static func listBundledReleases(bundle: Bundle = .main) -> [WhatsNewRelease] {
        guard let url = bundle.url(forResource: "whats-new", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [] }
        return WhatsNewRules.listReleases(from: data)
    }

    nonisolated static func getAppVersion(bundle: Bundle = .main) -> String {
        bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    /// Whether anything's presented over the app's windows: a sheet, a cover, an alert, or
    /// Chef's sheet in its own window. Some of those SwiftUI can't see from here.
    static func isAnythingPresented() -> Bool {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .contains { !$0.isHidden && $0.rootViewController?.presentedViewController != nil }
    }
}
