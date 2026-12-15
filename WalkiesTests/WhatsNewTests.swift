import Foundation
import Testing
@testable import Walkies

/// The What's new tour's rules: which release shows, when it's seen, carrying over
/// ChefKit's seen time, adding Chef's shipped requests, and never an empty tour.
@MainActor
struct WhatsNewTests {
    private let defaults: UserDefaults
    private let nowMs = 1_790_000_000_000.0

    init() {
        let suite = "WhatsNewTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
    }

    private func release(_ version: String, _ texts: String...) -> WhatsNewRelease {
        WhatsNewRelease(version: version, pages: texts.map { WhatsNewPage(art: .trailToMap, text: $0) })
    }

    private var releases: [WhatsNewRelease] { [release("1.0.4", "a", "b"), release("1.0.6", "c"), release("1.0.10", "d")] }

    private func request(_ id: String, at: Double, _ text: String = "Something") -> ChefShippedRequest {
        ChefShippedRequest(id: id, text: text, shippedAtMs: at)
    }

    /// A new launch of the app on the same saved settings, with Chef answering `chef`.
    private func launch(version: String = "1.0.6", chef: [ChefShippedRequest]? = []) -> WhatsNewPrompt {
        let ms = nowMs
        return WhatsNewPrompt(defaults: defaults, releases: releases, appVersion: version,
                              now: { Date(timeIntervalSince1970: ms / 1000) }, fetchChefShipped: { _ in chef })
    }

    // MARK: The bundled data

    @Test func bundledNotesHaveTheFourPagesFor104() throws {
        let latest = try #require(WhatsNewRules.findLatestRelease(in: WhatsNewPrompt.listBundledReleases(), appVersion: "1.0.4"))
        #expect(latest.version == "1.0.4")
        #expect(latest.pages.map(\.art) == [.trailToMap, .hexGrid, .cloudsClearing, .twoPhones])
        #expect(latest.pages[0].text == "Walkies now adds new suburbs to your places by itself as you walk into them.")
        #expect(latest.detailsUrl == nil)
    }

    @Test func decodesUnknownArtAndEmptyUrl() {
        let json = #"{"releases":[{"version":"2.0","detailsUrl":"","pages":[{"art":"rocket","text":"x"}]},{"version":"2.1","detailsUrl":"https://example.com/notes","pages":[]}]}"#
        let decoded = WhatsNewRules.listReleases(from: Data(json.utf8))
        #expect(decoded.count == 2)
        #expect(decoded[0].detailsUrl == nil)
        #expect(decoded[0].pages[0].art == .request)
        #expect(decoded[1].detailsUrl == URL(string: "https://example.com/notes"))
        #expect(WhatsNewRules.listReleases(from: Data("nonsense".utf8)).isEmpty)
    }

    // MARK: Which release

    @Test func comparesVersionsByNumber() {
        #expect(WhatsNewRules.compareVersions("1.0.10", "1.0.9") == 1)
        #expect(WhatsNewRules.compareVersions("1.1", "1.1.0") == 0)
        #expect(WhatsNewRules.compareVersions("1.0.4", "1.0.5") == -1)
    }

    @Test func showsTheNewestReleaseAtOrBelowTheAppVersion() {
        #expect(WhatsNewRules.findUnseenRelease(in: releases, appVersion: "1.0.5", seenVersion: nil)?.version == "1.0.4")
        #expect(WhatsNewRules.findUnseenRelease(in: releases, appVersion: "1.0.9", seenVersion: "1.0.4")?.version == "1.0.6")
        #expect(WhatsNewRules.findUnseenRelease(in: releases, appVersion: "1.0.10", seenVersion: "1.0.4")?.version == "1.0.10")
        #expect(WhatsNewRules.findUnseenRelease(in: releases, appVersion: "1.0.3", seenVersion: nil) == nil)
    }

    @Test func neverShowsAReleaseAlreadySeen() {
        #expect(WhatsNewRules.findUnseenRelease(in: releases, appVersion: "1.0.6", seenVersion: "1.0.6") == nil)
        #expect(WhatsNewRules.findUnseenRelease(in: releases, appVersion: "1.0.7", seenVersion: "1.0.7") == nil)
        #expect(WhatsNewRules.findUnseenRelease(in: [], appVersion: "1.0.7", seenVersion: nil) == nil)
    }

    // MARK: Chef

