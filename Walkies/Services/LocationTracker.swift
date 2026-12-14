import CoreLocation
import Observation
import os

/// GPS for walks. Keeps going with the phone locked in your pocket, using
/// "while using the app" permission plus a background activity session, or
/// runs all the time in always-on mode.
///
/// iOS shows a blue location arrow for as long as the session's held. With Always
/// permission, always on only holds it while the app's open or a walk it started on screen
/// is going, so the arrow isn't up all day at home. iOS only hands out a session while the
/// app's on screen, and live updates stall in the pocket without one (Mike's walk to
/// Busselton Jetty was cut off at 81 m on 3 Nov). So a walk that starts with the app in
/// your pocket uses the pocket watch instead: plain CLLocationManager updates at full
/// accuracy, which Always permission lets the app start and keep in the background with
/// no session. A tap-to-start question was tried first (#82) and lost walks when the
/// notification went unseen (#89); Mike wants walks picked up with no tap (13 Nov 2026).
@Observable
final class LocationTracker: NSObject, CLLocationManagerDelegate {
    nonisolated private static let log = Logger(subsystem: "com.mikecann.walkies", category: "location")

    private(set) var authorization: CLAuthorizationStatus = .notDetermined
    @ObservationIgnored var onLocation: ((CLLocation) -> Void)?
    @ObservationIgnored var onAuthorizationChange: (() -> Void)?
    @ObservationIgnored var isWalking: () -> Bool = { false }
    /// Manual walks keep full accuracy even through a stop.
    @ObservationIgnored var isOnManualWalk: () -> Bool = { false }
    /// An automatic walk that's past pending, including its resumable pause gap.
    @ObservationIgnored var isOnConfirmedWalk: () -> Bool = { false }
    /// The app's on screen, for the you-are-here dot.
    @ObservationIgnored var isOnScreen: () -> Bool = { false }
    /// The app's open, on any tab: the only time iOS will start a background session.
    @ObservationIgnored var isInForeground: () -> Bool = { false }
    /// The motion chip's answers (MotionMonitor).
    @ObservationIgnored var isOnWheels: () -> Bool = { false }
    @ObservationIgnored var isStill: () -> Bool = { false }
    @ObservationIgnored var isOnFoot: () -> Bool = { false }

    @ObservationIgnored private let manager: any LocationDriver
    @ObservationIgnored private let makeBackgroundSession: () -> any TrackerSession
    @ObservationIgnored private let makeAlwaysSession: () -> any TrackerSession
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let sleep: (Duration) async throws -> Void
    @ObservationIgnored private var backgroundSession: (any TrackerSession)?
    /// Tells iOS always on wants Always permission. Without it Core Location treats an app that
    /// uses CLMonitor as "while using", so the fence might not wake it from the pocket once the
    /// background session (and its blue arrow) has gone. It doesn't show the arrow itself.
    /// Apple says to make it again as soon as the app launches in the background.
    @ObservationIgnored private var alwaysSession: (any TrackerSession)?

    var isDenied: Bool { authorization == .denied || authorization == .restricted }

    init(geofence: any Geofence = MonitorFence.shared,
         manager: any LocationDriver = CLLocationManager(),
         makeBackgroundSession: @escaping () -> any TrackerSession = { CLBackgroundActivitySession() },
         makeAlwaysSession: @escaping () -> any TrackerSession = { CLServiceSession(authorization: .always) },
         now: @escaping () -> Date = { .now },
         sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.geofence = geofence
        self.manager = manager
        self.makeBackgroundSession = makeBackgroundSession
        self.makeAlwaysSession = makeAlwaysSession
        self.now = now
        self.sleep = sleep
        super.init()
        geofence.onOpen = { [weak self] center in
            guard let self else { return }
            self.fenceLoaded = true
            guard self.fence.center == nil else { return }
            self.fence.center = center
            // The first significant change can arrive before the saved fence.
            if let center, let arrival = self.parkingFix,
               center.distance(to: arrival.point) - arrival.accuracy > StationaryFence.radius {
                self.outside = true
                if self.stationary && self.isStill() && !self.isOnWheels() {
                    self.placeParkingFenceIfNeeded()
                }
            }
            self.refreshWatch()
        }
        geofence.onExit = { [weak self] in self?.leftFence() }
        geofence.onStopExit = { [weak self] in self?.leftStop() }
        manager.delegate = self
        manager.activityType = .fitness
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 5
        manager.pausesLocationUpdatesAutomatically = false
        authorization = manager.authorizationStatus
    }

