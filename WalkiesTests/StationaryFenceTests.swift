import CoreLocation
import Testing
@testable import Walkies

struct StationaryFenceTests {
    private let home = Coordinate(lat: -33.65, lon: 115.35)

    /// A point this many metres north of home.
    private func north(_ metres: Double) -> Coordinate {
        Coordinate(lat: home.lat + metres / 111_195, lon: home.lon)
    }

    @Test func placesRightAwayWhenThereIsNoFenceAndNoWalk() {
        var fence = StationaryFence()
        #expect(fence.add(home, time: 0, accuracy: 10, stationary: false, walking: false) == home)
        #expect(fence.center == home)
    }

    @Test func waitsToSettleDuringAWalk() {
        var fence = StationaryFence()
        #expect(fence.add(home, time: 0, accuracy: 10, stationary: false, walking: true) == nil)
        #expect(fence.add(north(50), time: 30, accuracy: 10, stationary: false, walking: true) == nil)
        #expect(fence.add(north(100), time: 60, accuracy: 10, stationary: false, walking: true) == nil)
        #expect(fence.center == nil)
    }

    @Test func movesWhenYouStaySomewhereNewForAWhile() {
        var fence = StationaryFence(center: home)
        let cafe = north(800)
        #expect(fence.add(cafe, time: 0, accuracy: 10, stationary: false, walking: true) == nil)
        #expect(fence.add(north(810), time: 60, accuracy: 10, stationary: false, walking: true) == nil)
        #expect(fence.add(north(805), time: StationaryFence.settleTime, accuracy: 10, stationary: false, walking: true) == north(805))
        #expect(fence.center == north(805))
    }

    @Test func saysWhenYouSettleBackWhereTheFenceAlreadyIs() {
        var fence = StationaryFence(center: home)
        #expect(fence.add(north(10), time: 0, accuracy: 10, stationary: true, walking: false) == nil)
        #expect(fence.settledInPlace)
        #expect(fence.add(north(15), time: 10, accuracy: 10, stationary: false, walking: true) == nil)
        #expect(!fence.settledInPlace)
    }

    @Test func movesAsSoonAsIOSSaysYouHaveStopped() {
        var fence = StationaryFence(center: home)
        #expect(fence.add(north(800), time: 0, accuracy: 10, stationary: true, walking: true) == north(800))
    }

    @Test func leavesItWhereItIsWhenYouSettleInTheSameSpot() {
        var fence = StationaryFence(center: home)
        #expect(fence.add(north(10), time: 0, accuracy: 10, stationary: true, walking: false) == nil)
        #expect(fence.add(north(15), time: StationaryFence.settleTime * 3, accuracy: 10, stationary: false, walking: false) == nil)
        #expect(fence.center == home)
    }

    @Test func ignoresVagueFixes() {
        var fence = StationaryFence()
        #expect(fence.add(home, time: 0, accuracy: 200, stationary: true, walking: false) == nil)
        #expect(fence.add(home, time: 0, accuracy: -1, stationary: true, walking: false) == nil)
        #expect(fence.center == nil)
    }

    @Test func movingOnStartsTheClockAgain() {
        var fence = StationaryFence(center: home)
        #expect(fence.add(north(500), time: 0, accuracy: 10, stationary: false, walking: true) == nil)
        #expect(fence.add(north(600), time: StationaryFence.settleTime, accuracy: 10, stationary: false, walking: true) == nil)
        #expect(fence.add(north(600), time: StationaryFence.settleTime * 2, accuracy: 10, stationary: false, walking: true) == north(600))
    }

    @Test func resetForgetsTheFence() {
        var fence = StationaryFence(center: home)
        fence.reset()
        #expect(fence.center == nil)
        #expect(fence.add(north(300), time: 0, accuracy: 10, stationary: false, walking: false) == north(300))
    }
}

