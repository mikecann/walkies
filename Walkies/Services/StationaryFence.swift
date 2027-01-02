import CoreLocation
import os

/// Decides where the stationary fence goes. Always on keeps a circle around wherever
/// you've settled, so leaving it wakes the app straight away rather than waiting
/// for a cell tower change, which can take a kilometre or more.
nonisolated struct StationaryFence {
    static let radius = 100.0
    /// Fixes within this of each other count as staying put.
    static let settleRadius = 30.0
    /// Staying put this long counts as settled, even if iOS doesn't say you're stationary.
    static let settleTime: TimeInterval = 2 * 60
    /// Fixes vaguer than this, in metres, are no good for placing it.
    static let worstAccuracy = 50.0

    /// Where the fence is now, if there is one.
    var center: Coordinate?
    /// The last fix settled you back inside the fence where it already is, so it didn't move.
    private(set) var settledInPlace = false
    private var settling: (point: Coordinate, time: TimeInterval)?
    /// When you got to where you're settling now, if anywhere.
    var settlingSince: TimeInterval? { settling?.time }

    init(center: Coordinate? = nil) {
        self.center = center
    }

    /// Returns where to put the fence when this fix means you've settled somewhere new.
    /// - Parameters:
    ///   - stationary: iOS says you've stopped moving.
    ///   - walking: a walk is in progress, so the first fix isn't necessarily where you'll stop.
    mutating func add(_ point: Coordinate, time: TimeInterval, accuracy: Double, stationary: Bool, walking: Bool) -> Coordinate? {
        settledInPlace = false
        guard accuracy >= 0, accuracy <= Self.worstAccuracy else { return nil }
        if let settling, settling.point.distance(to: point) <= Self.settleRadius, time >= settling.time {
            // Still here.
        } else {
            settling = (point, time)
        }
        let stayed = settling.map { time - $0.time >= Self.settleTime } ?? false
        guard stationary || stayed || (center == nil && !walking) else { return nil }
        if let center, center.distance(to: point) <= Self.settleRadius {
            settledInPlace = true
            return nil
        }
        center = point
        return point
    }

    mutating func reset() {
        center = nil
        settling = nil
    }

    /// Back home: time spent somewhere else so far doesn't count towards settling there.
    mutating func forgetSettling() {
        settling = nil
    }
}

/// A circle iOS watches for us, even while the app isn't running. Two of them: the
/// stationary fence round home, and the stop fence that follows you while you're out.
protocol Geofence: AnyObject {
    /// Called when you leave the stationary fence.
    var onExit: (() -> Void)? { get set }
    /// Called when you leave the stop fence.
    var onStopExit: (() -> Void)? { get set }
    /// Called once it's open, with where the stationary fence was left last time.
    var onOpen: ((Coordinate?) -> Void)? { get set }
    func open()
    func place(around center: Coordinate, radius: Double)
    func remove()
    func placeStop(around center: Coordinate, radius: Double)
    func removeStop()
}

/// The stationary fence as a CLMonitor. iOS keeps its condition between launches and
/// relaunches the app in the background when it changes, so it has to be opened again
/// by the same name at launch for that event to be delivered.
final class MonitorFence: Geofence {
    /// iOS allows one monitor per name in a process, so every tracker shares this one.
    static let shared = MonitorFence()
    nonisolated private static let log = Logger(subsystem: "com.mikecann.walkies", category: "location")
    /// Letters and digits only: CLMonitor throws on anything else.
    private static let name = "WalkiesStationary"
    private static let identifier = "here"
    /// The stop fence, in the same monitor so one relaunch delivers both.
    private static let stopIdentifier = "stop"

    var onExit: (() -> Void)?
    var onStopExit: (() -> Void)?
    var onOpen: ((Coordinate?) -> Void)?
    private var monitor: Task<CLMonitor, Never>?
    private var events: Task<Void, Never>?
    /// The last add or remove, so they reach the monitor in order.
    private var change: Task<Void, Never>?

    private init() {}

    func open() {
        _ = opened()
    }

    func place(around center: Coordinate, radius: Double) {
        add(around: center, radius: radius, identifier: Self.identifier)
    }

    func remove() {
        remove(Self.identifier)
    }

    func placeStop(around center: Coordinate, radius: Double) {
        add(around: center, radius: radius, identifier: Self.stopIdentifier)
    }

    func removeStop() {
        remove(Self.stopIdentifier)
    }

    private func add(around center: Coordinate, radius: Double, identifier: String) {
        let monitor = opened()
        let previous = change
        change = Task {
            await previous?.value
            let condition = CLMonitor.CircularGeographicCondition(center: center.cl, radius: radius)
            await monitor.value.add(condition, identifier: identifier, assuming: .satisfied)
            TrackerTrace.write("monitor added \(identifier) radius=\(Int(radius))m")
        }
    }

    private func remove(_ identifier: String) {
        let monitor = opened()
        let previous = change
        change = Task {
            await previous?.value
            await monitor.value.remove(identifier)
            TrackerTrace.write("monitor removed \(identifier)")
        }
    }

    private func opened() -> Task<CLMonitor, Never> {
        if let monitor { return monitor }
        let monitor = Task { await CLMonitor(Self.name) }
        self.monitor = monitor
        events = Task { [weak self] in
            let monitor = await monitor.value
            let record = await monitor.record(for: Self.identifier)
            let condition = record?.condition as? CLMonitor.CircularGeographicCondition
            // Already left it: still hand over where it is, so a stop on the walk iOS relaunched
            // us for can't move it (that lost a walk on 15 Nov), then say you're outside.
            let left = record?.lastEvent.state == .unsatisfied
            // The stop fence is only there to wake the app, so having left it is all that matters.
            let stop = await monitor.record(for: Self.stopIdentifier)
            let leftStop = stop?.lastEvent.state == .unsatisfied
            for id in [Self.identifier, Self.stopIdentifier] {
                guard let saved = id == Self.identifier ? record : stop else {
                    TrackerTrace.write("monitor restored \(id) missing")
                    continue
                }
                let last = saved.lastEvent
                TrackerTrace.write("monitor restored \(id) state=\(last.state) age=\(Int(-last.date.timeIntervalSinceNow))s")
            }
            self?.onOpen?(condition.map { Coordinate($0.center) })
            if left { self?.onExit?() }
            if leftStop { self?.onStopExit?() }
            do {
                for try await event in await monitor.events {
                    Self.log.info("Fence \(event.identifier): \(String(describing: event.state))")
                    TrackerTrace.write("monitor event \(event.identifier) state=\(event.state) age=\(Int(-event.date.timeIntervalSinceNow))s")
                    guard event.state == .unsatisfied else { continue }
                    if event.identifier == Self.identifier { self?.onExit?() }
                    if event.identifier == Self.stopIdentifier { self?.onStopExit?() }
                }
            } catch {
                TrackerTrace.write("monitor stopped code=\((error as NSError).code)")
                Self.log.error("Stationary fence stopped: \(error)")
            }
        }
        return monitor
    }
}