    func requestPermissionIfNeeded() {
        if authorization == .notDetermined {
            manager.requestWhenInUseAuthorization()
        }
    }

    func start() {
        stopLight()
        stopIdle()
        backgroundSession = makeBackgroundSession()
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        manager.startUpdatingLocation()
    }

    func stop() {
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
        backgroundSession?.invalidate()
        backgroundSession = nil
    }

    // MARK: Always on

    @ObservationIgnored private var liveTask: Task<Void, Never>?
    @ObservationIgnored private let geofence: any Geofence
    @ObservationIgnored private var fence = StationaryFence()
    @ObservationIgnored private var lastLive: Date?
    @ObservationIgnored private var alwaysOnRunning = false
    /// You've left the fence and haven't settled anywhere since.
    @ObservationIgnored private var outside = false
    @ObservationIgnored private var lightOn = false
    /// The idle watch's cheap location updates are running.
    @ObservationIgnored private var idleOn = false
    /// The chip has said you're on foot for `walkingCheck` without a break.
    @ObservationIgnored private var walkingForAWhile = false
    @ObservationIgnored private var walkingTimer: Task<Void, Never>?
    @ObservationIgnored private var stationary = false
    /// Where you stopped, and how rough the fix that says so was.
    @ObservationIgnored private var pausedAt: Spot?
    @ObservationIgnored private var lastLocation: Spot?
    /// A fresh fix from this stop in the car. Only the stop fence can use it later.
    @ObservationIgnored private var parkingFix: Spot?
    @ObservationIgnored private var rideStoppedAt: Date?

    nonisolated struct Spot {
        var point: Coordinate
        /// The fix's horizontal accuracy, in metres.
        var accuracy: Double
        var time: Date

        init(_ location: CLLocation) {
            point = Coordinate(location.coordinate)
            accuracy = max(location.horizontalAccuracy, 0)
            time = location.timestamp
        }
    }
    @ObservationIgnored private var wasWalking = false
    /// A fence exit that came in before always on started (the launch it relaunched us for),
    /// handled once it has.
    @ObservationIgnored private var exitWaiting = false
    @ObservationIgnored private var stopExitWaiting = false
    /// Where the stop fence is, if this run has placed one.
    @ObservationIgnored private var stopSpot: Spot?
    /// The saved fence has come back from CLMonitor. Until then a fix mustn't place a new
    /// one, or it would replace home before home has loaded (Codex, 16 Nov).
    @ObservationIgnored private var fenceLoaded = false
    /// The pocket watch's GPS updates are running.
    @ObservationIgnored private var pocketOn = false
    /// Fixes the pocket watch has had this run, for the trace.
    @ObservationIgnored private var pocketFixes = 0

    /// How hard always on works.
    nonisolated enum Watch: Equatable {
        /// Live updates: GPS while you're moving.
        case live
        /// Wi-Fi and cell towers, every 25 m or so: enough to notice you've got out of the car.
        case light
        /// No GPS, just cell-tower updates we throw away. They keep the app running so the
        /// motion chip can tell us you've set off. The fence is the backstop if iOS kills it.
        case idle
        /// GPS at full accuracy through plain CLLocationManager updates, for when live
        /// updates would want a session the app can't get from the background.
        case pocket
    }

    /// How far you get from the stop fence's middle before it's moved up to you.
    nonisolated static let stopFenceStep = 50.0

    /// The vaguest fix the stop fence goes round once you've parked. In a car always on only has
    /// the light watch's Wi-Fi and cell fixes (often 65 to 100 m), and taking only 50 m ones left
    /// the stop fence where you got in during the parking replay.
    nonisolated static let stopFenceWorstAccuracy = 200.0

    /// How long you have to stay somewhere before the fence moves there from where it is.
    static let moveFenceAfter: TimeInterval = 30 * 60

    /// How long the chip has to say you're on foot before a walk from home gets the GPS.
    /// Long enough that crossing the kitchen doesn't count.
    static let walkingCheck: Duration = .seconds(30)

