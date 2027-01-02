import CoreLocation
import CoreMotion
import Foundation
import Testing
@testable import Walkies

@MainActor
struct LocationLaunchTests {
    private let home = Coordinate(lat: -33.65, lon: 115.35)

    private func fix(_ metresNorth: Double, at date: Date, accuracy: Double = 5) -> CLLocation {
        CLLocation(coordinate: CLLocationCoordinate2D(latitude: home.lat + metresNorth / 111_195, longitude: home.lon),
                   altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: 5, timestamp: date)
    }

    private func tracker(_ fence: TrackingTestFence, _ driver: TrackingTestDriver,
                         now: @escaping () -> Date = { .now }) -> LocationTracker {
        LocationTracker(geofence: fence, manager: driver, makeBackgroundSession: { TrackingTestSession() },
                        makeAlwaysSession: { TrackingTestSession() }, now: now)
    }

    @Test func leavingARoughStopWakesGPSBeforeTheFenceCanFollowYou() {
        var now = Date.now
        let fence = TrackingTestFence()
        let driver = TrackingTestDriver()
        let tracker = tracker(fence, driver, now: { now })
        let manager = CLLocationManager()
        fence.onOpen?(home)
        tracker.startAlwaysOn()
        defer { tracker.stopAlwaysOn() }
        fence.onExit?()
        tracker.isStill = { true }
        tracker.motionChanged()
        let stop = fix(1_000, at: now, accuracy: 100)
        tracker.locationManager(manager, didUpdateLocations: [stop])
        #expect(tracker.watch == .light)
        // No walking sample or exit callback yet. A better but still rough fix arrives
        // beyond the 150 m circle. Moving the circle here would hide the departure.
        tracker.locationManager(manager, didUpdateLocations: [fix(1_095, at: now, accuracy: 65)])
        #expect(tracker.watch == .light)
        for metres in [165.0, 192.0] {
            now += 120
            tracker.locationManager(manager, didUpdateLocations: [fix(1_000 + metres, at: now, accuracy: 65)])
            #expect(driver.desiredAccuracy == kCLLocationAccuracyBest)
            #expect(driver.distanceFilter == kCLDistanceFilterNone)
            #expect(fence.stops == [Coordinate(stop.coordinate)])
        }
    }

    @Test(.timeLimit(.minutes(1))) func parkingUsesTheArrivalFixWithoutWaitingForAnotherLocation() async {
        var now = Date.now
        var waits: [Duration] = []
        let motion = MotionMonitor(now: { now }, sleep: { delay in
            waits.append(delay)
            // The wall clock lags the timer by one second on the first sleep.
            now += waits.count == 1 ? 299 : 1
        })
        let fence = TrackingTestFence()
        let driver = TrackingTestDriver()
        let tracker = tracker(fence, driver, now: { now })
        let manager = CLLocationManager()
        tracker.isStill = { motion.still }
        tracker.isOnWheels = { motion.onWheels && !motion.isParked }
        motion.onChange = { [weak tracker, unowned motion] in tracker?.motionChanged(rideStoppedAt: motion.rideStoppedAt) }
        let (parked, signal) = AsyncStream<Void>.makeStream()
        motion.onParked = { [weak tracker] in
            tracker?.parked()
            signal.finish()
        }
        fence.onOpen?(home)
        tracker.startAlwaysOn()
        defer { tracker.stopAlwaysOn() }
        fence.onExit?()
        tracker.locationManager(manager, didUpdateLocations: [fix(1_000, at: now)])
        motion.update(confidence: .high, stationary: false, walking: false, running: false, cycling: false, automotive: true)
        now += 180
        fence.onStopExit?()
        motion.update(confidence: .high, stationary: true, walking: false, running: false, cycling: false, automotive: true)
        let arrival = fix(2_000, at: now, accuracy: 80)
        tracker.locationManager(manager, didUpdateLocations: [arrival])
        tracker.locationManager(manager, didUpdateLocations: [fix(2_150, at: now, accuracy: 140)])
        #expect(fence.stops.count == 1)
        for await _ in parked {}
        #expect(waits == [.seconds(300), .seconds(1)])
        #expect(fence.stops.last == Coordinate(arrival.coordinate))
        #expect(tracker.watch == .light)
        // Leaving before the next sample must still wake GPS.
        fence.onStopExit?()
        #expect(driver.desiredAccuracy == kCLLocationAccuracyBest)
    }

