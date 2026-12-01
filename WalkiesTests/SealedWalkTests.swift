import Foundation
import Testing
@testable import Walkies

/// docs/walk-lifecycle.md: a walk closes the moment it ends, and saved places only ever
/// hold finished walks. These cover the moments around closing that older versions got
/// wrong: steps that come back late or never, the app stopping between writes, and two
/// outings over the same tiles.
@MainActor
@Suite(.serialized)
struct SealedWalkTests {
    let start = 100_000.0

    func point(_ metres: Double, _ elapsed: Double) -> TrackPoint {
        TrackPoint(lat: metres / LocalProjection.earthRadius * 180 / .pi, lon: 0,
                   time: start + elapsed, accuracy: 5, speed: 1)
    }

    func store(_ name: String) -> (Store, URL) {
        let root = URL.temporaryDirectory.appending(path: "Walkies\(name)-\(UUID())")
        return (Store(root: root), root)
    }

    /// A step count that only comes back when the test says so.
    final class HeldSteps {
        var continuation: CheckedContinuation<Int?, Never>?
        var asked = 0
        func count(_ start: Date, _ end: Date) async -> Int? {
            asked += 1
            return await withCheckedContinuation { continuation = $0 }
        }
        func reply(_ count: Int?) { continuation?.resume(returning: count); continuation = nil }
        func waitForQuestion() async { for _ in 0..<1000 where continuation == nil { await Task.yield() } }
    }

    final class Clock: @unchecked Sendable {
        var time: Double
        init(_ time: Double) { self.time = time }
        func now() -> Date { Date(timeIntervalSince1970: time) }
    }

    /// Walks always on through `xs` (metres east), one fix every 40 s from `from`.
    func walk(_ model: AppModel, clock: Clock, _ xs: [Double], from: Double) {
        for (i, x) in xs.enumerated() {
            let fix = point(x, from + Double(i) * 40)
            clock.time = fix.time
            model.recordAlwaysOnForTesting(fix)
        }
    }

    @Test func theStageMovesMatchTheSharedTable() throws {
        let url = ProcessInfo.processInfo.environment["WALKIES_STAGE_TABLE"].map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: "shared/fixtures/walk-stages.json")
        let shared = try Data(contentsOf: url)
        struct Table: Decodable {
            struct Move: Decodable { let from: String; let event: String; let to: String? }
            let stages: [String]
            let events: [String]
            let moves: [Move]
        }
        let table = try JSONDecoder().decode(Table.self, from: shared)
        #expect(Set(table.stages) == Set(WalkStage.allCases.map(\.rawValue)))
        #expect(Set(table.events) == Set(WalkStage.Event.allCases.map(\.rawValue)))
        var allowed: [String: String?] = [:]
        for move in table.moves { allowed["\(move.from) \(move.event)"] = .some(move.to) }
        for stage in WalkStage.allCases {
            for event in WalkStage.Event.allCases {
                let key = "\(stage.rawValue) \(event.rawValue)"
                #expect(stage.allows(event) == (allowed[key] != nil), "\(key)")
                if let to = allowed[key] { #expect(stage.after(event)?.rawValue == to, "\(key)") }
            }
        }
    }