    /// Always on used to run live updates whenever you were moving, which meant the GPS ran
    /// for whole drives and every time you walked round the house (28 Oct 2026). Relying on the
    /// fence alone then missed the start of walks: 270 m on 29 and 30 Oct, 10 minutes on 2 Nov,
    /// because iOS takes its time reporting an exit. So the chip wakes the GPS inside the fence.
    nonisolated static func watch(confirmedWalk: Bool, onScreen: Bool, onWheels: Bool, insideFence: Bool,
                                 manualWalk: Bool = false, stationary: Bool = false,
                                 walkingForAWhile: Bool = false) -> Watch {
        if manualWalk || onScreen { return .live }
        if onWheels { return insideFence && !confirmedWalk ? .idle : .light }
        // Keep the walk open, but use Wi-Fi/cell fixes until motion or displacement
        // says it's moving again. This also works when Core Motion isn't available.
        if stationary { return confirmedWalk || !insideFence ? .light : .idle }
        if confirmedWalk { return .live }
        if insideFence { return walkingForAWhile ? .live : .idle }
        return .live
    }

    /// Live updates stall in the background without a session, so the pocket watch does
    /// the same job. The light watch used to stand in, but its 100 m fixes are too rough to
    /// record (the tracer wants 30 m), so walks on 10 Nov saved nothing.
    nonisolated static func withoutSession(_ watch: Watch) -> Watch {
        watch == .live ? .pocket : watch
    }

    private var insideFence: Bool { fence.center != nil && !outside }

    var watch: Watch {
        Self.watch(confirmedWalk: isOnConfirmedWalk(), onScreen: isOnScreen(), onWheels: isOnWheels(),
                   insideFence: fence.center != nil && !outside, manualWalk: isOnManualWalk(), stationary: stationary,
                   walkingForAWhile: walkingForAWhile)
    }

    /// A fence exit can override the chip's old stationary answer until a fresh update.
    func motionChanged(rideStoppedAt: Date? = nil) {
        stationary = isStill()
        if self.rideStoppedAt != rideStoppedAt { parkingFix = nil }
        self.rideStoppedAt = rideStoppedAt
        // Not a fix from a while back, or from the car: either can be hundreds of metres before
        // you stopped, and the first fix where you are would look like driving off (Codex, 13 Dec).
        // In the car the next fix seeds it, and noteMovement follows the car until you've parked.
        let recent = lastLocation.flatMap { now().timeIntervalSince($0.time) < 60 ? $0 : nil }
        pausedAt = stationary && !isOnWheels() ? pausedAt ?? recent : nil
        if stationary && !isOnWheels() { placeParkingFenceIfNeeded() }
        noteWalking()
        settleTries = 0
        // After the refresh, so going still has already moved the pocket or live GPS over to
        // the light watch that lookToSettle works with (Codex, 13 Nov).
        refreshWatch()
        if stationary { lookToSettle() } else { settleCheck?.cancel() }
    }

    /// The timer can fire without any more location updates. A real exit or a
    /// walking sample wins even if the timer was already queued.
    func parked() {
        guard alwaysOnRunning, stationary, isStill(), !isOnWheels() else { return }
        placeParkingFenceIfNeeded()
        settleTries = 0
        refreshWatch()
        lookToSettle()
    }

    private func placeParkingFenceIfNeeded() {
        guard fenceLoaded, let arrival = parkingFix else { return }
        parkingFix = nil
        let age = now().timeIntervalSince(arrival.time)
        // A suspended timer may run well into the next outing.
        guard age >= 0, age <= MotionMonitor.parkedAfter + 60 else {
            TrackerTrace.write("parking fix expired")
            return
        }
        TrackerTrace.write("parked with arrival fix age=\(Int(age))s accuracy=\(Int(arrival.accuracy))m")
        pausedAt = arrival
        placeStopFence(at: arrival, newParkingStop: true)
    }

    private func noteWalking() {
        guard isOnFoot() else {
            walkingTimer?.cancel()
            walkingTimer = nil
            walkingForAWhile = false
            return
        }
        guard walkingTimer == nil, !walkingForAWhile else { return }
        let sleep = self.sleep
        walkingTimer = Task { [weak self] in
            try? await sleep(Self.walkingCheck)
            guard let self, !Task.isCancelled else { return }
            self.walkingTimer = nil
            self.walkingForAWhile = true
            self.refreshWatch()
        }
    }

