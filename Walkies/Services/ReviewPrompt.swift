import Foundation
import Observation

/// Asking happy walkers for an App Store rating, two ways:
///
/// - Apple's own rating popup, asked for once you've tapped Done on a walk's celebration
///   and it's gone, after at least 3 walks on at least 2 different days, and no more than
///   once every 90 days (iOS decides whether it really shows).
/// - The review card on the map: Mike's face, a line from him, Write a review and Send
///   feedback. It comes up once the same walks are in and Walkies has been on the phone
///   for a week, never in the same run of the app as the popup, and goes for good when
///   you tap ✕ or either button.
///
/// Both buttons always show and nothing asks how you feel first: App Review's guideline
/// 5.6.1 doesn't allow steering unhappy people away from reviewing.
///
/// Everything's kept in UserDefaults. One of these lives for the app's run, so "this
/// session" is this object's lifetime; tests make a new one for a new session.
@Observable
final class ReviewPrompt {
    /// The review card's life. Every move it can make is in `after(_:)`, and nothing else
    /// changes it.
    enum Card: String {
        /// Not enough walks yet, or Walkies hasn't been on the phone a week.
        case notYetEligible
        /// On the map whenever no walk's going (and the popup wasn't just asked for).
        case showing
        /// Closed with ✕.
        case dismissed
        /// Tapped Write a review, here or in Settings.
        case reviewed
        /// Tapped Send feedback.
        case feedback

        enum Event {
            /// The walks and the week are in.
            case becameEligible
            case closed
            case wroteReview
            case openedFeedback
        }

        /// Where the card goes on `event`, or nil if that isn't a move it can make from here.
        func after(_ event: Event) -> Card? {
            switch (self, event) {
            case (.notYetEligible, .becameEligible): .showing
            // Rating from Settings before the card ever came up means it never needs to.
            case (.notYetEligible, .wroteReview): .reviewed
            case (.showing, .closed): .dismissed
            case (.showing, .wroteReview): .reviewed
            case (.showing, .openedFeedback): .feedback
            default: nil
            }
        }
    }

    static let minimumWalks = 3
    static let minimumDays = 2
    static let cooldown: TimeInterval = 90 * 24 * 3600
    /// How long Walkies has to have been on the phone before the card comes up.
    static let cardDelay: TimeInterval = 7 * 24 * 3600
    static let writeReviewURL = URL(string: "https://apps.apple.com/app/id6826001880?action=write-review")!

    private enum Key {
        static let card = "reviewCard"
        static let firstSeen = "reviewFirstSeen"
        static let lastRequest = "reviewLastRequest"
        static let walkCount = "reviewWalkCount"
        static let walkDays = "reviewWalkDays"
    }

    private let defaults: UserDefaults
    private let calendar: Calendar
    private let now: () -> Date

    private(set) var card: Card
    /// The rating popup's been asked for in this run of the app.
    private(set) var requestedThisSession = false
    /// Debug only (`-forceReviewCard`, or the `review` screenshot): shows the card
    /// whatever the rules say, until it's tapped.
    var forceCard = false

    init(defaults: UserDefaults = .standard, calendar: Calendar = .current, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.calendar = calendar
        self.now = now
        card = defaults.string(forKey: Key.card).flatMap(Card.init(rawValue:)) ?? .notYetEligible
        if defaults.object(forKey: Key.firstSeen) == nil {
            defaults.set(now(), forKey: Key.firstSeen)
        }
    }

    // MARK: Walks

    /// Takes in the walks you've finished (when each ended). Counts only go up, and the
    /// first walk counts as when Walkies was first on the phone, for people who walked
    /// before this version.
    func noteWalks(endedAt ends: [Date]) {
        if ends.count > walkCount { defaults.set(ends.count, forKey: Key.walkCount) }
        var days = Set(defaults.stringArray(forKey: Key.walkDays) ?? [])
        // Only whether there are two matters, so a few are plenty.
        for end in ends.sorted() where days.count < 7 { days.insert(dayKey(end)) }
        defaults.set(days.sorted(), forKey: Key.walkDays)
        if let first = ends.min(), first < firstSeen { defaults.set(first, forKey: Key.firstSeen) }
    }

    var walkCount: Int { defaults.integer(forKey: Key.walkCount) }
    var walkDays: Int { (defaults.stringArray(forKey: Key.walkDays) ?? []).count }
    private var firstSeen: Date { defaults.object(forKey: Key.firstSeen) as? Date ?? now() }
    private var lastRequest: Date? { defaults.object(forKey: Key.lastRequest) as? Date }

    /// At least 3 walks, on at least 2 different days.
    var walksQualify: Bool { walkCount >= Self.minimumWalks && walkDays >= Self.minimumDays }

    // MARK: The popup

    /// Whether to ask for Apple's rating popup now, a walk having just been finished.
    var shouldRequestReview: Bool {
        guard walksQualify, !requestedThisSession else { return false }
        guard let lastRequest else { return true }
        return now().timeIntervalSince(lastRequest) >= Self.cooldown
    }

    /// The popup's been asked for: starts the 90 days, and keeps the card off till next launch.
    func didRequestReview() {
        requestedThisSession = true
        defaults.set(now(), forKey: Key.lastRequest)
    }

    // MARK: The card

    var showsCard: Bool { forceCard || (card == .showing && !requestedThisSession) }

    /// Brings the card up if its time has come.
    func refresh() {
        guard card == .notYetEligible, walksQualify, !requestedThisSession,
              now().timeIntervalSince(firstSeen) >= Self.cardDelay else { return }
        send(.becameEligible)
    }

    func send(_ event: Card.Event) {
        if event != .becameEligible { forceCard = false }
        guard let next = card.after(event) else { return }
        card = next
        defaults.set(next.rawValue, forKey: Key.card)
    }

    private func dayKey(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return "\(parts.year ?? 0)-\(parts.month ?? 0)-\(parts.day ?? 0)"
    }
}