    @Test func chefPagesAreNewOnesOldestFirstOnceEach() {
        let pages = WhatsNewRules.listChefPages([
            request("b", at: 300, "Second"), request("old", at: 100, "Old"), request("a", at: 200, "First"),
            request("a", at: 200, "First"), request("blank", at: 400, "  "),
        ], after: 150)
        #expect(pages.map(\.text) == ["First", "Second"])
        #expect(pages.allSatisfy { $0.art == .request && $0.label == WhatsNewRules.chefLabel })
        #expect(pages[0].words == "You asked for this: First")
    }

    @Test func chefPagesGoAfterTheRelease() throws {
        let chef = WhatsNewRules.listChefPages([request("a", at: 200)], after: 0)
        let tour = try #require(WhatsNewRules.findTour(release: release("1.0.4", "x", "y"), chefPages: chef, chefFetchedAtMs: 500))
        #expect(tour.pages.map(\.text) == ["x", "y", "Something"])
        #expect(tour.chefFetchedAtMs == 500)
    }

    @Test func chefOnlyStillMakesATour() throws {
        let chef = WhatsNewRules.listChefPages([request("a", at: 200)], after: 0)
        let tour = try #require(WhatsNewRules.findTour(release: nil, chefPages: chef, chefFetchedAtMs: 500))
        #expect(tour.pages.count == 1)
    }

    @Test func nothingNewIsNoTour() {
        #expect(WhatsNewRules.findTour(release: nil, chefPages: [], chefFetchedAtMs: 500) == nil)
        #expect(WhatsNewRules.findTour(release: WhatsNewRelease(version: "1.0.4", pages: []), chefPages: [], chefFetchedAtMs: nil) == nil)
    }

    // MARK: Seen

    @Test func freshInstallHasSeenEverything() {
        let seen = WhatsNewRules.getSeenAtLaunch(stored: nil, chefKitSeenAtMs: nil, isFreshInstall: true, appVersion: "1.0.6", nowMs: nowMs)
        #expect(seen == WhatsNewSeen(version: "1.0.6", chefShippedAtMs: nowMs))
    }

    @Test func upgradeCarriesOverChefKitsSeenTime() {
        let seen = WhatsNewRules.getSeenAtLaunch(stored: nil, chefKitSeenAtMs: 42, isFreshInstall: false, appVersion: "1.0.6", nowMs: nowMs)
        #expect(seen == WhatsNewSeen(version: nil, chefShippedAtMs: 42))
        let noChefKit = WhatsNewRules.getSeenAtLaunch(stored: nil, chefKitSeenAtMs: nil, isFreshInstall: false, appVersion: "1.0.6", nowMs: nowMs)
        #expect(noChefKit.chefShippedAtMs == nowMs)
    }

    @Test func storedSeenWins() {
        let stored = WhatsNewSeen(version: "1.0.4", chefShippedAtMs: 7)
        #expect(WhatsNewRules.getSeenAtLaunch(stored: stored, chefKitSeenAtMs: 42, isFreshInstall: true, appVersion: "1.0.6", nowMs: nowMs) == stored)
    }