    private func noteMovement(_ location: CLLocation) {
        guard stationary, let pausedAt, now().timeIntervalSince(location.timestamp) < 10,
              location.horizontalAccuracy >= 0 else { return }
        // Two rough locations can wobble to opposite sides of the stop.
        // Once their circles separate, don't add a further 30 m to the gap.
        // A precise fix still wakes GPS before it moves the stop fence.
        let here = Spot(location)
        let moved = pausedAt.point.distance(to: here.point)
        // Still in the car by the chip: the watch is light whatever this says, and taking you to
        // be moving would end the looks that settle you once you've parked. Follow the car.
        if isOnWheels() {
            self.pausedAt = here
        } else if moved - max(here.accuracy, pausedAt.accuracy) > StationaryFence.settleRadius,
                  here.accuracy <= StationaryFence.worstAccuracy || moved >= here.accuracy + pausedAt.accuracy {
            TrackerTrace.write("movement woke GPS distance=\(Int(moved))m")
            stationary = false
            self.pausedAt = nil
        } else if here.accuracy <= StationaryFence.worstAccuracy,
                  here.accuracy < pausedAt.accuracy, moved <= pausedAt.accuracy {
            // A sharper fix of the same spot. Only inside the old one's circle, so a run of
            // ever sharper fixes can't creep along with you (Codex, 13 Dec).
            self.pausedAt = here
        }
    }

    /// Call when anything `watch` depends on changes.
    func refreshWatch() {
        guard alwaysOnRunning else { return }
        defer { traceState() }
        // A walk that's just ended may have stopped somewhere that only now counts as settled
        // (it couldn't while the walk was on), so look for a precise fix again.
        let walking = isWalking()
        if wasWalking, !walking, outside {
            settleTries = 0
            DispatchQueue.main.async { [weak self] in self?.lookToSettle() }
        }
        wasWalking = walking
        var watch = watch
        refreshSession(live: watch == .live)
        if watch == .live, backgroundSession == nil {
            watch = Self.withoutSession(watch)
        }
        if watch == .live {
            if liveTask == nil { startLiveUpdates() }
        } else {
            liveTask?.cancel()
            liveTask = nil
        }
        // Stops first: these share the manager, so stopping second would undo the start.
        if watch != .light { stopLight() }
        if watch != .idle { stopIdle() }
        if watch != .pocket { stopPocket() }
        if watch == .light { startLight() }
        if watch == .idle { startIdle() }
        if watch == .pocket { startPocket() }
    }

    /// With Always permission the session's only for live updates that started with the app
    /// open, held until you've settled again so a coffee stop doesn't drop to the pocket watch.
    /// While using the app, always on can't run in the background without one.
    /// Any walk counts, not just a confirmed one: on 7 Nov Mike opened the app, set off and
    /// put the phone away before the walk was confirmed, and letting go then (still inside
    /// the fence) left him walking out with no session and no question yet.
    nonisolated static func wantsSession(holdAllDay: Bool, inForeground: Bool, live: Bool,
                                         insideFence: Bool, walking: Bool) -> Bool {
        holdAllDay || inForeground || live || !insideFence || walking
    }

    private func refreshSession(live: Bool) {
        let holdAllDay = !hasAlwaysPermission
        let wanted = Self.wantsSession(holdAllDay: holdAllDay, inForeground: isInForeground(), live: live,
                                       insideFence: insideFence, walking: isWalking())
        if !wanted {
            backgroundSession?.invalidate()
            backgroundSession = nil
        } else if backgroundSession == nil, !hasAlwaysPermission || isInForeground() {
            // With Always permission, one made in the background (iOS relaunching the app)
            // wouldn't keep live updates going, and would hide that there's no real one.
            backgroundSession = makeBackgroundSession()
        }
    }

    private func startIdle() {
        guard !idleOn else { return }
        idleOn = true
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.distanceFilter = 1000
        manager.allowsBackgroundLocationUpdates = true
        manager.startUpdatingLocation()
    }

    private func stopIdle() {
        guard idleOn else { return }
        idleOn = false
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 5
    }

    @ObservationIgnored private var settleCheck: Task<Void, Never>?
    @ObservationIgnored private var settleTries = 0