    @Test func aWalkClosesStraightAwayAndItsStepsFillInLater() async throws {
        let (store, _) = store("SealedSteps")
        defer { store.wipe() }
        store.save([ModelFixesTests().city(origin: Coordinate(lat: 0, lon: 0))])
        let steps = HeldSteps()
        let clock = Clock(start)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: true, stepQuery: steps.count, now: clock.now)
        model.countSteps = true
        await model.waitForHistory()
        var changed: [UUID] = []
        model.walksChanged = { changed += $0 }
        walk(model, clock: clock, (0...10).map { Double($0) * 50 }, from: 0)
        let first = try #require(model.activeWalk)
        // Ten minutes later you set off again from the same spot.
        walk(model, clock: clock, (0...4).map { 500 + Double($0) * 50 }, from: 1100)
        let closed = try #require(model.walks.first { $0.id == first.id })
        #expect(closed.stage == .done && closed.endedAt != nil && closed.steps == nil && closed.stepsPending == true)
        #expect(model.activeWalk?.id != first.id)
        #expect(store.loadCities()[0].visited == model.walks[0].newTileHexesByPlace?.values.first)
        await steps.waitForQuestion()
        steps.reply(1234)
        for _ in 0..<1000 where model.walks.first?.steps == nil { await Task.yield() }
        #expect(model.walks.first?.steps == 1234 && model.walks.first?.stepsPending == nil)
        #expect(store.loadWalks().first { $0.id == first.id }?.steps == 1234)
        #expect(changed == [first.id])
    }

    @Test func stepsStillOutstandingWhenTheAppStopsAreAskedForAgain() async throws {
        let (store, root) = store("SealedStepsRelaunch")
        defer { store.wipe() }
        let steps = HeldSteps()
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false, stepQuery: steps.count)
        model.countSteps = true
        await model.waitForHistory()
        model.startWalk()
        let id = try #require(model.activeWalk?.id)
        model.endWalk()
        await steps.waitForQuestion()
        // The app stops before the motion chip answers. A relaunch reads Count steps from
        // UserDefaults, which suites running alongside this one switch off (SyncRecoveryTests),
        // so it's set right before, with no await between for another test to change it.
        let prior = UserDefaults.standard.object(forKey: "countSteps")
        UserDefaults.standard.set(true, forKey: "countSteps")
        let relaunched = AppModel(store: Store(root: root), servicesEnabled: false, alwaysOn: false,
                                  stepQuery: { _, _ in 42 })
        UserDefaults.standard.set(prior, forKey: "countSteps")
        await relaunched.waitForHistory()
        for _ in 0..<1000 where relaunched.walks.first?.steps == nil { await Task.yield() }
        #expect(relaunched.walks.map(\.id) == [id])
        #expect(relaunched.walks.first?.steps == 42 && relaunched.walks.first?.stepsPending == nil)
        steps.reply(7)
    }

    @Test(arguments: [false, true])
    func aWalkSealedJustBeforeTheAppStoppedReachesTheSavedPlacesOnce(placesSaved: Bool) async throws {
        let (store, _) = store("SealedCommit")
        defer { store.wipe() }
        var place = ModelFixesTests().city(origin: Coordinate(lat: 0, lon: 0))
        let points = (0...8).map { point(Double($0) * 50, Double($0) * 40) }
        var preview = place
        let fresh = preview.visit(CoverageTracer.samples(for: points), within: preview.shape())
        #expect(!fresh.isEmpty)
        if placesSaved { place = preview }
        store.save([place])
        store.flush()
        let sealed = Walk(startedAt: Date(timeIntervalSince1970: start), endedAt: Date(timeIntervalSince1970: start + 320),
                          points: points, distance: CoverageTracer.distance(for: points), newTiles: fresh.count,
                          newTilesByPlace: [place.id.uuidString: fresh.count], newTileHexesByPlace: [place.id.uuidString: fresh],
                          addedTilesByPlace: [:], automatic: true, stage: .sealed)
        store.save(sealed)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        await model.waitForHistory()
        #expect(model.cities[0].visited == fresh)
        #expect(store.loadCities()[0].visited == fresh)
        #expect(model.walks.map(\.id) == [sealed.id])
        #expect(store.loadWalks().first?.stage == .done)
        #expect(model.questTileCounts[sealed.id]?[place.id] == fresh.count)
    }

    @Test(arguments: [false, true])
    func aShortOutingSealedJustBeforeTheAppStoppedKeepsOneTileCredit(placesSaved: Bool) async throws {
        let (store, _) = store("SealedShort")
        defer { store.wipe() }
        var place = ModelFixesTests().city(origin: Coordinate(lat: 0, lon: 0))
        let points = (0...4).map { point(Double($0) * 40, Double($0) * 40) }
        var preview = place
        let fresh = preview.visit(CoverageTracer.samples(for: points), within: preview.shape())
        var short = Walk(startedAt: Date(timeIntervalSince1970: start), endedAt: Date(timeIntervalSince1970: start + 160),
                         points: points, newTileHexesByPlace: [place.id.uuidString: fresh], addedTilesByPlace: [:],
                         automatic: true, stage: .sealed)
        short.short = true
        if placesSaved {
            place = preview
            place.tileCredits = [City.TileCredit(id: short.id, at: short.startedAt, hexes: fresh)]
        }
        store.save([place])
        store.flush()
        store.save(short)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        await model.waitForHistory()
        #expect(model.walks.isEmpty)
        #expect(store.loadWalks().isEmpty)
        #expect(model.cities[0].tileCredits?.filter { $0.id == short.id }.count == 1)
        #expect(store.loadCities()[0].tileCredits?.filter { $0.id == short.id }.count == 1)
        #expect(store.loadCities()[0].visited == fresh)
    }

    @Test func savedPlacesNeverHoldTheOpenWalksTiles() async throws {
        let (store, _) = store("SealedOpen")
        defer { store.wipe() }
        store.save([ModelFixesTests().city(origin: Coordinate(lat: 0, lon: 0))])
        let clock = Clock(start)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: true, now: clock.now)
        await model.waitForHistory()
        walk(model, clock: clock, (0...10).map { Double($0) * 50 }, from: 0)
        #expect(!model.autoWalkPending && !model.cities[0].visited.isEmpty)
        model.saveNow(waiting: true)
        #expect(store.loadCities()[0].visited.isEmpty)
        #expect(store.loadCities()[0].tiles == ModelFixesTests().city(origin: Coordinate(lat: 0, lon: 0)).tiles)
    }

    @Test func theEarlierOfTwoOutingsOverTheSameTilesGetsTheCredit() async throws {
        let (store, root) = store("SealedOrder")
        defer { store.wipe() }
        store.save([ModelFixesTests().city(origin: Coordinate(lat: 0, lon: 0))])
        let clock = Clock(start)
        var model = AppModel(store: store, servicesEnabled: false, alwaysOn: true, now: clock.now)
        await model.waitForHistory()
        let route = (0...10).map { Double($0) * 50 }
        walk(model, clock: clock, route, from: 0)
        let first = try #require(model.activeWalk?.id)
        // The same route again after a break, with the app stopped partway through.
        walk(model, clock: clock, Array(route.prefix(6)), from: 1100)
        let second = try #require(model.activeWalk?.id)
        #expect(second != first)
        model.saveNow(waiting: true)
        clock.time += 30
        model = AppModel(store: Store(root: root), servicesEnabled: false, alwaysOn: true, now: clock.now)
        await model.waitForHistory()
        #expect(model.activeWalk?.id == second)
        walk(model, clock: clock, Array(route.dropFirst(6)), from: clock.time - start + 40)
        clock.time += 700
        model.finishStaleAutoWalk()
        let credit = Dictionary(uniqueKeysWithValues: model.walks.map { ($0.id, $0.newTiles) })
        #expect(credit[first]! > 0)
        #expect(credit[second] == 0)
        #expect(store.loadCities()[0].visited == model.walks.first { $0.id == first }?.newTileHexesByPlace?.values.first)
    }

    @Test func aWalkYouStartedIsCarriedOnOrClosedAfterARelaunch() async throws {
        let (store, root) = store("SealedManual")
        defer { store.wipe() }
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        await model.waitForHistory()
        model.startWalk()
        let id = try #require(model.activeWalk?.id)
        #expect(model.activeWalk?.stage == .walking)
        model.saveNow(waiting: true)
        #expect(store.loadWalks().first { $0.id == id }?.stage == .walking)
        let relaunched = AppModel(store: Store(root: root), servicesEnabled: false, alwaysOn: false)
        await relaunched.waitForHistory()
        // Not always on, so it can't carry on by itself: it's closed and kept.
        #expect(relaunched.activeWalk == nil)
        #expect(relaunched.walks.map(\.id) == [id])
        #expect(relaunched.walks.first?.stage == .done && relaunched.walks.first?.endReason == .recovered)
    }

    @Test func aShortOutingWhosePlacesCantBeWrittenStaysSealedUntilTheyCan() async throws {
        let (store, root) = store("SealedBlocked")
        defer { store.wipe() }
        store.save([ModelFixesTests().city(origin: Coordinate(lat: 0, lon: 0))])
        store.flush()
        let clock = Clock(start)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: true, now: clock.now)
        await model.waitForHistory()
        // 200 m out: far enough to count, but too short to be a walk.
        walk(model, clock: clock, (0...4).map { Double($0) * 50 }, from: 0)
        let id = try #require(model.activeWalk?.id)
        #expect(!model.autoWalkPending)
        // A city save still on its way could put the file back.
        store.flush()
        let cities = root.appending(path: "cities.json")
        try FileManager.default.removeItem(at: cities)
        try FileManager.default.createDirectory(at: cities, withIntermediateDirectories: false)
        clock.time += 700
        model.finishStaleAutoWalk()
        #expect(model.activeWalk == nil)
        let kept = try #require(store.loadWalks().first { $0.id == id })
        #expect(kept.stage == .sealed && kept.short == true)
        try FileManager.default.removeItem(at: cities)
        model.saveNow(waiting: true)
        #expect(!store.loadWalks().contains { $0.id == id })
        #expect(store.loadCities()[0].tileCredits?.filter { $0.id == id }.count == 1)
    }

    @Test func aCarriedOutingIsWrittenBeforeItsParentLetsGoOfIt() async throws {
        let (store, root) = store("SealedCarried")
        defer { store.wipe() }
        let points = (0...8).map { point(Double($0) * 50, Double($0) * 40) }
        let next = Walk.LegacyNextWalk(arrival: point(900, 720), point: point(950, 760),
                                       following: (2...7).map { point(900 + Double($0) * 50, 720 + Double($0) * 40) })
        var parent = Walk(startedAt: Date(timeIntervalSince1970: start), points: points, newTileHexesByPlace: [:], automatic: true)
        parent.pendingFinish = Walk.LegacyFinish(at: Date(timeIntervalSince1970: start + 320), reason: .rode, byYou: false, successor: next)
        store.save(parent)
        let blocked = root.appending(path: "walks/\(next.id.uuidString).json")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
        let first = AppModel(store: store, servicesEnabled: false, alwaysOn: false, now: { Date(timeIntervalSince1970: start + 2000) })
        await first.waitForHistory()
        // The only copy of the next outing is still inside its parent.
        #expect(store.loadWalks().first { $0.id == parent.id }?.pendingFinish?.successor?.id == next.id)
        try FileManager.default.removeItem(at: blocked)
        let again = AppModel(store: Store(root: root), servicesEnabled: false, alwaysOn: false, now: { Date(timeIntervalSince1970: start + 2000) })
        await again.waitForHistory()
        #expect(Set(again.walks.map(\.id)) == [parent.id, next.id])
        #expect(Store(root: root).loadWalks().allSatisfy { $0.stage == .done && $0.pendingFinish == nil })
    }

    @Test func aRideAnOlderVersionSawStillSplitsTheOutingAfterTheUpdate() async throws {
        let (store, _) = store("SealedLegacyRide")
        defer { store.wipe() }
        let place = ModelFixesTests().city(origin: Coordinate(lat: 0, lon: 0))
        store.save([place])
        let points = (0...8).map { point(Double($0) * 50, Double($0) * 40) }
        var legacy = Walk(startedAt: Date(timeIntervalSince1970: start), points: points,
                          newTileHexesByPlace: [place.id.uuidString: []], automatic: true)
        legacy.continuation = "rode"
        store.save(legacy)
        let clock = Clock(start + 330)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: true, now: clock.now)
        await model.waitForHistory()
        #expect(model.activeWalk?.id == legacy.id && model.activeWalk?.rideSeen == true)
        // 500 m on in 400 s is walking pace, but the ride says it wasn't walked.
        for (x, t) in [(900.0, 720.0), (950.0, 760.0), (1000.0, 800.0)] {
            clock.time = start + t
            model.recordAlwaysOnForTesting(point(x, t))
        }
        #expect(model.walks.map(\.id) == [legacy.id])
        #expect(model.activeWalk?.id != legacy.id)
        #expect(model.activeWalk?.points.first == point(900, 720))
    }

    @Test func aWalkPulledFromAnotherPhoneOwnsTheTilesItCoveredBeforeTheOpenWalkCloses() async throws {
        let (store, _) = store("SealedRemote")
        defer { store.wipe() }
        let place = ModelFixesTests().city(origin: Coordinate(lat: 0, lon: 0))
        store.save([place])
        let clock = Clock(start + 5000)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: true, now: clock.now)
        await model.waitForHistory()
        walk(model, clock: clock, (0...10).map { Double($0) * 50 }, from: 5000)
        let open = try #require(model.activeWalk?.id)
        let fresh = try #require(model.freshTiles[place.id])
        // The same route, walked earlier on another phone, whose steps it was still waiting on.
        let route = (0...10).map { point(Double($0) * 50, Double($0) * 40) }
        var remote = Walk(startedAt: Date(timeIntervalSince1970: start), endedAt: Date(timeIntervalSince1970: start + 400),
                          points: route, distance: CoverageTracer.distance(for: route), automatic: true, stage: .done)
        remote.stepsPending = true
        await model.addRemote(cities: [], walks: [remote], progress: nil, secrets: [:])
        #expect(model.walks.first { $0.id == remote.id }?.stepsPending == nil)
        #expect((model.freshTiles[place.id] ?? []).isDisjoint(with: fresh))
        model.saveNow(waiting: true)
        #expect(store.loadCities()[0].visited.isSuperset(of: fresh))
        clock.time += 700
        model.finishStaleAutoWalk()
        #expect(model.walks.first { $0.id == open }?.newTiles == 0)
    }

    @Test func aSealedWalkWithUnknownCreditStillPutsItsTilesInThePlacesAfterARelaunch() async throws {
        let (store, _) = store("SealedUnknown")
        defer { store.wipe() }
        store.save([ModelFixesTests().city(origin: Coordinate(lat: 0, lon: 0))])
        store.flush()
        let points = (0...8).map { point(Double($0) * 50, Double($0) * 40) }
        let sealed = Walk(startedAt: Date(timeIntervalSince1970: start), endedAt: Date(timeIntervalSince1970: start + 320),
                          points: points, distance: CoverageTracer.distance(for: points), automatic: true, stage: .sealed)
        store.save(sealed)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        await model.waitForHistory()
        #expect(!store.loadCities()[0].visited.isEmpty)
        #expect(model.walks.first?.stage == .done)
        #expect((model.walks.first?.newTiles ?? 0) > 0)
    }

    @Test func closingAWalkMarksItsPlacesChangedSoTheyGoUpAgain() async throws {
        let (store, _) = store("SealedPlaceChanged")
        defer { store.wipe() }
        store.save([ModelFixesTests().city(origin: Coordinate(lat: 0, lon: 0))])
        let clock = Clock(start)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: true, now: clock.now)
        await model.waitForHistory()
        walk(model, clock: clock, (0...10).map { Double($0) * 50 }, from: 0)
        let before = model.committedCities[0].lastChanged
        try await Task.sleep(for: .milliseconds(5))
        model.endAutoWalk()
        #expect(model.committedCities[0].lastChanged > before)
    }

    @Test func aRetriedCommitKeepsStepsThatArrivedMeanwhile() async throws {
        let (store, root) = store("SealedRetrySteps")
        defer { store.wipe() }
        store.save([ModelFixesTests().city(origin: Coordinate(lat: 0, lon: 0))])
        store.flush()
        let steps = HeldSteps()
        let previous = UserDefaults.standard.object(forKey: "countSteps")
        UserDefaults.standard.set(true, forKey: "countSteps")
        defer { UserDefaults.standard.set(previous, forKey: "countSteps") }
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false, stepQuery: steps.count)
        await model.waitForHistory()
        // A city save still on its way could put the file back.
        store.flush()
        let cities = root.appending(path: "cities.json")
        try FileManager.default.removeItem(at: cities)
        try FileManager.default.createDirectory(at: cities, withIntermediateDirectories: false)
        model.startWalk()
        let id = try #require(model.activeWalk?.id)
        model.endWalk()
        #expect(store.loadWalks().first { $0.id == id }?.stage == .sealed)
        await steps.waitForQuestion()
        steps.reply(321)
        for _ in 0..<1000 where model.walks.first?.steps == nil { await Task.yield() }
        try FileManager.default.removeItem(at: cities)
        model.saveNow(waiting: true)
        let saved = try #require(store.loadWalks().first { $0.id == id })
        #expect(saved.stage == .done && saved.steps == 321 && saved.stepsPending == nil)
    }

    @Test func signingOutForgetsCommitsStillWaitingToBeWritten() async throws {
        let (store, root) = store("SealedWipe")
        defer { store.wipe() }
        store.save([ModelFixesTests().city(origin: Coordinate(lat: 0, lon: 0))])
        store.flush()
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        await model.waitForHistory()
        // A city save still on its way could put the file back.
        store.flush()
        let cities = root.appending(path: "cities.json")
        try FileManager.default.removeItem(at: cities)
        try FileManager.default.createDirectory(at: cities, withIntermediateDirectories: false)
        model.startWalk()
        model.endWalk()
        model.wipeLocalData()
        try? FileManager.default.removeItem(at: cities)
        model.saveNow(waiting: true)
        #expect(store.loadWalks().isEmpty)
    }

    /// An always-on outing becomes a walk 150 m from where it started, and every tile since
    /// the start is uncovered then. Its file has to say so straight away: one still saying
    /// tentative is deleted if the app stops and isn't back within the gap.
    @Test func aWalkIsSavedTheMomentItsConfirmed() throws {
        let (store, root) = store("SealedConfirm")
        defer { store.wipe() }
        store.save([ModelFixesTests().city(origin: Coordinate(lat: 0, lon: 0))])
        let clock = Clock(start)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: true, now: clock.now)
        var i = 0
        while model.activeWalk == nil || model.autoWalkPending {
            let fix = point(Double(i) * 25, Double(i) * 10)
            clock.time = fix.time
            model.recordAlwaysOnForTesting(fix)
            i += 1
            try #require(i < 20)
        }
        let confirmed = try #require(model.activeWalk)
        let saved = try #require(Store(root: root).loadWalks().first { $0.id == confirmed.id })
        #expect(saved.stage == .walking)
        #expect(saved.points.count == confirmed.points.count)
        #expect(confirmed.newTiles > 0)
        #expect(saved.newTiles == confirmed.newTiles)
        #expect(saved.newTileHexesByPlace == confirmed.newTileHexesByPlace)
    }

    /// A place added later credits the walks that went through it, so they go up again.
    /// They're marked to go before their files change, as with steps, so the app stopping
    /// between the two can only send them again.
    @Test func walksAPlaceCreditsAreMarkedToGoUpBeforeTheirFilesChange() async throws {
        let (store, root) = store("SealedCredit")
        defer { store.wipe() }
        let fixtures = ModelFixesTests()
        let place = fixtures.city()
        let points = (0..<8).map { i in
            let c = fixtures.coordinate(in: place, x: Double(i) * 25)
            return TrackPoint(lat: c.lat, lon: c.lon, time: start + Double(i) * 20, accuracy: 5, speed: 1.2)
        }
        var walk = Walk(startedAt: Date(timeIntervalSince1970: start), endedAt: Date(timeIntervalSince1970: start + 160),
                        points: points, distance: 175, newTiles: 0)
        walk.newTilesByPlace = [:]
        walk.newTileHexesByPlace = [:]
        walk.stage = .done
        store.save(walk)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        await model.waitForHistory()
        var creditOnDiskWhenMarked: [Bool] = []
        model.walksChanged = { ids in
            for id in ids {
                let onDisk = Store(root: root).loadWalks().first { $0.id == id }
                creditOnDiskWhenMarked.append(onDisk?.newTileHexesByPlace?[place.id.uuidString] != nil)
            }
        }
        model.add(place, builtFrom: [])
        #expect(creditOnDiskWhenMarked == [false])
        let credited = Store(root: root).loadWalks().first { $0.id == walk.id }
        #expect(credited?.newTileHexesByPlace?[place.id.uuidString]?.isEmpty == false)
    }
}