    @Test func dismissingNeverGoesBackwards() {
        let tour = WhatsNewTour(pages: [WhatsNewPage(art: .request, text: "x")], chefFetchedAtMs: 50)
        let seen = WhatsNewRules.getSeenAfterDismissing(tour, seen: WhatsNewSeen(version: "1.0.9", chefShippedAtMs: 80), appVersion: "1.0.6")
        #expect(seen == WhatsNewSeen(version: "1.0.9", chefShippedAtMs: 80))
        let noChef = WhatsNewTour(pages: [WhatsNewPage(art: .request, text: "x")], chefFetchedAtMs: nil)
        #expect(WhatsNewRules.getSeenAfterDismissing(noChef, seen: WhatsNewSeen(version: nil, chefShippedAtMs: 5), appVersion: "1.0.6")
            == WhatsNewSeen(version: "1.0.6", chefShippedAtMs: 5))
    }

    // MARK: The lifecycle

    @Test func phaseMovesOnlyTheAllowedWays() {
        let tour = WhatsNewTour(pages: [WhatsNewPage(art: .request, text: "x")])
        typealias Phase = WhatsNewPrompt.Phase
        #expect(Phase.notChecked.after(.startCheck) == .checking)
        #expect(Phase.notChecked.after(.mapIdle) == nil)
        #expect(Phase.checking.after(.found(nil)) == .finished)
        #expect(Phase.checking.after(.found(tour)) == .waitingForMap(tour))
        #expect(Phase.checking.after(.mapIdle) == nil)
        #expect(Phase.waitingForMap(tour).after(.mapIdle) == .showing(tour))
        #expect(Phase.waitingForMap(tour).after(.dismiss) == nil)
        #expect(Phase.showing(tour).after(.dismiss) == .finished)
        #expect(Phase.showing(tour).after(.replay(tour)) == nil)
        #expect(Phase.finished.after(.replay(tour)) == .showing(tour))
        #expect(Phase.finished.after(.mapIdle) == nil)
    }

    @Test func freshInstallNeverShows() async {
        let prompt = launch(chef: [request("a", at: nowMs - 1000)])
        prompt.noteLaunch(isSetupDone: false)
        await prompt.check()
        #expect(prompt.phase == .finished)
    }

    @Test func upgradeShowsWhenTheMapIsIdleThenNeverAgain() async throws {
        defaults.set(100.0, forKey: WhatsNewRules.chefKitSeenKey)
        let first = launch(chef: [request("old", at: 50), request("new", at: 200, "Dark mode")])
        first.noteLaunch(isSetupDone: true)
        await first.check()
        #expect(first.isWaitingForMap)
        #expect(first.tourOnScreen == nil)
        first.noteMapIdle()
        let tour = try #require(first.tourOnScreen)
        #expect(tour.pages.map(\.text) == ["c", "Dark mode"])
        first.dismiss()
        #expect(first.phase == .finished)

        let second = launch(chef: [request("new", at: 200)])
        second.noteLaunch(isSetupDone: true)
        await second.check()
        #expect(second.phase == .finished)
    }

    @Test func notDismissedShowsAgainNextLaunch() async {
        let first = launch()
        first.noteLaunch(isSetupDone: true)
        await first.check()
        #expect(first.isWaitingForMap)
        // The map was never idle this launch.
        let second = launch()
        second.noteLaunch(isSetupDone: true)
        await second.check()
        #expect(second.isWaitingForMap)
    }

    @Test func chefFailingStillShowsTheReleaseAndAsksAgainLater() async throws {
        let first = launch(chef: nil)
        first.noteLaunch(isSetupDone: true)
        await first.check()
        first.noteMapIdle()
        #expect(first.tourOnScreen?.pages.map(\.text) == ["c"])
        first.dismiss()

        let second = launch(chef: [request("a", at: nowMs + 1)])
        second.noteLaunch(isSetupDone: true)
        await second.check()
        second.noteMapIdle()
        #expect(second.tourOnScreen?.pages.map(\.text) == ["Something"])
    }

    @Test func chefThatNeverAnswersStillShowsTheReleaseInTime() async throws {
        let gate = Gate()
        defer { gate.open() }
        let ms = nowMs
        let prompt = WhatsNewPrompt(defaults: defaults, releases: releases, appVersion: "1.0.6",
                                    now: { Date(timeIntervalSince1970: ms / 1000) }, chefTimeoutMs: 50) { _ in
            // Ignores cancellation, like a request that's hung.
            await gate.wait()
            return [ChefShippedRequest(id: "late", text: "Late", shippedAtMs: ms + 1)]
        }
        prompt.noteLaunch(isSetupDone: true)
        let started = Date()
        await prompt.check()
        #expect(Date().timeIntervalSince(started) < 5)
        prompt.noteMapIdle()
        let tour = try #require(prompt.tourOnScreen)
        #expect(tour.pages.map(\.text) == ["c"])
        // Chef didn't answer, so its seen time doesn't move and it's asked again next launch.
        #expect(tour.chefFetchedAtMs == nil)
    }

    /// Something to wait on that only the test can let go of.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        nonisolated func wait() async {
            await withCheckedContinuation { continuation in
                let resumeNow = lock.withLock {
                    if isOpen { return true }
                    waiting.append(continuation)
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }

        nonisolated func open() {
            let all = lock.withLock {
                isOpen = true
                defer { waiting = [] }
                return waiting
            }
            all.forEach { $0.resume() }
        }
    }

    @Test func replayShowsTheLatestReleaseAnyTime() {
        let prompt = launch(version: "1.0.9")
        prompt.noteLaunch(isSetupDone: false)
        #expect(prompt.hasLatestRelease)
        prompt.replayLatest()
        #expect(prompt.tourOnScreen?.pages.map(\.text) == ["c"])
        prompt.dismiss()
        prompt.replayLatest()
        #expect(prompt.tourOnScreen != nil)
    }

    @Test func noReleaseForThisVersionHasNoReplay() {
        let prompt = launch(version: "1.0.3")
        #expect(!prompt.hasLatestRelease)
        prompt.replayLatest()
        #expect(prompt.tourOnScreen == nil)
    }
}