    /// The light watch only sends a fix every 25 m, and only to 100 m, so a phone that's
    /// stopped outside the fence never got one good enough to settle (50 m), which kept the
    /// session, and the blue arrow, after a walk on 5 Nov 2026. So when you go still out
    /// there it asks for a precise fix for a minute, and tries again every five minutes,
    /// ten times at most until you move again.
    private func lookToSettle() {
        // Ten looks, five minutes apart, so one comes after the half hour the fence needs to
        // move somewhere new (Codex, 16 Nov), even when the first few come while you're still
        // taken to be in the car you've just parked (Codex, 13 Dec).
        guard stationary, outside, lightOn, settleTries < 10 else { return }
        settleTries += 1
        stopLight()
        startLight()
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        settleCheck?.cancel()
        let sleep = self.sleep
        settleCheck = Task { [weak self] in
            try? await sleep(.seconds(60))
            guard let self, !Task.isCancelled else { return }
            if self.lightOn { self.manager.desiredAccuracy = kCLLocationAccuracyHundredMeters }
            try? await sleep(.seconds(240))
            guard !Task.isCancelled else { return }
            self.lookToSettle()
        }
    }

    /// Like the manual walk's GPS (start()), but with no session, so no blue arrow.
    private func startPocket() {
        guard !pocketOn else { return }
        pocketOn = true
        pocketFixes = 0
        TrackerTrace.write("pocket GPS on")
        manager.desiredAccuracy = kCLLocationAccuracyBest
        // No filter: Apple's advice for background updates with the indicator hidden, or iOS
        // can stop sending them. The tracer thins the fixes out itself.
        manager.distanceFilter = kCLDistanceFilterNone
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = false
        manager.startUpdatingLocation()
    }

    private func stopPocket() {
        guard pocketOn else { return }
        pocketOn = false
        TrackerTrace.write("pocket GPS off after \(pocketFixes) fixes")
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
        manager.distanceFilter = 5
    }

    private func startLight() {
        guard !lightOn else { return }
        lightOn = true
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = 25
        manager.allowsBackgroundLocationUpdates = true
        manager.startUpdatingLocation()
    }

    private func stopLight() {
        guard lightOn else { return }
        lightOn = false
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 5
    }

    /// A fix plainly outside the fence (even the near edge of its accuracy circle) means
    /// you've left, even if the fence hasn't said so yet.
    private func noteOutside(_ location: CLLocation) {
        guard !outside, let center = fence.center else { return }
        if center.distance(to: Coordinate(location.coordinate)) - max(location.horizontalAccuracy, 0) > StationaryFence.radius {
            outside = true
        }
    }

    var hasAlwaysPermission: Bool { authorization == .authorizedAlways }

    /// From "not asked yet" this shows the usual prompt. From "while using the app" it
    /// offers the upgrade to Always, which iOS only shows once; after that it's Settings.
    func requestAlwaysPermission() {
        manager.requestAlwaysAuthorization()
    }

    /// Tracking without pressing Start walk. Live updates pause by themselves while
    /// you're sitting still and pick up again when you move. If the app's been closed,
    /// the stationary fence relaunches it in the background once you leave where you
    /// settled. Significant-change monitoring is the backstop for when there's no fence.
    func startAlwaysOn() {
        guard !alwaysOnRunning else { return }
        alwaysOnRunning = true
        TrackerTrace.write("always on started")
        if alwaysSession == nil { alwaysSession = makeAlwaysSession() }
        // Left on by a manual walk earlier in this launch, it'd show the arrow all day.
        manager.showsBackgroundLocationIndicator = false
        manager.startMonitoringSignificantLocationChanges()
        geofence.open()
        refreshWatch()
        if exitWaiting { exitWaiting = false; leftFence() }
        if stopExitWaiting { stopExitWaiting = false; leftStop() }
    }

    func stopAlwaysOn() {
        alwaysOnRunning = false
        parkingFix = nil
        rideStoppedAt = nil
        exitWaiting = false
        stopExitWaiting = false
        outside = false
        settleCheck?.cancel()
        settleCheck = nil
        liveTask?.cancel()
        liveTask = nil
        walkingTimer?.cancel()
        walkingTimer = nil
        walkingForAWhile = false
        stopLight()
        stopIdle()
        stopPocket()
        manager.stopMonitoringSignificantLocationChanges()
        alwaysSession?.invalidate()
        alwaysSession = nil
        backgroundSession?.invalidate()
        backgroundSession = nil
        removeFence()
    }