    @Test(arguments: [false, true], [false, true])
    func parkedRelaunchKeepsTheOnlyFixThroughUnknownMotion(exitBeforeTimer: Bool, lateRestore: Bool) {
        var now = Date.now
        let fence = TrackingTestFence()
        let driver = TrackingTestDriver()
        let tracker = tracker(fence, driver, now: { now })
        let manager = CLLocationManager()
        let motion = MotionMonitor(now: { now })
        tracker.isOnWheels = { motion.onWheels && !motion.isParked }
        tracker.isStill = { motion.still }
        motion.onChange = { [weak tracker, unowned motion] in tracker?.motionChanged(rideStoppedAt: motion.rideStoppedAt) }
        if !lateRestore { fence.onOpen?(home) }
        tracker.startAlwaysOn()
        defer { tracker.stopAlwaysOn() }
        func reportMotion(still: Bool) {
            motion.update(confidence: .high, stationary: still, walking: false, running: false,
                          cycling: false, automotive: still)
        }
        reportMotion(still: true)
        #expect(tracker.watch == (lateRestore ? .light : .idle))
        let arrival = fix(1_000, at: now, accuracy: 100)
        tracker.locationManager(manager, didUpdateLocations: [arrival])
        if lateRestore { fence.onOpen?(home) }
        now += 20
        reportMotion(still: false) // unknown
        fence.onStopExit?() // delayed exit from the drive
        now += 10
        reportMotion(still: true)
        #expect(fence.stops.isEmpty)
        now += 270
        if exitBeforeTimer { fence.onExit?() }
        tracker.parked()
        #expect(fence.stops == [Coordinate(arrival.coordinate)])
        if exitBeforeTimer { #expect(tracker.watch == .live) }
        else { #expect(tracker.watch == .light) }
        now += 120
        tracker.locationManager(manager, didUpdateLocations: [fix(1_165, at: now, accuracy: 65)])
        #expect(driver.desiredAccuracy == kCLLocationAccuracyBest)
        #expect(fence.stops == [Coordinate(arrival.coordinate)])
    }

    @Test func relaunchAfterParkingMeasuresTheFirstDepartureFromTheIdleFix() {
        var now = Date.now
        let fence = TrackingTestFence()
        let driver = TrackingTestDriver()
        let tracker = tracker(fence, driver, now: { now })
        let manager = CLLocationManager()
        tracker.isStill = { true }
        fence.onOpen?(home)
        tracker.startAlwaysOn()
        defer { tracker.stopAlwaysOn() }
        tracker.motionChanged(rideStoppedAt: now - 360)
        #expect(tracker.watch == .idle)
        tracker.locationManager(manager, didUpdateLocations: [fix(1_000, at: now, accuracy: 100)])
        #expect(driver.desiredAccuracy == kCLLocationAccuracyNearestTenMeters)
        now += 120
        tracker.locationManager(manager, didUpdateLocations: [fix(1_165, at: now, accuracy: 65)])
        #expect(driver.desiredAccuracy == kCLLocationAccuracyBest)
        #expect(fence.stops.count == 1)
    }

    @Test func aSharperStopFenceAlsoSharpensTheDepartureCheck() {
        let fence = TrackingTestFence()
        let driver = TrackingTestDriver()
        let tracker = tracker(fence, driver)
        let manager = CLLocationManager()
        fence.onOpen?(home)
        tracker.startAlwaysOn()
        defer { tracker.stopAlwaysOn() }
        fence.onExit?()
        tracker.isStill = { true }
        tracker.motionChanged()
        let sharper = fix(1_025, at: .now, accuracy: 65)
        tracker.locationManager(manager, didUpdateLocations: [fix(1_000, at: .now, accuracy: 100), sharper])
        #expect(fence.stops.last == Coordinate(sharper.coordinate))
        tracker.locationManager(manager, didUpdateLocations: [fix(855, at: .now, accuracy: 65)])
        #expect(driver.desiredAccuracy == kCLLocationAccuracyBest)
        #expect(fence.stops.last == Coordinate(sharper.coordinate))
    }

    @Test func overlappingFixesInsideTheStopDoNotWakeGPSOrMoveTheFence() {
        let fence = TrackingTestFence()
        let driver = TrackingTestDriver()
        let tracker = tracker(fence, driver)
        let manager = CLLocationManager()
        fence.onOpen?(home)
        tracker.startAlwaysOn()
        defer { tracker.stopAlwaysOn() }
        fence.onExit?()
        tracker.isStill = { true }
        tracker.motionChanged()
        let first = fix(1_000, at: .now, accuracy: 100)
        tracker.locationManager(manager, didUpdateLocations: [first, fix(1_145, at: .now, accuracy: 65)])
        #expect(tracker.watch == .light)
        #expect(fence.stops == [Coordinate(first.coordinate)])
        // Now a precise fix at the same distance can move the fence. Wake first.
        tracker.locationManager(manager, didUpdateLocations: [fix(1_145, at: .now, accuracy: 50)])
        #expect(driver.desiredAccuracy == kCLLocationAccuracyBest)
    }

    @Test func parkingCannotReuseAFixFromAnEarlierStopOrTheDrive() {
        var now = Date.now
        let fence = TrackingTestFence()
        let driver = TrackingTestDriver()
        let tracker = tracker(fence, driver, now: { now })
        let manager = CLLocationManager()
        var still = true
        var wheels = true
        tracker.isOnWheels = { wheels }
        tracker.isStill = { still }
        fence.onOpen?(home)
        tracker.startAlwaysOn()
        defer { tracker.stopAlwaysOn() }
        fence.onExit?()
        tracker.motionChanged(rideStoppedAt: still ? now : nil)
        tracker.locationManager(manager, didUpdateLocations: [fix(1_000, at: now, accuracy: 80)])
        still = false
        tracker.motionChanged(rideStoppedAt: still ? now : nil)
        now += 45
        tracker.locationManager(manager, didUpdateLocations: [fix(1_500, at: now, accuracy: 80)])
        now += 30
        still = true
        tracker.motionChanged(rideStoppedAt: still ? now : nil)
        tracker.locationManager(manager, didUpdateLocations: [fix(1_500, at: now - 8, accuracy: 80)])
        now += 300
        wheels = false
        tracker.parked()
        #expect(fence.stops.isEmpty)
    }

    @Test func aBufferedHomeExitSurvivesSavedStateLoadingAndStartsPocketGPS() {
        launchWithBufferedExit(stop: false)
    }

    @Test func aBufferedStopExitSurvivesSavedStateLoadingAndStartsPocketGPS() {
        launchWithBufferedExit(stop: true)
    }

    private func launchWithBufferedExit(stop: Bool) {
        let fence = TrackingTestFence()
        let driver = TrackingTestDriver()
        let tracker = tracker(fence, driver)
        defer { tracker.stopAlwaysOn() }
        var loaded = false
        var unlock: (() -> Void)?
        var order: [String] = []
        fence.opened = {
            guard fence.opens == 1 else { return }
            order.append("fence")
            fence.onOpen?(home)
            if stop { fence.onStopExit?() } else { fence.onExit?() }
        }
        let startup = AppStartup(savedDataReadable: { false }, openFence: { tracker.openFence() }, observeUnlock: {
            unlock = $0
            return {}
        }, loadSaved: {
            order.append("load")
            loaded = true
        }, start: {
            #expect(loaded)
            order.append("start")
            tracker.startAlwaysOn()
        })
        startup.launch()
        #expect(driver.starts == 0)
        unlock?()
        #expect(order == ["fence", "load", "start"])
        #expect(driver.significantStarts == 1)
        #expect(driver.starts > 0)
        #expect(driver.desiredAccuracy == kCLLocationAccuracyBest)
        #expect(driver.distanceFilter == kCLDistanceFilterNone)
        #expect(driver.allowsBackgroundLocationUpdates)
        #expect(!driver.showsBackgroundLocationIndicator)
        #expect(tracker.watch == .live)
        tracker.settle(at: fix(0, at: .now), stationary: true)
        #expect(fence.stopsRemoved == 1)
        #expect(tracker.watch == .idle)
    }

    @Test func stopExitBeforeTheHomeFenceRestoresCannotBecomeAnIdleWatch() {
        for startsBeforeRestore in [false, true] {
            let fence = TrackingTestFence()
            let driver = TrackingTestDriver()
            let tracker = tracker(fence, driver)
            defer { tracker.stopAlwaysOn() }
            fence.onStopExit?()
            if startsBeforeRestore { tracker.startAlwaysOn() }
            fence.onOpen?(home)
            if !startsBeforeRestore { tracker.startAlwaysOn() }
            #expect(tracker.watch == .live)
            #expect(driver.distanceFilter == kCLDistanceFilterNone)
            #expect(driver.allowsBackgroundLocationUpdates)
        }
    }

    @Test func homeExitBeforeTheHomeFenceRestoresAlsoKeepsTheWatchAwake() {
        let fence = TrackingTestFence()
        let driver = TrackingTestDriver()
        let tracker = tracker(fence, driver)
        defer { tracker.stopAlwaysOn() }
        fence.onExit?()
        tracker.startAlwaysOn()
        fence.onOpen?(home)
        #expect(tracker.watch == .live)
        #expect(driver.distanceFilter == kCLDistanceFilterNone)
    }

    @Test func alwaysOnStartsAndStopsEachServiceOnce() {
        let fence = TrackingTestFence()
        let driver = TrackingTestDriver()
        let session = TrackingTestSession()
        var sessions = 0
        let tracker = LocationTracker(geofence: fence, manager: driver, makeBackgroundSession: { TrackingTestSession() },
                                      makeAlwaysSession: { sessions += 1; return session })
        fence.onOpen?(home)
        tracker.startAlwaysOn()
        tracker.startAlwaysOn()
        #expect(sessions == 1)
        #expect(driver.significantStarts == 1)
        #expect(driver.desiredAccuracy == kCLLocationAccuracyThreeKilometers)
        #expect(driver.distanceFilter == 1000)
        tracker.stopAlwaysOn()
        #expect(session.invalidations == 1)
        #expect(driver.significantStops == 1)
        #expect(!driver.allowsBackgroundLocationUpdates)
        #expect(fence.removed == 1)
    }

    @Test func returningHomeResetsTheThirtyMinuteSettlingClockEvenWhileOnWheels() {
        let fence = TrackingTestFence()
        let driver = TrackingTestDriver()
        var now = Date(timeIntervalSince1970: 1_000_000)
        let tracker = tracker(fence, driver, now: { now })
        defer { tracker.stopAlwaysOn() }
        tracker.isOnWheels = { true }
        fence.onOpen?(home)
        tracker.startAlwaysOn()
        fence.onExit?()
        tracker.settle(at: fix(800, at: now), stationary: true)
        now.addTimeInterval(29 * 60)
        tracker.settle(at: fix(800, at: now), stationary: true)
        #expect(fence.placed.isEmpty)
        tracker.settle(at: fix(20, at: now), stationary: true)
        #expect(tracker.watch == .idle)
        fence.onExit?()
        now.addTimeInterval(60)
        tracker.settle(at: fix(800, at: now), stationary: true)
        now.addTimeInterval(29 * 60 + 59)
        tracker.settle(at: fix(800, at: now), stationary: true)
        #expect(fence.placed.isEmpty)
        now.addTimeInterval(1)
        tracker.settle(at: fix(800, at: now), stationary: true)
        #expect(fence.placed.count == 1)
        #expect(fence.placed[0].distance(to: Coordinate(fix(800, at: now).coordinate)) < 1)
    }

    @Test func restoredHomeWinsAgainstEarlyFixesAndWalksAtTheThirtyMinuteBoundary() {
        for restoreFirst in [false, true] {
            let fence = TrackingTestFence()
            let driver = TrackingTestDriver()
            var now = Date(timeIntervalSince1970: 1_000_000)
            let tracker = tracker(fence, driver, now: { now })
            var walking = true
            tracker.isWalking = { walking }
            if restoreFirst { fence.onOpen?(home) }
            tracker.settle(at: fix(800, at: now), stationary: true)
            if !restoreFirst {
                fence.onOpen?(home)
                tracker.settle(at: fix(800, at: now), stationary: true)
            }
            now.addTimeInterval(LocationTracker.moveFenceAfter)
            tracker.settle(at: fix(800, at: now), stationary: true)
            #expect(fence.placed.isEmpty)
            walking = false
            tracker.settle(at: fix(800, at: now), stationary: true)
            #expect(fence.placed.count == 1)
        }
    }

    @Test func walkingForThirtySecondsActuallyChangesTheManagerConfiguration() async {
        let clock = WalkingClock()
        let fence = TrackingTestFence()
        let driver = TrackingTestDriver()
        let tracker = LocationTracker(geofence: fence, manager: driver,
                                      makeBackgroundSession: { TrackingTestSession() },
                                      makeAlwaysSession: { TrackingTestSession() }, sleep: { try await clock.sleep($0) })
        defer { tracker.stopAlwaysOn() }
        var onFoot = true
        tracker.isOnFoot = { onFoot }
        fence.onOpen?(home)
        tracker.startAlwaysOn()
        tracker.motionChanged()
        await clock.waitForSleep()
        clock.advance(by: .seconds(29))
        #expect(tracker.watch == .idle)
        #expect(driver.desiredAccuracy == kCLLocationAccuracyThreeKilometers)
        clock.advance(by: .seconds(1))
        await Task { @MainActor in }.value
        #expect(tracker.watch == .live)
        #expect(driver.desiredAccuracy == kCLLocationAccuracyBest)
        #expect(driver.distanceFilter == kCLDistanceFilterNone)
        onFoot = false
        tracker.motionChanged()
        #expect(tracker.watch == .idle)
    }

    @Test func aStationaryAnswerCancelsTheWalkingWakeTimer() async {
        let clock = WalkingClock()
        let fence = TrackingTestFence()
        let driver = TrackingTestDriver()
        let tracker = LocationTracker(geofence: fence, manager: driver,
                                      makeBackgroundSession: { TrackingTestSession() },
                                      makeAlwaysSession: { TrackingTestSession() }, sleep: { try await clock.sleep($0) })
        defer { tracker.stopAlwaysOn() }
        var onFoot = true
        tracker.isOnFoot = { onFoot }
        fence.onOpen?(home)
        tracker.startAlwaysOn()
        tracker.motionChanged()
        await clock.waitForSleep()
        clock.advance(by: .seconds(29))
        onFoot = false
        tracker.isStill = { true }
        tracker.motionChanged()
        clock.advance(by: .seconds(1))
        await Task { @MainActor in }.value
        #expect(tracker.watch == .idle)
        #expect(driver.desiredAccuracy == kCLLocationAccuracyThreeKilometers)
    }

    @Test func withoutMotionPermissionAFenceExitStillStartsPrecisePocketGPS() {
        let fence = TrackingTestFence()
        let driver = TrackingTestDriver()
        let tracker = tracker(fence, driver)
        defer { tracker.stopAlwaysOn() }
        fence.onOpen?(home)
        tracker.startAlwaysOn()
        #expect(tracker.watch == .idle)
        fence.onExit?()
        #expect(tracker.watch == .live)
        #expect(driver.distanceFilter == kCLDistanceFilterNone)
        #expect(driver.desiredAccuracy == kCLLocationAccuracyBest)
    }
}

@MainActor
private final class WalkingClock {
    private var time: Duration = .zero
    private var sleeps: [(at: Duration, continuation: CheckedContinuation<Void, Error>)] = []
    private var waiting: CheckedContinuation<Void, Never>?

    func sleep(_ duration: Duration) async throws {
        try await withCheckedThrowingContinuation { continuation in
            sleeps.append((time + duration, continuation))
            waiting?.resume()
            waiting = nil
        }
    }

    func waitForSleep() async {
        if !sleeps.isEmpty { return }
        await withCheckedContinuation { waiting = $0 }
    }

    func advance(by duration: Duration) {
        time += duration
        let ready = sleeps.filter { $0.at <= time }
        sleeps.removeAll { $0.at <= time }
        for sleep in ready { sleep.continuation.resume() }
    }
}

@MainActor
struct MotionClassificationTests {
    @Test func lowConfidenceDoesNotWakeGPSOrClearAConfidentRide() {
        let motion = MotionMonitor()
        motion.update(confidence: .high, stationary: false, walking: false, running: false, cycling: false, automotive: true)
        motion.update(confidence: .high, stationary: true, walking: false, running: false, cycling: false, automotive: false)
        #expect(motion.onWheels)
        #expect(motion.still)
        motion.update(confidence: .low, stationary: false, walking: true, running: false, cycling: false, automotive: false)
        #expect(motion.onWheels)
        #expect(motion.still)
        #expect(!motion.onFoot)
        motion.update(confidence: .medium, stationary: true, walking: true, running: false, cycling: false, automotive: false)
        #expect(!motion.onWheels)
        #expect(!motion.still)
        #expect(motion.onFoot)
    }

    /// 12 Dec 2026: after a drive the chip kept saying "in a car" for four hours while Mike sat
    /// at home, so always on never took him to have settled there.
    @Test func aRideCountsAsParkedOnceYouHaveBeenStillLongEnough() {
        var clock = Date(timeIntervalSince1970: 1_000_000)
        let motion = MotionMonitor(now: { clock })
        motion.update(confidence: .high, stationary: false, walking: false, running: false, cycling: false, automotive: true, at: clock)
        clock += 60
        motion.update(confidence: .high, stationary: true, walking: false, running: false, cycling: false, automotive: true, at: clock)
        // At the lights: still driving.
        clock += 4 * 60
        #expect(!motion.isParked)
        // Moving off again starts the wait afresh.
        motion.update(confidence: .high, stationary: false, walking: false, running: false, cycling: false, automotive: true, at: clock)
        clock += 60
        motion.update(confidence: .high, stationary: true, walking: false, running: false, cycling: false, automotive: true, at: clock)
        clock += 4 * 60
        #expect(!motion.isParked)
        // Still for five minutes: parked. The ride itself is still the chip's answer, for the
        // walk it ends and for places, which only the fences look past.
        clock += 60
        #expect(motion.isParked)
        #expect(motion.onWheels)
        // Driving again is a ride again.
        motion.update(confidence: .high, stationary: false, walking: false, running: false, cycling: false, automotive: true, at: clock)
        #expect(!motion.isParked)
        // Walking off isn't parked either: it's not a ride any more.
        motion.update(confidence: .high, stationary: true, walking: false, running: false, cycling: false, automotive: true, at: clock)
        clock += 10 * 60
        motion.update(confidence: .high, stationary: false, walking: true, running: false, cycling: false, automotive: false, at: clock)
        #expect(!motion.isParked)
        #expect(!motion.onWheels)
    }

    /// The tracker only hears from the chip when it sends a sample, and a phone left still in
    /// a parked car may not send one for hours, so becoming parked has to say so itself. Picking
    /// the phone up in the meantime gives a sample with no answer, which doesn't start the wait
    /// again (Gemini, 13 Dec).
    @Test func becomingParkedTellsAlwaysOnEvenWithNoNewSample() async {
        var clock = Date(timeIntervalSince1970: 1_000_000)
        var waits: [Duration] = []
        let motion = MotionMonitor(now: { clock }, sleep: { duration in
            try Task.checkCancellation()
            waits.append(duration)
            clock += Double(duration.components.seconds)
        })
        var parked = 0
        motion.onParked = { parked += 1 }
        motion.update(confidence: .high, stationary: false, walking: false, running: false, cycling: false, automotive: true, at: clock)
        motion.update(confidence: .high, stationary: true, walking: false, running: false, cycling: false, automotive: true, at: clock)
        clock += 2 * 60
        motion.update(confidence: .high, stationary: false, walking: false, running: false, cycling: false, automotive: false, at: clock)
        // Not still, so not parked, but put down again it's been parked since the car stopped.
        clock += 4 * 60
        #expect(!motion.isParked)
        motion.update(confidence: .high, stationary: true, walking: false, running: false, cycling: false, automotive: false, at: clock)
        #expect(motion.isParked)
        // Parked already, so that sample said so itself: the check only comes for the first stop.
        for _ in 0..<20 { await Task.yield() }
        #expect(parked == 0)
        // Driving off and parking again: no sample at the five minutes, so the check says so.
        motion.update(confidence: .high, stationary: false, walking: false, running: false, cycling: false, automotive: true, at: clock)
        motion.update(confidence: .high, stationary: true, walking: false, running: false, cycling: false, automotive: true, at: clock)
        for _ in 0..<20 where parked == 0 { await Task.yield() }
        #expect(parked == 1)
        #expect(waits.last == .seconds(5 * 60))
    }

    @Test func unknownSamplesKeepWheelsUntilAConfidentOnFootClassification() {
        let motion = MotionMonitor()
        motion.update(confidence: .medium, stationary: false, walking: false, running: false, cycling: true, automotive: false)
        motion.update(confidence: .high, stationary: false, walking: false, running: false, cycling: false, automotive: false)
        #expect(motion.onWheels)
        #expect(!motion.onFoot)
        motion.update(confidence: .high, stationary: false, walking: false, running: true, cycling: false, automotive: false)
        #expect(!motion.onWheels)
        #expect(motion.onFoot)
    }
}
