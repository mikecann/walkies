import Foundation
import Testing
@testable import Walkies

/// The App Store rating rules: Apple's popup after 3 walks on 2 days, once every 90 days
/// and never twice in a session, and the map's review card a week in, gone for good once tapped.
@MainActor
struct ReviewPromptTests {
    private let day: TimeInterval = 24 * 3600
    private let start = Date(timeIntervalSince1970: 1_790_000_000)
    private let defaults: UserDefaults
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Australia/Perth")!
        return calendar
    }

    init() {
        let suite = "ReviewPromptTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
    }

    /// A clock the test moves along.
    private final class Clock {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    /// A new run of the app, on the same saved settings.
    private func session(_ clock: Clock) -> ReviewPrompt {
        ReviewPrompt(defaults: defaults, calendar: calendar, now: { clock.now })
    }

    /// Three walks across two days, from the first launch.
    private func threeWalksOnTwoDays() -> [Date] {
        [start + 3600, start + 2 * 3600, start + day + 3600]
    }

    @Test func needsThreeWalks() {
        let clock = Clock(start)
        let prompt = session(clock)
        prompt.noteWalks(endedAt: [start + 3600, start + day + 3600])
        #expect(!prompt.shouldRequestReview)
        prompt.noteWalks(endedAt: threeWalksOnTwoDays())
        #expect(prompt.shouldRequestReview)
    }

    @Test func needsTwoDifferentDays() {
        let clock = Clock(start)
        let prompt = session(clock)
        // Three walks, all on the same day.
        prompt.noteWalks(endedAt: [start + 600, start + 1200, start + 1800])
        #expect(prompt.walkCount == 3)
        #expect(prompt.walkDays == 1)
        #expect(!prompt.shouldRequestReview)
        prompt.noteWalks(endedAt: [start + 600, start + 1200, start + 1800, start + day + 600])
        #expect(prompt.shouldRequestReview)
    }

    @Test func daysAreLocalCalendarDays() {
        // 11 pm and 1 am Perth time are two days, two hours apart.
        let clock = Clock(start)
        let prompt = session(clock)
        let lateNight = calendar.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 23))!
        prompt.noteWalks(endedAt: [lateNight, lateNight + 60, lateNight + 2 * 3600])
        #expect(prompt.walkDays == 2)
    }

    @Test func neverTwiceInASession() {
        let clock = Clock(start + 2 * day)
        let prompt = session(clock)
        prompt.noteWalks(endedAt: threeWalksOnTwoDays())
        #expect(prompt.shouldRequestReview)
        prompt.didRequestReview()
        #expect(!prompt.shouldRequestReview)
        // Even long after, the same run of the app doesn't ask again.
        clock.now += 200 * day
        #expect(!prompt.shouldRequestReview)
    }

    @Test func waitsNinetyDaysBetweenRequests() {
        let clock = Clock(start + 2 * day)
        session(clock).noteWalks(endedAt: threeWalksOnTwoDays())
        let first = session(clock)
        first.didRequestReview()

        clock.now += 89 * day
        #expect(!session(clock).shouldRequestReview)
        clock.now += day
        let later = session(clock)
        #expect(later.shouldRequestReview)
        later.didRequestReview()
        clock.now += 30 * day
        #expect(!session(clock).shouldRequestReview)
    }

    @Test func cardWaitsAWeekAndForTheWalks() {
        let clock = Clock(start)
        let prompt = session(clock)
        prompt.noteWalks(endedAt: threeWalksOnTwoDays())
        clock.now = start + 6 * day
        prompt.refresh()
        #expect(prompt.card == .notYetEligible)
        #expect(!prompt.showsCard)
        clock.now = start + 7 * day
        prompt.refresh()
        #expect(prompt.card == .showing)
        #expect(prompt.showsCard)
    }

    @Test func cardNeedsTheWalksToo() {
        let clock = Clock(start + 30 * day)
        let prompt = session(clock)
        prompt.noteWalks(endedAt: [start + 3600, start + 7200])
        prompt.refresh()
        #expect(prompt.card == .notYetEligible)
    }

    @Test func earlierWalksCountAsTheFirstLaunch() {
        // Someone who walked before this version shouldn't wait another week.
        let clock = Clock(start + 30 * day)
        let prompt = session(clock)
        prompt.noteWalks(endedAt: threeWalksOnTwoDays())
        prompt.refresh()
        #expect(prompt.card == .showing)
    }

    @Test func noCardInTheSessionThePopupWasAskedFor() {
        let clock = Clock(start + 10 * day)
        let prompt = session(clock)
        prompt.noteWalks(endedAt: threeWalksOnTwoDays())
        prompt.didRequestReview()
        prompt.refresh()
        #expect(prompt.card == .notYetEligible)
        #expect(!prompt.showsCard)

        // Next launch it comes up.
        let next = session(clock)
        next.refresh()
        #expect(next.card == .showing)
        #expect(next.showsCard)
        // And goes again if the popup's asked for in that session.
        next.didRequestReview()
        #expect(!next.showsCard)
    }

    @Test(arguments: [
        (ReviewPrompt.Card.Event.closed, ReviewPrompt.Card.dismissed),
        (.wroteReview, .reviewed),
        (.openedFeedback, .feedback),
    ])
    func tappedCardStaysGone(event: ReviewPrompt.Card.Event, ends: ReviewPrompt.Card) {
        let clock = Clock(start + 10 * day)
        let prompt = session(clock)
        prompt.noteWalks(endedAt: threeWalksOnTwoDays())
        prompt.refresh()
        #expect(prompt.showsCard)
        prompt.send(event)
        #expect(prompt.card == ends)
        #expect(!prompt.showsCard)

        clock.now += 400 * day
        let later = session(clock)
        later.noteWalks(endedAt: threeWalksOnTwoDays() + [clock.now - day, clock.now - 3600])
        later.refresh()
        #expect(later.card == ends)
        #expect(!later.showsCard)
    }

    @Test func cardMoves() {
        typealias Card = ReviewPrompt.Card
        #expect(Card.notYetEligible.after(.becameEligible) == .showing)
        #expect(Card.notYetEligible.after(.wroteReview) == .reviewed)
        #expect(Card.notYetEligible.after(.closed) == nil)
        #expect(Card.notYetEligible.after(.openedFeedback) == nil)
        #expect(Card.showing.after(.becameEligible) == nil)
        for done in [Card.dismissed, .reviewed, .feedback] {
            for event in [Card.Event.becameEligible, .closed, .wroteReview, .openedFeedback] {
                #expect(done.after(event) == nil)
            }
        }
    }

    @Test func ratingFromSettingsMeansNoCard() {
        let clock = Clock(start)
        let prompt = session(clock)
        prompt.send(.wroteReview)
        prompt.noteWalks(endedAt: threeWalksOnTwoDays())
        clock.now += 30 * day
        prompt.refresh()
        #expect(prompt.card == .reviewed)
        #expect(!prompt.showsCard)
    }

    @Test func forcedCardGoesWhenTapped() {
        let prompt = session(Clock(start))
        prompt.forceCard = true
        #expect(prompt.showsCard)
        prompt.send(.closed)
        #expect(!prompt.showsCard)
    }
}