    /// Opens the stationary fence at launch, so an exit that relaunched the app arrives.
    func openFence() {
        geofence.open()
    }

    func removeFence() {
        fence.reset()
        geofence.remove()
        dropStopFence()
    }

    private func startLiveUpdates() {
        liveTask?.cancel()
        liveTask = Task { [weak self] in
            var last: CLLocation?
            do {
                for try await update in CLLocationUpdate.liveUpdates(.fitness) {
                    guard let self, !Task.isCancelled else { return }
                    last = update.location ?? last
                    self.lastLive = update.stationary ? nil : self.now()
                    self.stationary = update.stationary
                    if let location = update.location {
                        self.lastLocation = self.isOnWheels() ? nil : Spot(location)
                        if update.stationary { self.pausedAt = Spot(location) }
                        self.noteOutside(location)
                        self.followWithStopFence(location)
                        self.onLocation?(location)
                    }
                    if let last {
                        if update.stationary { self.pausedAt = Spot(last) }
                        self.settle(at: last, stationary: update.stationary)
                    }
                    self.refreshWatch()
                }
            } catch {
                Self.log.error("Live updates stopped: \(error)")
            }
        }
    }

    /// Anywhere inside the circle counts as back: the house can be 40 m from where the fence
    /// was centred, and needing 30 m kept the session (and the arrow) on (Codex, 16 Nov).
    /// Checked even while the chip still says you're in the car, which it can after you've
    /// parked at home.
    @discardableResult
    private func noteBackInside(_ location: CLLocation) -> Bool {
        guard outside, let center = fence.center, location.horizontalAccuracy >= 0,
              location.horizontalAccuracy <= StationaryFence.worstAccuracy,
              now().timeIntervalSince(location.timestamp) < 10,
              center.distance(to: Coordinate(location.coordinate)) + location.horizontalAccuracy <= StationaryFence.radius
        else { return false }
        outside = false
        fence.forgetSettling()
        dropStopFence()
        TrackerTrace.write("back inside the fence")
        refreshWatch()
        return true
    }

    /// Moves the stationary fence when this fix means you've settled somewhere new.
    func settle(at location: CLLocation, stationary: Bool) {
        // Not a cached fix from wherever you were when updates started.
        guard stationary || now().timeIntervalSince(location.timestamp) < 10 else { return }
        let point = Coordinate(location.coordinate)
        if noteBackInside(location) { return }
        guard fenceLoaded else { return }
        var next = fence
        guard let center = next.add(point, time: location.timestamp.timeIntervalSince1970, accuracy: location.horizontalAccuracy, stationary: stationary, walking: isWalking()) else {
            fence = next
            // Back where you were (home after a walk, say): inside again, though the fence stays put.
            if fence.settledInPlace, outside {
                outside = false
                dropStopFence()
                TrackerTrace.write("settled back where the fence is")
                refreshWatch()
            }
            return
        }
        // The fence has to stay round home, because leaving it is what wakes the app once iOS
        // has closed it. On 14 Nov it moved to a stop mid-walk, iOS closed the app, and leaving
        // home on 15 Nov woke nothing: that walk was lost. So it never moves during a walk
        // (Android has done this since #58), and only moves somewhere you've stayed a good
        // while, so a café at the end of a walk doesn't take it either. Settling progress is
        // kept, so a long stay still gets there.
        if let current = fence.center {
            let stayedFor = location.timestamp.timeIntervalSince1970 - (next.settlingSince ?? .infinity)
            if isWalking() || stayedFor < Self.moveFenceAfter {
                next.center = current
                fence = next
                return
            }
        }
        fence = next
        outside = false
        dropStopFence()
        TrackerTrace.write("settled somewhere new")
        geofence.place(around: center, radius: StationaryFence.radius)
        refreshWatch()
    }

    /// You've left where you settled. Live updates should pick up again by themselves,
    /// but start them afresh unless they're plainly already coming in.
    private func leftFence() {
        guard alwaysOnRunning else { exitWaiting = true; return }
        TrackerTrace.write("handling home exit")
        outside = true
        wakeUp()
    }