@MainActor
struct LocationTrackerFenceTests {
    private func makeTracker(geofence: any Geofence) -> LocationTracker {
        LocationTracker(geofence: geofence, manager: TrackingTestDriver(),
                        makeBackgroundSession: { TrackingTestSession() }, makeAlwaysSession: { TrackingTestSession() })
    }

    private final class FakeFence: Geofence {
        var onExit: (() -> Void)?
        var onStopExit: (() -> Void)?
        var onOpen: ((Coordinate?) -> Void)?
        var placed: [Coordinate] = []
        var removed = 0
        var stops: [Coordinate] = []
        var stopRadii: [Double] = []
        var stopsRemoved = 0
        func open() {}
        func place(around center: Coordinate, radius: Double) { placed.append(center) }
        func remove() { removed += 1 }
        func placeStop(around center: Coordinate, radius: Double) {
            stops.append(center)
            stopRadii.append(radius)
        }
        func removeStop() { stopsRemoved += 1 }
    }

    /// 17 Nov: iOS suspended the app at a stop away from home and nothing woke it for the
    /// rest of the walk, because the stationary fence stays round home.
    @Test func aStopFenceFollowsYouWhileYouAreOutAndGoesWhenYouAreHome() {
        let fake = FakeFence()
        let tracker = makeTracker(geofence: fake)
        tracker.startAlwaysOn()
        tracker.isWalking = { true }
        tracker.isOnConfirmedWalk = { true }
        fake.onOpen?(Coordinate(lat: -33.65, lon: 115.35))
        let manager = CLLocationManager()
        // At home: no stop fence.
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.65, 115.35)])
        #expect(fake.stops.isEmpty)
        // A kilometre out: one round you.
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.659, 115.35)])
        #expect(fake.stops == [Coordinate(lat: -33.659, lon: 115.35)])
        // About 22 m on: close enough to leave where it is.
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.6592, 115.35)])
        #expect(fake.stops.count == 1)
        // A fix too vague to say where you are doesn't move it.
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.661, 115.35, accuracy: 300)])
        #expect(fake.stops.count == 1)
        // About 67 m on: moved up to you.
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.6596, 115.35)])
        #expect(fake.stops.last == Coordinate(lat: -33.6596, lon: 115.35))
        #expect(fake.stops.count == 2)
        // Leaving it wakes the app, and the next fix puts a fresh one round you, however close.
        fake.onStopExit?()
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.6597, 115.35)])
        #expect(fake.stops.count == 3)
        // Home again: it goes.
        let removedBefore = fake.stopsRemoved
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.6501, 115.35)])
        #expect(fake.stops.count == 3)
        #expect(fake.stopsRemoved > removedBefore)
        let removedAtHome = fake.stopsRemoved
        tracker.settle(at: fix(-33.65, 115.35), stationary: true)
        #expect(fake.stopsRemoved == removedAtHome)
    }

    /// 11 and 12 Dec 2026: in a car always on only gets the light watch's rough fixes, which
    /// the stop fence ignored, so it stayed where Mike got in. iOS closed the app after he'd
    /// parked, and walking off from there woke nothing until 500 to 750 m in.
    @Test func onceYouHaveParkedARoughFixPutsTheStopFenceRoundYou() {
        let fake = FakeFence()
        let tracker = makeTracker(geofence: fake)
        tracker.startAlwaysOn()
        var wheels = true
        tracker.isOnWheels = { wheels }
        var still = false
        tracker.isStill = { still }
        fake.onOpen?(Coordinate(lat: -33.65, lon: 115.35))
        let manager = CLLocationManager()
        // Out for dinner about 2 km from home. The first fix only says you've left (the idle
        // watch was on); the next puts one round you.
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.668, 115.35)])
        #expect(fake.stops.isEmpty)
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.668, 115.35)])
        #expect(fake.stops == [Coordinate(lat: -33.668, lon: 115.35)])
        // Driving off with 80 m Wi-Fi and cell fixes: nothing yet, it's where you stop that matters.
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.664, 115.35, accuracy: 80)])
        #expect(fake.stops.count == 1)
        // Stopped, but still in the car by the chip (the lights): nothing yet.
        still = true
        tracker.motionChanged()
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.659, 115.35, accuracy: 80)])
        #expect(fake.stops.count == 1)
        // Parked a kilometre from home: one round where you stopped, wide enough for the fix's
        // error, so walking off from here wakes the app.
        wheels = false
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.659, 115.35, accuracy: 80)])
        #expect(fake.stops.last == Coordinate(lat: -33.659, lon: 115.35))
        #expect(fake.stopRadii.last == 120)
        // Another rough guess 100 m off doesn't move it, and one worse than 200 m says nothing.
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.6599, 115.35, accuracy: 80)])
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.655, 115.35, accuracy: 300)])
        #expect(fake.stops.count == 2)
        // A precise fix takes over: the wide circle could hold a whole short walk.
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.6592, 115.35)])
        #expect(fake.stops.last == Coordinate(lat: -33.6592, lon: 115.35))
        #expect(fake.stopRadii.last == StationaryFence.radius)
    }

    /// A rough fix that shows you've moved on from where you stopped is a move, not a stop, so
    /// it mustn't take the stop fence before the tracker notices (Codex and Gemini, 13 Dec).
    @Test func aRoughFixThatShowsYouHaveMovedOnDoesNotTakeTheStopFence() {
        let fake = FakeFence()
        let tracker = makeTracker(geofence: fake)
        tracker.startAlwaysOn()
        tracker.isOnWheels = { false }
        tracker.isStill = { true }
        fake.onOpen?(Coordinate(lat: -33.65, lon: 115.35))
        let manager = CLLocationManager()
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.668, 115.35)])
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.668, 115.35)])
        tracker.motionChanged()
        #expect(fake.stops.count == 1)
        // On a bus before the chip has noticed: 250 m on with a 100 m fix.
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.66575, 115.35, accuracy: 100)])
        #expect(fake.stops.count == 1)
    }

    /// iOS often reports leaving a fence a minute or two late. One from the drive that comes
    /// once you've stopped mustn't end the looks that settle you where you've parked, but one
    /// after you've parked is taken to be you walking off (Codex and Gemini, 13 Dec).
    @Test func aLateExitFromTheDriveStillLetsYouSettleWhereYouParked() {
        let fake = FakeFence()
        let tracker = makeTracker(geofence: fake)
        tracker.startAlwaysOn()
        var wheels = true
        tracker.isOnWheels = { wheels }
        var still = false
        tracker.isStill = { still }
        fake.onOpen?(Coordinate(lat: -33.65, lon: 115.35))
        let manager = CLLocationManager()
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.668, 115.35)])
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.668, 115.35)])
        #expect(fake.stops.count == 1)
        // Stopped in the car, then the exit from the stop fence back down the road.
        still = true
        tracker.motionChanged()
        fake.onStopExit?()
        // Five minutes on, parked, with only a rough fix in the car park: one goes round you.
        wheels = false
        tracker.parked()
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.66, 115.35, accuracy: 80)])
        #expect(fake.stops.last == Coordinate(lat: -33.66, lon: 115.35))
        // Walking off before the chip says so: the exit stands, so rough fixes don't put the
        // stop fence back round you, and the parked check doesn't undo it.
        fake.onStopExit?()
        tracker.parked()
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.6612, 115.35, accuracy: 80)])
        #expect(fake.stops.count == 2)
    }

    /// Parked just outside home's circle with only a rough fix: it doesn't plainly say you're
    /// home, so you still get a stop fence to leave (Codex, 13 Dec).
    @Test func aRoughFixJustOutsideHomeStillGetsAStopFence() {
        let fake = FakeFence()
        let tracker = makeTracker(geofence: fake)
        tracker.startAlwaysOn()
        var still = false
        tracker.isStill = { still }
        var wheels = true
        tracker.isOnWheels = { wheels }
        fake.onOpen?(Coordinate(lat: -33.65, lon: 115.35))
        let manager = CLLocationManager()
        // Driving back. The first fix only says you've left; the next puts one round you.
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.66, 115.35)])
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.66, 115.35)])
        #expect(fake.stops.count == 1)
        // Stopped about 80 m from home, give or take 80 m, still in the car by the chip.
        still = true
        tracker.motionChanged()
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.65072, 115.35, accuracy: 80)])
        #expect(fake.stops.count == 1)
        // Parked: the drive there doesn't count as moving off from where you stopped.
        wheels = false
        tracker.motionChanged()
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.65072, 115.35, accuracy: 80)])
        #expect(fake.stops.last == Coordinate(lat: -33.65072, lon: 115.35))
    }

    @Test func roughFixesOnlyTakeTheStopFenceWhenTheyAddSomething() {
        typealias T = LocationTracker
        let here = Coordinate(lat: -33.65, lon: 115.35)
        func north(_ metres: Double) -> Coordinate { Coordinate(lat: -33.65 + metres / 111_195, lon: 115.35) }
        #expect(T.stopFenceRadius(accuracy: 10) == StationaryFence.radius)
        #expect(T.stopFenceRadius(accuracy: 100) == 150)
        #expect(T.movesStopFence(from: nil, accuracy: 0, to: here, accuracy: 150))
        // Precise fixes move it 50 m on, as before.
        #expect(!T.movesStopFence(from: here, accuracy: 10, to: north(45), accuracy: 10))
        #expect(T.movesStopFence(from: here, accuracy: 10, to: north(55), accuracy: 10))
        // A precise fix replaces one round a rough fix, even a 65 m one whose circle is the
        // usual 100 m (Gemini, 13 Dec), and a sharper rough one replaces a rougher one.
        #expect(T.movesStopFence(from: here, accuracy: 200, to: north(20), accuracy: 10))
        #expect(T.movesStopFence(from: here, accuracy: 65, to: here, accuracy: 10))
        #expect(T.movesStopFence(from: here, accuracy: 200, to: north(20), accuracy: 65))
        // A rough guess never replaces a precise fence it could be inside (a café's 200 m
        // indoor fix, Gemini), nor wobbles one as rough as itself, but takes it when it
        // plainly says you've gone (a drive away).
        #expect(!T.movesStopFence(from: here, accuracy: 10, to: north(115), accuracy: 200))
        #expect(!T.movesStopFence(from: here, accuracy: 100, to: north(180), accuracy: 100))
        #expect(!T.movesStopFence(from: here, accuracy: 10, to: north(170), accuracy: 80))
        #expect(T.movesStopFence(from: here, accuracy: 10, to: north(200), accuracy: 80))
    }

    /// After a drive, where you stopped was a rough fix from the car. A precise one by the car
    /// isn't you driving off again, or the settle looks stop and the GPS runs while you sit
    /// there (Gemini, 13 Dec).
    @Test func aPreciseFixNearARoughStopDoesNotCountAsMovingOn() {
        let fake = FakeFence()
        let tracker = makeTracker(geofence: fake)
        tracker.startAlwaysOn()
        var wheels = true
        tracker.isOnWheels = { wheels }
        var still = false
        tracker.isStill = { still }
        fake.onOpen?(Coordinate(lat: -33.65, lon: 115.35))
        let manager = CLLocationManager()
        // The first fix only says you've left; the second is the car's last rough one.
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.66, 115.35, accuracy: 80)])
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.66, 115.35, accuracy: 80)])
        still = true
        tracker.motionChanged()
        // Still in the car by the chip, a precise fix 155 m on: where the car really stopped.
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.6614, 115.35)])
        // Parked: a precise fix 22 m from it is still you sitting there.
        wheels = false
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.6616, 115.35)])
        #expect(tracker.watch == .light)
        // Well away is moving on.
        tracker.locationManager(manager, didUpdateLocations: [fix(-33.663, 115.35)])
        #expect(tracker.watch == .live)
    }

    /// Home's fence can still say you're in after a relaunch (it's only the last event it saw),
    /// so a stop exit means look, and a fix back home is what takes it down.
    @Test func aStopExitWhileHomeSaysInsideLooksBeforeRemovingIt() {
        let fake = FakeFence()
        let tracker = makeTracker(geofence: fake)
        tracker.startAlwaysOn()
        fake.onOpen?(Coordinate(lat: -33.65, lon: 115.35))
        fake.onStopExit?()
        #expect(fake.stopsRemoved == 0)
        tracker.settle(at: fix(-33.65, 115.35), stationary: true)
        #expect(fake.stopsRemoved == 1)
    }

    /// An exit that arrives before always on has started (as the launch it caused is still
    /// going) isn't dropped.
    @Test func anExitBeforeAlwaysOnStartsIsHandledOnceItDoes() {
        let fake = FakeFence()
        let tracker = makeTracker(geofence: fake)
        fake.onOpen?(Coordinate(lat: -33.65, lon: 115.35))
        fake.onStopExit?()
        tracker.startAlwaysOn()
        // It took you to be out, so a fix back home counts as coming back in.
        tracker.settle(at: fix(-33.65, 115.35), stationary: true)
        #expect(fake.stopsRemoved == 1)
    }

    private func fix(_ lat: Double, _ lon: Double, accuracy: Double = 10) -> CLLocation {
        CLLocation(coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon), altitude: 0,
                   horizontalAccuracy: accuracy, verticalAccuracy: 10, timestamp: .now)
    }

    @Test func placesTheFenceWhereYouSettleAndRemovesItWhenTurnedOff() {
        let fake = FakeFence()
        let tracker = makeTracker(geofence: fake)
        fake.onOpen?(nil)
        tracker.settle(at: fix(-33.65, 115.35), stationary: false)
        tracker.settle(at: fix(-33.65, 115.35), stationary: true)
        #expect(fake.placed == [Coordinate(lat: -33.65, lon: 115.35)])
        tracker.stopAlwaysOn()
        #expect(fake.removed == 1)
        tracker.settle(at: fix(-33.65, 115.35), stationary: false)
        #expect(fake.placed.count == 2)
    }

    @Test func keepsTheFenceFromLastTimeWhenItOpens() {
        let fake = FakeFence()
        let tracker = makeTracker(geofence: fake)
        fake.onOpen?(Coordinate(lat: -33.65, lon: 115.35))
        tracker.settle(at: fix(-33.65, 115.35), stationary: true)
        #expect(fake.placed.isEmpty)
    }

    private func fix(_ lat: Double, _ lon: Double, minutesAgo: Double) -> CLLocation {
        CLLocation(coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon), altitude: 0,
                   horizontalAccuracy: 10, verticalAccuracy: 10, timestamp: .now.addingTimeInterval(-minutesAgo * 60))
    }

    @Test func aFixBeforeTheSavedFenceLoadsDoesNotReplaceIt() {
        let fake = FakeFence()
        let tracker = makeTracker(geofence: fake)
        // Woken by leaving home: a fix comes in before CLMonitor hands the fence back.
        tracker.settle(at: fix(-33.659, 115.35), stationary: true)
        #expect(fake.placed.isEmpty)
        fake.onOpen?(Coordinate(lat: -33.65, lon: 115.35))
        tracker.settle(at: fix(-33.659, 115.35), stationary: true)
        #expect(fake.placed.isEmpty)
    }

    @Test func theFenceStaysRoundHomeThroughWalksAndShortStops() {
        let fake = FakeFence()
        let tracker = makeTracker(geofence: fake)
        var walking = true
        tracker.isWalking = { walking }
        fake.onOpen?(Coordinate(lat: -33.65, lon: 115.35))
        // Stopped about a kilometre from home, mid-walk: the fence stays at home (15 Nov).
        tracker.settle(at: fix(-33.659, 115.35, minutesAgo: 40), stationary: true)
        #expect(fake.placed.isEmpty)
        // Walk over, but only a short sit at the café so far: still home.
        walking = false
        tracker.settle(at: fix(-33.659, 115.35, minutesAgo: 20), stationary: true)
        #expect(fake.placed.isEmpty)
        // Stayed there more than half an hour all told: now it moves.
        tracker.settle(at: fix(-33.659, 115.35, minutesAgo: 0), stationary: true)
        #expect(fake.placed == [Coordinate(lat: -33.659, lon: 115.35)])
    }

    @Test func watchesLightlyInsideTheFenceAndInCars() {
        typealias T = LocationTracker
        // Settled somewhere: nothing runs, the fence wakes the app.
        #expect(T.watch(confirmedWalk: false, onScreen: false, onWheels: false, insideFence: true) == .idle)
        #expect(T.watch(confirmedWalk: false, onScreen: false, onWheels: true, insideFence: true) == .idle)
        // Left it: GPS on foot, a light watch in a car.
        #expect(T.watch(confirmedWalk: false, onScreen: false, onWheels: false, insideFence: false) == .live)
        #expect(T.watch(confirmedWalk: false, onScreen: false, onWheels: true, insideFence: false) == .light)
        // Automatic walks turn down in cars; manual walks and the live map keep accuracy.
        #expect(T.watch(confirmedWalk: true, onScreen: false, onWheels: true, insideFence: true) == .light)
        #expect(T.watch(confirmedWalk: false, onScreen: true, onWheels: false, insideFence: true) == .live)
    }

    @Test func withoutASessionThePocketWatchKeepsTheGPSAtFullAccuracy() {
        typealias T = LocationTracker
        // Live updates stall in the pocket without a session, so the pocket watch takes over,
        // at home too (a walk from the door) and out. The cheap watches stay as they are.
        #expect(T.withoutSession(.live) == .pocket)
        #expect(T.withoutSession(.light) == .light)
        #expect(T.withoutSession(.idle) == .idle)
    }

    @Test func theSessionIsOnlyLetGoAtHomeWithNoWalkGoing() {
        typealias T = LocationTracker
        // Settled at home, app closed, nothing going on: no session, so no blue arrow.
        #expect(!T.wantsSession(holdAllDay: false, inForeground: false, live: false, insideFence: true, walking: false))
        // A walk that isn't confirmed yet still keeps it, or you'd walk out without one (7 Nov).
        #expect(T.wantsSession(holdAllDay: false, inForeground: false, live: false, insideFence: true, walking: true))
        #expect(T.wantsSession(holdAllDay: false, inForeground: false, live: false, insideFence: false, walking: false))
        #expect(T.wantsSession(holdAllDay: false, inForeground: true, live: false, insideFence: true, walking: false))
        #expect(T.wantsSession(holdAllDay: true, inForeground: false, live: false, insideFence: true, walking: false))
    }

    @Test func anAutomaticPauseKeepsALightWatchAndResumesOnMotion() {
        let tracker = makeTracker(geofence: FakeFence())
        tracker.isOnConfirmedWalk = { true }
        var still = false
        tracker.isStill = { still }
        #expect(tracker.watch == .live)
        still = true
        tracker.motionChanged()
        #expect(tracker.watch == .light)
        still = false
        tracker.motionChanged()
        #expect(tracker.watch == .live)
    }

    @Test func aNewStillAnswerEndsAnUnconfirmedWake() {
        let tracker = makeTracker(geofence: FakeFence())
        tracker.isStill = { true }
        #expect(tracker.watch == .live)
        tracker.motionChanged()
        #expect(tracker.watch == .light)
    }

    @Test func manualWalksKeepAccuracyThroughStopsAndCarMotion() {
        typealias T = LocationTracker
        #expect(T.watch(confirmedWalk: true, onScreen: false, onWheels: false, insideFence: true,
                        manualWalk: true, stationary: true) == .live)
        #expect(T.watch(confirmedWalk: true, onScreen: false, onWheels: true, insideFence: true,
                        manualWalk: true, stationary: true) == .live)
    }

    @Test func aPausedAutomaticWalkResumesInsideItsFence() {
        let fake = FakeFence()
        let tracker = makeTracker(geofence: fake)
        tracker.isOnConfirmedWalk = { true }
        var still = true
        tracker.isStill = { still }
        fake.onOpen?(Coordinate(lat: -33.65, lon: 115.35))
        tracker.motionChanged()
        #expect(tracker.watch == .light)
        still = false
        tracker.motionChanged()
        #expect(tracker.watch == .live)
    }

    @Test func theFenceFromLastTimeMeansYouAreInsideIt() {
        let fake = FakeFence()
        let tracker = makeTracker(geofence: fake)
        #expect(tracker.watch == .live)
        fake.onOpen?(Coordinate(lat: -33.65, lon: 115.35))
        #expect(tracker.watch == .idle)
        tracker.isOnScreen = { true }
        #expect(tracker.watch == .live)
    }

    @Test func settlingPutsYouInsideTheNewFence() {
        let fake = FakeFence()
        let tracker = makeTracker(geofence: fake)
        fake.onOpen?(nil)
        tracker.isOnWheels = { true }
        #expect(tracker.watch == .light)
        tracker.settle(at: fix(-33.65, 115.35), stationary: true)
        #expect(tracker.watch == .idle)
    }

    @Test func waitsWhileYouAreOnAWalk() {
        let fake = FakeFence()
        let tracker = makeTracker(geofence: fake)
        fake.onOpen?(nil)
        tracker.isWalking = { true }
        tracker.settle(at: fix(-33.65, 115.35), stationary: false)
        #expect(fake.placed.isEmpty)
    }

    @Test func walkingForAWhileWakesTheGPSInsideTheFence() {
        typealias T = LocationTracker
        #expect(T.watch(confirmedWalk: false, onScreen: false, onWheels: false, insideFence: true, walkingForAWhile: true) == .live)
        #expect(T.watch(confirmedWalk: false, onScreen: false, onWheels: false, insideFence: true, walkingForAWhile: false) == .idle)
        // The chip's stationary and wheels answers still win.
        #expect(T.watch(confirmedWalk: false, onScreen: false, onWheels: true, insideFence: true, walkingForAWhile: true) == .idle)
        #expect(T.watch(confirmedWalk: false, onScreen: false, onWheels: false, insideFence: true, stationary: true, walkingForAWhile: true) == .idle)
    }

    private func stretch(_ minutesAgo: Double, _ kind: MotionMonitor.Stretch.Kind) -> MotionMonitor.Stretch {
        .init(start: Date(timeIntervalSince1970: 100_000 - minutesAgo * 60), kind: kind)
    }

    private func setOff(_ stretches: [MotionMonitor.Stretch]) -> Double? {
        let now = Date(timeIntervalSince1970: 100_000)
        return MotionMonitor.setOff(in: stretches, now: now).map { now.timeIntervalSince($0) / 60 }
    }

    @Test func setOffIsWhenTheOnFootStretchBegan() {
        #expect(setOff([stretch(60, .other), stretch(10, .onFoot)]) == 10)
    }

    @Test func setOffCarriesThroughAShortPause() {
        #expect(setOff([stretch(60, .other), stretch(10, .onFoot), stretch(5, .other), stretch(4.5, .onFoot)]) == 10)
    }

    @Test func setOffStopsAtALongPauseOrARide() {
        #expect(setOff([stretch(20, .onFoot), stretch(15, .other), stretch(5, .onFoot)]) == 5)
        #expect(setOff([stretch(20, .onFoot), stretch(15, .wheels), stretch(5, .onFoot)]) == 5)
    }

    @Test func noSetOffWithoutAnyWalking() {
        #expect(setOff([stretch(20, .other)]) == nil)
        #expect(setOff([]) == nil)
    }
}
