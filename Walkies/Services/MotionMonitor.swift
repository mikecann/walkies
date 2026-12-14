import CoreMotion
import Observation

/// Asks the phone's motion chip (the one that counts your steps) whether you're on
/// foot, on a bike or in a car, so a slow ride doesn't sneak under the speed limit.
@Observable
final class MotionMonitor {
    /// True while the phone is reasonably sure you're cycling or in a vehicle. It stays
    /// through stops (sitting at the lights is still driving) until you're on foot.
    private(set) var onWheels = false
    /// The last answer was a ride, but you've been still for `parkedAfter` since.
    /// The ride flag can outlast the drive. Only always on's fences use this:
    /// a ride is still a ride for the walk it ends.
    var isParked: Bool {
        guard onWheels, still, let stillSince else { return false }
        return now().timeIntervalSince(stillSince) >= Self.parkedAfter
    }
    /// How long still after a ride counts as parked.
    nonisolated static let parkedAfter: TimeInterval = 5 * 60
    /// True while the phone is reasonably sure you're not moving at all.
    private(set) var still = false
    /// True while the phone is reasonably sure you're walking or running.
    private(set) var onFoot = false

    /// When the chip last said you'd stopped moving, if you still have.
    private var stillSince: Date?
    /// Unknown samples preserve this stop until there is evidence of movement.
    var rideStoppedAt: Date? { onWheels ? stillSince : nil }
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let sleep: (Duration) async throws -> Void
    /// Says so when you become parked. Nothing else changes then, so without it always on
    /// only found out on the next sample, which a phone left in the car may never send.
    @ObservationIgnored private var parkedCheck: Task<Void, Never>?
    private let manager = CMMotionActivityManager()

    init(now: @escaping () -> Date = { .now },
         sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.now = now
        self.sleep = sleep
    }
    @ObservationIgnored private var started = false
    /// Called after each update, so always on can change how hard it works.
    @ObservationIgnored var onChange: (() -> Void)?
    /// Called when you become parked with no new sample to say so.
    @ObservationIgnored var onParked: (() -> Void)?

    func start() {
        guard !started, CMMotionActivityManager.isActivityAvailable() else { return }
        started = true
        manager.startActivityUpdates(to: .main) { [weak self] activity in
            guard let activity else { return }
            MainActor.assumeIsolated {
                self?.update(with: activity)
            }
        }
    }

    private func update(with activity: CMMotionActivity) {
        update(confidence: activity.confidence, stationary: activity.stationary,
               walking: activity.walking, running: activity.running,
               cycling: activity.cycling, automotive: activity.automotive, at: activity.startDate)
    }

    /// The live sample's fields, separate from Core Motion's read-only sample object so
    /// confidence and mixed classifications can be replayed without starting its service.
    /// - Parameter time: when the chip says this activity began.
    func update(confidence: CMMotionActivityConfidence, stationary: Bool,
                walking: Bool, running: Bool, cycling: Bool, automotive: Bool, at time: Date? = nil) {
        // An uncertain sample mustn't wake GPS after a confident stationary answer.
        guard confidence != .low else { return }
        still = stationary && !walking && !running
        // Only a sample that says you're going somewhere ends the stop. Picking the phone up
        // gives one with no answer, which mustn't start the wait for parked again (Gemini, 13 Dec),
        // though you're not parked until the chip says still again.
        if still { stillSince = stillSince ?? time ?? now() }
        else if walking || running || cycling || automotive { stillSince = nil }
        if walking || running {
            onWheels = false
            onFoot = true
        } else if cycling || automotive {
            onWheels = true
            onFoot = false
        } else if stationary {
            onFoot = false
        }
        // Stationary or unknown: keep the last answer. Sitting at the lights is still driving.
        watchForParked()
        onChange?()
    }

    private func watchForParked() {
        guard onWheels, still, let stillSince, !isParked else {
            parkedCheck?.cancel()
            parkedCheck = nil
            return
        }
        guard parkedCheck == nil else { return }
        let wait = Self.parkedAfter - now().timeIntervalSince(stillSince)
        let sleep = self.sleep
        parkedCheck = Task { [weak self] in
            try? await sleep(.seconds(wait))
            guard let self, !Task.isCancelled else { return }
            self.parkedCheck = nil
            // The same stop, by the chip's own answer rather than the clock, which can step.
            guard self.onWheels, self.still, self.stillSince == stillSince else { return }
            // Task.sleep and the motion timestamps use different clocks.
            // If the wall clock slipped, wait out the remaining fraction.
            guard self.isParked else { self.watchForParked(); return }
            self.onParked?()
        }
    }

    // MARK: When you set off

    /// One stretch of the motion chip's history, for working out when you set off.
    struct Stretch {
        enum Kind { case onFoot, wheels, other }
        var start: Date
        var kind: Kind
    }

    /// How far back to look. Keeps a morning of pottering from becoming one long walk.
    static let setOffWindow: TimeInterval = 30 * 60
    /// Standing still for longer than this means you hadn't set off yet. Shorter is a
    /// road crossing or the dog having a sniff.
    nonisolated static let longestPause: TimeInterval = 60

    /// When the on-foot stretch that's still going at `now` began, if there is one.
    nonisolated static func setOff(in stretches: [Stretch], now: Date) -> Date? {
        var found: Date?
        var end = now
        var pause: TimeInterval = 0
        for stretch in stretches.sorted(by: { $0.start < $1.start }).reversed() where stretch.start < now {
            switch stretch.kind {
            case .wheels:
                return found
            case .onFoot:
                found = stretch.start
                pause = 0
            case .other:
                pause += end.timeIntervalSince(stretch.start)
                if pause > longestPause { return found }
            }
            end = stretch.start
        }
        return found
    }

    /// When you set off on foot, from the chip's history. The chip keeps recording while the
    /// app's asleep, so this still works when iOS was slow to tell us you'd gone.
    func setOff(before now: Date) async -> Date? {
        guard CMMotionActivityManager.isActivityAvailable() else { return nil }
        return await withCheckedContinuation { continuation in
            manager.queryActivityStarting(from: now.addingTimeInterval(-Self.setOffWindow), to: now, to: .main) { activities, _ in
                let stretches = (activities ?? []).map { activity -> Stretch in
                    let kind: Stretch.Kind
                    // Even an unsure "walking" counts here, or it would clip the start of the walk.
                    if activity.walking || activity.running { kind = .onFoot }
                    else if activity.confidence != .low, activity.cycling || activity.automotive { kind = .wheels }
                    else { kind = .other }
                    return Stretch(start: activity.startDate, kind: kind)
                }
                continuation.resume(returning: Self.setOff(in: stretches, now: now))
            }
        }
    }
}