    /// The stationary fence stays round home all through a walk, so once you're out it can't
    /// wake the app again. On 17 Nov 2026 Mike walked to his mother-in-law's, sat there half
    /// an hour, and iOS suspended the app; nothing woke it for the walk on, or the walk home,
    /// until he came back within reach of home's fence: that whole stretch was lost. So while
    /// you're out a second circle follows you, moved up whenever you're `stopFenceStep` from
    /// its middle, and wherever the app's stopped, walking on out of it wakes it again.
    private func followWithStopFence(_ location: CLLocation) {
        let accuracy = location.horizontalAccuracy
        guard alwaysOnRunning, accuracy >= 0, accuracy <= Self.stopFenceWorstAccuracy,
              (0..<10).contains(now().timeIntervalSince(location.timestamp)) else { return }
        let spot = Spot(location)
        if let rideStoppedAt {
            // A batched location from before the stop can still be under ten seconds old.
            guard spot.time >= rideStoppedAt, parkingFix.map({ spot.time >= $0.time }) ?? true else { return }
            if !fenceLoaded || (isOnWheels() && accuracy > StationaryFence.worstAccuracy) {
                // An unknown motion sample doesn't end the stop or supply a new arrival.
                guard stationary, isStill() else { return }
                if let parkingFix, parkingFix.accuracy <= accuracy,
                   parkingFix.point.distance(to: spot.point) <= accuracy + parkingFix.accuracy { return }
                if parkingFix == nil { TrackerTrace.write("holding rough arrival fix until parked") }
                parkingFix = spot
                return
            }
        }
        parkingFix = nil
        placeStopFence(at: spot)
    }

    private func placeStopFence(at spot: Spot, newParkingStop: Bool = false) {
        guard alwaysOnRunning, outside, fence.center != nil else { return }
        let accuracy = spot.accuracy
        if accuracy > StationaryFence.worstAccuracy, !stationary || isOnWheels() { return }
        let here = spot.point
        // Plainly back within home's circle: that fence will do, and the fix is about to say
        // you're in (the same test as noteBackInside). A rough fix near home might be just
        // outside it, so that still gets one.
        if let home = fence.center, accuracy <= StationaryFence.worstAccuracy,
           home.distance(to: here) + accuracy <= StationaryFence.radius { return }
        // Measure a departure from the same spot we asked iOS to watch.
        // An indoor fix after a precise one can be much worse.
        if stationary, !isOnWheels(), let stopSpot, stopSpot.accuracy < accuracy,
           stopSpot.point.distance(to: here) <= accuracy {
            pausedAt = stopSpot
        }
        // A later confirmed stop can be inside the previous rough circle.
        let previousAccuracy = stopSpot?.accuracy ?? 0
        let replacingRoughStop = newParkingStop && previousAccuracy > StationaryFence.worstAccuracy
        guard replacingRoughStop || Self.movesStopFence(from: stopSpot?.point, accuracy: previousAccuracy,
                                                       to: here, accuracy: accuracy) else { return }
        if stationary, !isOnWheels(), accuracy < (pausedAt?.accuracy ?? .infinity) {
            pausedAt = spot
        }
        stopSpot = spot
        geofence.placeStop(around: here, radius: Self.stopFenceRadius(accuracy: accuracy))
    }

    /// Whether this fix should take the stop fence. Precise fixes move it 50 m on, and replace
    /// one round a rough fix. A rough one only takes it when it's sharper at the same stop,
    /// or plainly says you're outside it even allowing for its error (a drive away
    /// from the last one, say), so it never swaps a good fence for a guess nearby.
    nonisolated static func movesStopFence(from center: Coordinate?, accuracy old: Double,
                                           to here: Coordinate, accuracy new: Double) -> Bool {
        guard let center else { return true }
        let precise = StationaryFence.worstAccuracy
        if new <= precise { return old > precise || center.distance(to: here) >= stopFenceStep }
        if old > precise, new < old, center.distance(to: here) <= StationaryFence.settleRadius { return true }
        return center.distance(to: here) - new > stopFenceRadius(accuracy: old)
    }

    /// Wider round a rough fix, so you're inside it wherever you really are.
    nonisolated static func stopFenceRadius(accuracy: Double) -> Double {
        max(StationaryFence.radius, accuracy * 1.5)
    }

    /// Home again, or the stationary fence has moved to where you are: it's the one to leave now.
    /// Removed even when this run didn't place it, as one from before a relaunch may still be there.
    private func dropStopFence() {
        parkingFix = nil
        stopSpot = nil
        geofence.removeStop()
    }

    /// You've walked on from where the app was stopped while you were out.
    private func leftStop() {
        guard alwaysOnRunning else { stopExitWaiting = true; return }
        TrackerTrace.write("handling stop exit")
        // Any fix from here on puts it round you again.
        stopSpot = nil
        // It only goes up while you're out, so take it you're out, even when home's fence still
        // says you're in (after a relaunch that's just the last event it saw, not where you are).
        // The GPS this turns on settles it: a fix back home puts you inside and takes it down.
        outside = true
        wakeUp()
    }

    private func wakeUp() {
        // Stopped in the car by the chip: an exit now is iOS running late with one from the
        // drive, and taking you to be moving would end the looks that settle you once you've
        // parked (Codex and Gemini, 13 Dec). Walking off says so, and drives the walk as usual.
        if !(isOnWheels() && (isStill() || rideStoppedAt != nil)) {
            // A delayed exit can beat the five-minute timer. Preserve the stop
            // without suppressing the wake in case this really is a departure.
            if stationary && isStill() { placeParkingFenceIfNeeded() }
            parkingFix = nil
            stationary = false
            pausedAt = nil
        }
        guard liveTask != nil, backgroundSession != nil else { return refreshWatch() }
        if let lastLive, now().timeIntervalSince(lastLive) < 10 { return }
        startLiveUpdates()
    }

    @ObservationIgnored private var lastTrace = ""

    /// Only when something that decides the session or the question changes.
    private func traceState() {
        let line = "watch=\(watch) session=\(backgroundSession != nil) fence=\(fence.center != nil) outside=\(outside) "
            + "walk=\(isWalking()) confirmed=\(isOnConfirmedWalk()) still=\(stationary) foot=\(isOnFoot()) wheels=\(isOnWheels()) "
            + "fg=\(isInForeground()) always=\(hasAlwaysPermission) "
            + "light=\(lightOn) idle=\(idleOn) pocket=\(pocketOn) live=\(liveTask != nil)"
        guard line != lastTrace else { return }
        lastTrace = line
        TrackerTrace.write(line)
    }

    // The manager was made on the main thread, so its callbacks arrive there too.

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        MainActor.assumeIsolated {
            for location in locations {
                // Only there to keep the app running, and far too vague to record. A
                // significant-change fix can still show you've gone, if it's clear enough.
                if idleOn {
                    noteOutside(location)
                    // This significant change may be the only fix after parking.
                    if outside, stationary, isStill(), rideStoppedAt != nil {
                        followWithStopFence(location)
                        // A restored ride may already be parked. No timer will
                        // run to start the checks after leaving the idle watch.
                        if !isOnWheels() {
                            refreshWatch()
                            lookToSettle()
                        }
                    }
                    continue
                }
                // Light watch and significant-change fixes, while always on.
                if alwaysOnRunning {
                    noteOutside(location)
                    // Movement first: a rough fix that shows you've moved on mustn't take the
                    // stop fence as if you were still stopped (Codex and Gemini, 13 Dec).
                    noteMovement(location)
                    followWithStopFence(location)
                    if now().timeIntervalSince(location.timestamp) < 10, location.horizontalAccuracy >= 0 {
                        if stationary, pausedAt == nil { pausedAt = Spot(location) }
                        // Not from the car: see motionChanged (Gemini, 13 Dec).
                        lastLocation = isOnWheels() ? nil : Spot(location)
                    }
                    // Not in a car: stopping at the lights isn't settling somewhere.
                    // Fresh fixes only: restarting the watch can hand back a cached one from
                    // home, which would look like you'd settled back there (Codex, 8 Nov).
                    if lightOn || pocketOn, now().timeIntervalSince(location.timestamp) < 10,
                       !noteBackInside(location), !isOnWheels() {
                        settle(at: location, stationary: isStill())
                    }
                    if pocketOn {
                        pocketFixes += 1
                        // Proof on the trace that the GPS kept going in the pocket.
                        if pocketFixes % 50 == 0 { TrackerTrace.write("pocket GPS \(pocketFixes) fixes") }
                    }
                }
                onLocation?(location)
            }
            refreshWatch()
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        MainActor.assumeIsolated {
            authorization = status
            refreshWatch()
            onAuthorizationChange?()
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        TrackerTrace.write("location error code=\((error as NSError).code)")
        Self.log.error("Location error: \(error)")
    }
}
