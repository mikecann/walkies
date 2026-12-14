import CoreLocation
import Foundation
import Testing
@testable import Walkies

/// Sync must never lose places or walks: not from a file that won't load, a bad
/// download, a sign-out mid-sync or someone else signing in on the same phone.
@MainActor
@Suite(.serialized)
struct SyncSafetyTests {
    func root() -> URL {
        let base = ProcessInfo.processInfo.environment["WALKIES_TEST_ROOT"].map { URL(fileURLWithPath: $0) }
            ?? URL.temporaryDirectory.appending(path: "WalkiesSyncSafetyTests")
        return base.appending(path: UUID().uuidString)
    }

    func city(_ name: String = "Test place") -> City {
        let grid = HexGrid.world
        let origin = Coordinate(lat: 12.345, lon: 45.678)
        let base = grid.hex(containing: origin)
        let ring = [SIMD2(-1000.0, -1000), SIMD2(1000.0, -1000), SIMD2(1000.0, 1000), SIMD2(-1000.0, 1000)]
            .map { grid.projection.unproject(grid.centre(of: base) + $0) }
        return City(name: name, detail: "Tests",
                    boundary: Boundary(polygons: [GeoPolygon(outer: ring, holes: [])]),
                    tiles: Set((0..<20).map { Hex(q: base.q + Int32($0), r: base.r) }),
                    visited: [base], roads: [])
    }

    func walk(_ n: Int, in city: City) -> Walk {
        let date = Date.now.addingTimeInterval(-Double(n + 1) * 86400)
        let centre = city.grid.centre(of: city.grid.hex(containing: city.boundary.centre))
        let points = [0.0, 15.0, 30.0].enumerated().map { index, x in
            let c = city.grid.projection.unproject(centre + SIMD2(x, 0))
            return TrackPoint(lat: c.lat, lon: c.lon, time: date.timeIntervalSince1970 + Double(index) * 20, accuracy: 5, speed: 1)
        }
        return Walk(startedAt: date, endedAt: date.addingTimeInterval(600), points: points, distance: 300, newTiles: 1)
    }

    func client(_ server: SafetyServer) -> ConvexClient {
        SafetyProtocol.server = server
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SafetyProtocol.self]
        return ConvexClient(token: nil, session: URLSession(configuration: configuration))
    }

    @Test func corruptCitiesFileNeverDeletesFromTheAccount() async throws {
        let root = root()
        let store = Store(root: root)
        defer { store.wipe() }
        let place = city()
        store.save([place])
        let server = SafetyServer()
        let client = client(server)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        let engine = SyncEngine(model: model, store: store, isSignedIn: { true }, makeClient: { client })
        await engine.sync()
        #expect(engine.status == .idle)
        #expect(await server.places.count == 1)

        store.flush()
        try Data("not json".utf8).write(to: root.appending(path: "cities.json"))
        let relaunched = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        #expect(relaunched.cities.isEmpty)
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(files.contains { $0.hasPrefix("cities.corrupt-") })
        let again = SyncEngine(model: relaunched, store: store, isSignedIn: { true }, makeClient: { client })
        await again.sync()
        #expect(again.status == .idle)
        #expect(!(await server.calls).contains("sync:deletePlace"))
        #expect(await server.places.count == 1)
        // Pull brings it back.
        #expect(relaunched.cities.map(\.id) == [place.id])
        #expect(store.loadCities().map(\.id) == [place.id])
    }

    @Test func deletedPlacesArePushedOnceAndNotPulledBack() async throws {
        let store = Store(root: root())
        defer { store.wipe() }
        let keep = city("Keep"), gone = city("Gone")
        store.save([keep, gone])
        let server = SafetyServer()
        let client = client(server)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        await model.waitForHistory()
        let engine = SyncEngine(model: model, store: store, isSignedIn: { true }, makeClient: { client })
        await engine.sync()
        #expect(await server.places.count == 2)

        model.deleteCities(at: IndexSet(integer: 1))
        #expect(store.loadSyncState().deletedPlaces == [gone.id])
        #expect(engine.waiting == 1)
        // Survives a relaunch before there's signal.
        let relaunched = SyncEngine(model: model, store: store, isSignedIn: { true }, makeClient: { client })
        await relaunched.sync()
        #expect(relaunched.status == .idle)
        #expect(await server.deleted == [gone.id.uuidString])
        #expect(await server.places.keys.sorted() == [keep.id.uuidString])
        #expect(store.loadSyncState().deletedPlaces?.isEmpty != false)
        #expect(model.cities.map(\.id) == [keep.id])
        await relaunched.sync()
        #expect(await server.deleted.count == 1)
    }

    /// A place deleted on one phone goes from the account's other phones too, and their
    /// copy can't bring it back, even after they walked there. The same suburb added again
    /// later is a new place, and stays.
    @Test func aPlaceDeletedOnAnotherPhoneGoesFromThisOneToo() async throws {
        let server = SafetyServer()
        let client = client(server)
        var gone = city("Gone")
        let keep = city("Keep")
        gone.id = City.id(forOSM: 4242)
        let phones = (0..<2).map { _ in Store(root: root()) }
        defer { for store in phones { store.wipe() } }
        phones[0].save([gone, keep])
        let a = AppModel(store: phones[0], servicesEnabled: false, alwaysOn: false)
        await a.waitForHistory()
        let syncA = SyncEngine(model: a, store: phones[0], isSignedIn: { true }, makeClient: { client })
        await syncA.sync()
        let b = AppModel(store: phones[1], servicesEnabled: false, alwaysOn: false)
        await b.waitForHistory()
        let syncB = SyncEngine(model: b, store: phones[1], isSignedIn: { true }, makeClient: { client })
        await syncB.sync()
        #expect(Set(b.cities.map(\.id)) == [gone.id, keep.id])

        a.deleteCities(at: IndexSet(integer: a.cities.firstIndex { $0.id == gone.id }!))
        await syncA.sync()
        // B walked there meanwhile, so its copy is newer than the one A deleted.
        let before = b.cities.first { $0.id == gone.id }!.lastChanged
        let centre = gone.grid.centre(of: gone.grid.hex(containing: gone.boundary.centre))
        b.startWalk()
        for i in 0..<8 {
            let c = gone.grid.projection.unproject(centre + SIMD2(Double(i) * 40, 0))
            b.tracker.onLocation?(CLLocation(coordinate: c.cl, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                             course: 90, speed: 1.3, timestamp: .now.addingTimeInterval(Double(i) * 30)))
        }
        b.endWalk()
        await b.waitForHistory()
        #expect(b.cities.first { $0.id == gone.id }!.lastChanged > before)
        await syncB.sync()
        #expect(b.cities.map(\.id) == [keep.id])
        #expect(await server.places.keys.sorted() == [keep.id.uuidString])
        #expect(syncB.waiting == 0)
        // A phone that never had it doesn't add it by itself either.
        let fresh = Store(root: root())
        defer { fresh.wipe() }
        let c = AppModel(store: fresh, servicesEnabled: false, alwaysOn: false)
        await SyncEngine(model: c, store: fresh, isSignedIn: { true }, makeClient: { client }).sync()
        #expect(c.cities.map(\.id) == [keep.id])
        #expect(c.autoPlaces.isDeclined(PlaceResult(id: 1, name: "Gone", detail: "", kind: "suburb",
                                                     boundary: gone.boundary, area: 0, osmId: 4242)))

        // Added again on B later: a new copy of the same suburb, which A picks up.
        var again = gone
        again.createdAt = .now.addingTimeInterval(1)
        again.updatedAt = nil
        b.add(again, selecting: false)
        await syncB.sync()
        await syncA.sync()
        #expect(Set(a.cities.map(\.id)) == [gone.id, keep.id])
        #expect(Set(b.cities.map(\.id)) == [gone.id, keep.id])
    }

    @Test func oneBadDownloadDoesNotHoldBackTheRest() async throws {
        let store = Store(root: root())
        defer { store.wipe() }
        let place = city()
        let walks = (0..<3).map { walk($0, in: place) }
        let server = SafetyServer()
        await server.seed(place)
        for walk in walks { await server.seed(walk) }
        await server.fail(walks[0].id)
        await server.garble(walks[1].id)
        let client = client(server)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        let engine = SyncEngine(model: model, store: store, isSignedIn: { true }, makeClient: { client })
        await engine.sync()
        guard case .failed = engine.status else { Issue.record("Expected the failed download to show"); return }
        #expect(model.cities.map(\.id) == [place.id])
        #expect(model.walks.map(\.id) == [walks[2].id])
        #expect(store.loadSyncState().uploadedWalks == [walks[2].id])

        // The failed one comes next time; the unreadable one is skipped without failing the sync.
        await server.fail(nil)
        await engine.sync()
        #expect(engine.status == .idle)
        #expect(Set(model.walks.map(\.id)) == [walks[0].id, walks[2].id])
    }

    @Test func placesOnlyAddThemselvesOnceEveryPlaceHasComeDown() async throws {
        let store = Store(root: root())
        defer { store.wipe() }
        let place = city()
        let server = SafetyServer()
        await server.seed(place)
        await server.fail(place.id)
        let client = client(server)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        await model.waitForHistory()
        let engine = SyncEngine(model: model, store: store, isSignedIn: { true }, makeClient: { client })
        await engine.sync()
        // The place didn't download, so one adding itself could be a second copy of it.
        #expect(!model.accountPulled)
        await server.fail(nil)
        await engine.sync()
        #expect(model.cities.map(\.id) == [place.id])
        #expect(model.accountPulled)

        // One that won't read on this version keeps them waiting too.
        let otherStore = Store(root: root())
        defer { otherStore.wipe() }
        let other = SafetyServer()
        await other.seed(place)
        await other.garble(place.id)
        let otherClient = self.client(other)
        let fresh = AppModel(store: otherStore, servicesEnabled: false, alwaysOn: false)
        await fresh.waitForHistory()
        let otherEngine = SyncEngine(model: fresh, store: otherStore, isSignedIn: { true }, makeClient: { otherClient })
        await otherEngine.sync()
        #expect(otherEngine.status == .idle)
        #expect(fresh.cities.isEmpty)
        #expect(!fresh.accountPulled)
    }

    @Test func aWalkCreditedWhileItsGoingUpIsSentAgain() async throws {
        let store = Store(root: root())
        defer { store.wipe() }
        let place = city()
        store.save([place])
        let walk = walk(0, in: place)
        store.save(walk)
        let server = SafetyServer()
        let client = client(server)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        await model.waitForHistory()
        let engine = SyncEngine(model: model, store: store, isSignedIn: { true }, makeClient: { client })
        // A place adds itself and credits the walk just as the older copy is going up.
        await server.duringNextSaveWalk { await MainActor.run { model.walksChanged?([walk.id]) } }
        await engine.sync()
        #expect(!store.loadSyncState().uploadedWalks.contains(walk.id))
        await engine.sync()
        #expect(await server.calls.filter { $0 == "sync:saveWalk" }.count == 2)
        #expect(store.loadSyncState().uploadedWalks.contains(walk.id))
    }

    @Test func signingOutDuringAPullLeavesNothingBehind() async throws {
        let store = Store(root: root())
        defer { store.wipe() }
        let place = city()
        let server = SafetyServer()
        await server.seed(place)
        for n in 0..<3 { await server.seed(walk(n, in: place)) }
        await server.pauseDownloads()
        let client = client(server)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        var signedIn = true
        let engine = SyncEngine(model: model, store: store, isSignedIn: { signedIn }, makeClient: { client })
        let syncing = Task { await engine.sync() }
        await server.waitForDownload()
        let wiping = Task { await engine.wipe() }
        await server.resumeDownloads()
        await wiping.value
        signedIn = false
        await syncing.value
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.cities.isEmpty)
        #expect(model.walks.isEmpty)
        #expect(store.loadCities().isEmpty)
        #expect(store.loadWalks().isEmpty)
        #expect(store.loadSyncState().uploadedPlaces.isEmpty)
        #expect(engine.status == .idle)
    }

    @Test func aWalkThatChangesWhileAnEarlierOneGoesUpIsSentAsItIsNow() async throws {
        let store = Store(root: root())
        defer { store.wipe() }
        let place = city()
        store.save([place])
        let older = walk(1, in: place)
        var newer = walk(0, in: place)
        newer.stepsPending = true
        store.save(older)
        store.save(newer)
        // The model reads Count steps from UserDefaults, which other suites switch off: set
        // right before it's made and put back straight after, with no await between.
        let steps = SealedWalkTests.HeldSteps()
        let server = SafetyServer()
        let client = client(server)
        let prior = UserDefaults.standard.object(forKey: "countSteps")
        UserDefaults.standard.set(true, forKey: "countSteps")
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false, stepQuery: steps.count)
        UserDefaults.standard.set(prior, forKey: "countSteps")
        await model.waitForHistory()
        await steps.waitForQuestion()
        let engine = SyncEngine(model: model, store: store, isSignedIn: { true }, makeClient: { client })
        // The motion chip answers for the newer walk while the older one is going up.
        await server.duringNextSaveWalk {
            await MainActor.run { steps.reply(4321) }
            for _ in 0..<1000 {
                if await MainActor.run(body: { model.walks.first { $0.id == newer.id }?.steps != nil }) { break }
                await Task.yield()
            }
        }
        await engine.sync()
        await engine.sync()
        #expect(await server.walkSteps[newer.id.uuidString] == 4321, "a walk that changed while an earlier one went up was sent as its older copy")
        #expect(try await server.uploadedWalk(newer.id)?.steps == 4321)
    }

    @Test func aPlaceDeletedWhileItsNewerCopyDownloadsStaysDeleted() async throws {
        let store = Store(root: root())
        defer { store.wipe() }
        let place = city()
        store.save([place])
        let server = SafetyServer()
        let client = client(server)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        let engine = SyncEngine(model: model, store: store, isSignedIn: { true }, makeClient: { client })
        await engine.sync()
        #expect(await server.places.count == 1)
        // Another phone walked there since, so the account's copy is newer and comes down.
        var newer = place
        newer.visited.formUnion(place.tiles)
        newer.updatedAt = place.lastChanged.addingTimeInterval(3600)
        await server.seed(newer)
        await server.pauseDownloads()
        let syncing = Task { await engine.sync() }
        await server.waitForDownload()
        model.deleteCity(place.id)
        await server.resumeDownloads()
        await syncing.value
        #expect(!model.cities.contains { $0.id == place.id }, "a place deleted while its newer copy was downloading came back")
        await engine.sync()
        #expect(await server.places[place.id.uuidString] == nil, "a place deleted while its newer copy was downloading went back up")
        #expect(model.cities.isEmpty)
        store.flush()
        #expect(store.loadCities().isEmpty)
    }

    @Test func someoneElseSigningInStartsFromTheirOwnAccount() async throws {
        let store = Store(root: root())
        defer { store.wipe() }
        let place = city()
        store.save([place])
        store.save(walk(0, in: place))
        let server = SafetyServer()
        let client = client(server)

        // Data from before owners were recorded belongs to whoever syncs it first.
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        let alice = SyncEngine(model: model, store: store, isSignedIn: { true }, userId: { "alice" }, makeClient: { client })
        await alice.sync()
        #expect(store.loadOwner() == "alice")
        #expect(model.cities.count == 1)

        let relaunched = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        let bobServer = SafetyServer()
        let bobClient = self.client(bobServer)
        let bob = SyncEngine(model: relaunched, store: store, isSignedIn: { true }, userId: { "bob" }, makeClient: { bobClient })
        await bob.sync()
        #expect(bob.status == .idle)
        #expect(relaunched.cities.isEmpty)
        #expect(relaunched.walks.isEmpty)
        #expect(store.loadCities().isEmpty)
        #expect(store.loadWalks().isEmpty)
        #expect(store.loadOwner() == "bob")
        #expect(!(await bobServer.calls).contains("sync:savePlace"))
        #expect(!(await bobServer.calls).contains("sync:saveWalk"))
    }

    /// A guest signing in with Apple or Google keeps everything on the phone, and it all
    /// goes up to their new account, even what the guest account already had. It works
    /// across a relaunch, so it doesn't matter when the app's killed.
    @Test func aGuestSigningInTakesTheirWalksWithThem() async throws {
        let store = Store(root: root())
        defer { store.wipe() }
        let place = city()
        store.save([place])
        store.save(walk(0, in: place))
        let guestServer = SafetyServer()
        let guestClient = client(guestServer)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        let engine = SyncEngine(model: model, store: store, isSignedIn: { true }, userId: { "guest" }, isGuest: { true },
                                makeClient: { guestClient })
        await engine.sync()
        #expect(store.loadOwner() == "guest")
        #expect(store.loadOwnerIsGuest())
        #expect(await guestServer.calls.filter { $0 == "sync:saveWalk" }.count == 1)

        // Signed in with Apple, then the app's relaunched before anything synced.
        let relaunched = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        let aliceServer = SafetyServer()
        let aliceClient = client(aliceServer)
        let alice = SyncEngine(model: relaunched, store: store, isSignedIn: { true }, userId: { "alice" }, isGuest: { false },
                               makeClient: { aliceClient })
        await alice.sync()
        #expect(alice.status == .idle)
        #expect(store.loadOwner() == "alice")
        #expect(!store.loadOwnerIsGuest())
        #expect(relaunched.cities.count == 1)
        #expect(relaunched.walks.count == 1)
        #expect(await aliceServer.places.count == 1)
        #expect(await aliceServer.calls.filter { $0 == "sync:saveWalk" }.count == 1)

        // Alice's data is hers now: someone else signing in starts from scratch, as before.
        let bobServer = SafetyServer()
        let bobClient = client(bobServer)
        let bob = SyncEngine(model: relaunched, store: store, isSignedIn: { true }, userId: { "bob" }, makeClient: { bobClient })
        await bob.sync()
        #expect(relaunched.cities.isEmpty)
        #expect(relaunched.walks.isEmpty)
    }

    /// A phone that adds a suburb before it's heard the account has it can't bring it back
    /// when another phone deletes that copy meanwhile: it joins the generation it knew of.
    @Test func aPlaceAddedBeforeHearingOfItStaysDeletedWhenDeletedElsewhere() async throws {
        let server = SafetyServer()
        let client = client(server)
        let place = city()
        let phones = (0..<2).map { _ in Store(root: root()) }
        defer { for store in phones { store.wipe() } }
        // A has synced, before the account had the suburb.
        let a = AppModel(store: phones[0], servicesEnabled: false, alwaysOn: false)
        await a.waitForHistory()
        let syncA = SyncEngine(model: a, store: phones[0], isSignedIn: { true }, makeClient: { client })
        await syncA.sync()
        phones[1].save([place])
        let b = AppModel(store: phones[1], servicesEnabled: false, alwaysOn: false)
        await b.waitForHistory()
        let syncB = SyncEngine(model: b, store: phones[1], isSignedIn: { true }, makeClient: { client })
        await syncB.sync()

        // A adds the same suburb before it syncs again, then B deletes it.
        var copy = place
        copy.updatedAt = nil
        a.add(copy, selecting: false)
        #expect(a.cities.map(\.id) == [place.id])
        b.deleteCity(place.id)
        await syncB.sync()
        await syncA.sync()
        #expect(syncA.status == .idle)
        #expect(await server.places.isEmpty, "A's copy brought back a place deleted on B")
        #expect(a.cities.isEmpty)
        #expect(syncA.waiting == 0)

        // Added again on A now it knows: that one's new.
        a.add(copy, selecting: false)
        await syncA.sync()
        #expect(await server.places.keys.sorted() == [place.id.uuidString])
    }

    /// Deleting, adding and deleting a place again offline is still the one delete of the
    /// copy this phone had: it can't take the same suburb added again on another phone.
    @Test func deletingTwiceOfflineOnlyTakesTheCopyThisPhoneHad() async throws {
        let server = SafetyServer()
        let client = client(server)
        let place = city()
        let phones = (0..<2).map { _ in Store(root: root()) }
        defer { for store in phones { store.wipe() } }
        phones[0].save([place])
        let a = AppModel(store: phones[0], servicesEnabled: false, alwaysOn: false)
        await a.waitForHistory()
        let syncA = SyncEngine(model: a, store: phones[0], isSignedIn: { true }, makeClient: { client })
        await syncA.sync()
        let b = AppModel(store: phones[1], servicesEnabled: false, alwaysOn: false)
        await b.waitForHistory()
        let syncB = SyncEngine(model: b, store: phones[1], isSignedIn: { true }, makeClient: { client })
        await syncB.sync()

        // B deletes it and adds it again.
        var copy = place
        copy.updatedAt = nil
        b.deleteCity(place.id)
        await syncB.sync()
        b.add(copy, selecting: false)
        await syncB.sync()
        #expect(await server.places.keys.sorted() == [place.id.uuidString])

        // A, offline all along, deletes it, adds it and deletes it again.
        a.deleteCity(place.id)
        a.add(copy, selecting: false)
        a.deleteCity(place.id)
        await syncA.sync()
        #expect(await server.places.keys.sorted() == [place.id.uuidString], "A's deletes took B's re-add")
        #expect(a.cities.map(\.id) == [place.id])
    }

    /// The app stopping after a delete was queued but before the places file was saved
    /// without it brings the place back on this phone. It's still deleted, not added again.
    @Test func aDeleteCutShortByTheAppStoppingStaysADelete() async throws {
        let server = SafetyServer()
        let client = client(server)
        let place = city()
        let store = Store(root: root())
        defer { store.wipe() }
        store.save([place])
        let a = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        await a.waitForHistory()
        await SyncEngine(model: a, store: store, isSignedIn: { true }, makeClient: { client }).sync()
        #expect(await server.places.count == 1)
        // As the delete leaves it if the app stops at once: queued, but the place still saved.
        var state = store.loadSyncState()
        state.deletedPlaces = [place.id]
        state.deletedPlaceGenerations = [place.id: 0]
        store.save(syncState: state)

        let relaunched = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        await relaunched.waitForHistory()
        #expect(relaunched.cities.map(\.id) == [place.id])
        let sync = SyncEngine(model: relaunched, store: store, isSignedIn: { true }, makeClient: { client })
        await sync.sync()
        #expect(await server.places.isEmpty)
        #expect(relaunched.cities.isEmpty)
        #expect(sync.waiting == 0)
    }

    /// Places added and deleted on a phone before it ever signed in were only ever on that
    /// phone: signing in doesn't delete the account's copy of the same suburb.
    @Test func aDeleteFromBeforeSigningInLeavesTheAccountAlone() async throws {
        let server = SafetyServer()
        let shared = client(server)
        let place = city()
        let phones = (0..<2).map { _ in Store(root: root()) }
        defer { for store in phones { store.wipe() } }
        phones[0].save([place])
        let a = AppModel(store: phones[0], servicesEnabled: false, alwaysOn: false)
        await a.waitForHistory()
        await SyncEngine(model: a, store: phones[0], isSignedIn: { true }, userId: { "alice" }, makeClient: { shared }).sync()

        // A new phone, not signed in yet: the same suburb added and deleted there.
        let b = AppModel(store: phones[1], servicesEnabled: false, alwaysOn: false)
        await b.waitForHistory()
        var signedIn = false
        let syncB = SyncEngine(model: b, store: phones[1], isSignedIn: { signedIn }, userId: { signedIn ? "alice" : nil },
                               makeClient: { shared })
        var copy = place
        copy.updatedAt = nil
        b.add(copy, selecting: false)
        b.deleteCity(place.id)
        signedIn = true
        await syncB.sync()
        #expect(await server.places.keys.sorted() == [place.id.uuidString])
        #expect(b.cities.map(\.id) == [place.id])
    }

    /// A guest's place goes up to the account they sign in to, even when that account
    /// deleted the same suburb after the guest added it: it holds outings nothing else does.
    @Test func aGuestKeepsAPlaceTheirAccountDeletedEarlier() async throws {
        let server = SafetyServer()
        let shared = client(server)
        let place = city()
        let phones = (0..<2).map { _ in Store(root: root()) }
        defer { for store in phones { store.wipe() } }
        phones[1].save([place])

        // Alice had the same suburb on her own phone, and deleted it.
        var hers = place
        hers.createdAt = place.createdAt.addingTimeInterval(-60)
        phones[0].save([hers])
        let a = AppModel(store: phones[0], servicesEnabled: false, alwaysOn: false)
        await a.waitForHistory()
        let syncA = SyncEngine(model: a, store: phones[0], isSignedIn: { true }, userId: { "alice" }, makeClient: { shared })
        await syncA.sync()
        a.deleteCities(at: IndexSet(integer: 0))
        await syncA.sync()
        #expect(await server.places.isEmpty)

        // The guest, who added it before that delete, signs in as Alice.
        let guest = AppModel(store: phones[1], servicesEnabled: false, alwaysOn: false)
        await guest.waitForHistory()
        let guestClient = client(SafetyServer())
        await SyncEngine(model: guest, store: phones[1], isSignedIn: { true }, userId: { "guest" }, isGuest: { true },
                         makeClient: { guestClient }).sync()
        _ = client(server)  // Requests go to Alice's account again.
        let syncG = SyncEngine(model: guest, store: phones[1], isSignedIn: { true }, userId: { "alice" }, isGuest: { false },
                               makeClient: { shared })
        await syncG.sync()
        #expect(guest.cities.map(\.id) == [place.id])
        #expect(await server.places.keys.sorted() == [place.id.uuidString])
        await syncA.sync()
        #expect(a.cities.map(\.id) == [place.id])
    }

    /// A sync for one account that's paused mid-download stops when someone else signs in
    /// (a new guest after a session ran out), so the old account's walks never land in theirs.
    @Test func aSyncStopsWhenSomeoneElseSignsInPartWay() async throws {
        let store = Store(root: root())
        defer { store.wipe() }
        let place = city()
        let server = SafetyServer()
        await server.seed(place)
        for n in 0..<3 { await server.seed(walk(n, in: place)) }
        await server.pauseDownloads()
        let client = client(server)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        var user = "alice"
        let engine = SyncEngine(model: model, store: store, isSignedIn: { true }, userId: { user }, makeClient: { client })
        let syncing = Task { await engine.sync() }
        await server.waitForDownload()
        user = "guest"
        await server.resumeDownloads()
        await syncing.value
        #expect(model.cities.isEmpty)
        #expect(model.walks.isEmpty)
        #expect(store.loadCities().isEmpty)
    }

    /// Right after a guest signs in with Apple or Google their new account has nothing in
    /// it, so while the first sync to it runs, Sign out mustn't say everything's saved.
    @Test func rightAfterAGuestSignsInEverythingIsWaitingToGoUp() async throws {
        let store = Store(root: root())
        defer { store.wipe() }
        let place = city()
        store.save([place])
        store.save(walk(0, in: place))
        let server = SafetyServer()
        let client = client(server)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        var user = "guest", guest = true
        let engine = SyncEngine(model: model, store: store, isSignedIn: { true }, userId: { user }, isGuest: { guest },
                                makeClient: { client })
        await engine.sync()
        #expect(engine.waiting == 0)
        user = "alice"; guest = false
        // Settings schedules a sync a moment after signing in. Until then the data is still
        // filed under the guest.
        let seen = Seen()
        await server.duringNextSaveWalk { await MainActor.run { seen.waiting = engine.waiting } }
        engine.schedule()
        #expect(engine.waiting > 0)
        await engine.waitForScheduledSync()
        #expect((seen.waiting ?? 0) > 0)
        #expect(engine.waiting == 0)
    }

    /// The guest's copy on the server stays until everything has gone up to the new account.
    @Test func aGuestAccountStaysUntilItsWalksHaveGoneUpToTheNewOne() async throws {
        let store = Store(root: root())
        defer { store.wipe() }
        let place = city()
        store.save([place])
        store.save(walk(0, in: place))
        let server = SafetyServer()
        let client = client(server)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        var user = "guest", guest = true
        var claims: [Bool] = []
        let engine = SyncEngine(model: model, store: store, isSignedIn: { true }, userId: { user }, isGuest: { guest },
                                makeClient: { client }, guestClaimed: { claims.append($0) })
        await engine.sync()
        user = "alice"; guest = false
        await server.failNextPush(.save)
        await engine.sync()
        guard case .failed = engine.status else { Issue.record("Expected the failed upload to show"); return }
        #expect(claims.isEmpty)
        await engine.sync()
        #expect(engine.status == .idle)
        #expect(claims == [true])
    }

    /// A guest's claim still waiting on its first upload belongs to that account: someone
    /// else taking over the phone (after that session ran out, say) doesn't send it.
    @Test func someoneElseTakingOverDropsAGuestClaimStillWaiting() async throws {
        let store = Store(root: root())
        defer { store.wipe() }
        let place = city()
        store.save([place])
        store.save(walk(0, in: place))
        let server = SafetyServer()
        let client = client(server)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        var user = "guest", guest = true
        var claims: [Bool] = []
        let engine = SyncEngine(model: model, store: store, isSignedIn: { true }, userId: { user }, isGuest: { guest },
                                makeClient: { client }, guestClaimed: { claims.append($0) })
        await engine.sync()
        user = "alice"; guest = false
        await server.failNextPush(.save)
        await engine.sync()
        user = "bob"
        await engine.sync()
        #expect(engine.status == .idle)
        #expect(claims.isEmpty)
    }

    /// After a reinstall the phone starts as its guest with nothing on it, and pulls the
    /// guest's walks down. Signing in with Apple partway through mustn't delete the guest
    /// account, or the walks that hadn't come down yet go with it.
    @Test func aGuestWhoseWalksHaventAllComeDownIsKeptWhenTheySignIn() async throws {
        let store = Store(root: root())
        defer { store.wipe() }
        let place = city()
        let server = SafetyServer()
        await server.seed(place)
        for n in 0..<3 { await server.seed(walk(n, in: place)) }
        await server.pauseDownloads()
        let client = client(server)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        var user = "guest", guest = true
        var claims: [Bool] = []
        let engine = SyncEngine(model: model, store: store, isSignedIn: { true }, userId: { user }, isGuest: { guest },
                                makeClient: { client }, guestClaimed: { claims.append($0) })
        let pulling = Task { await engine.sync() }
        await server.waitForDownload()
        user = "alice"; guest = false
        await server.resumeDownloads()
        await pulling.value
        await engine.sync()
        #expect(store.loadOwner() == "alice")
        #expect(claims == [false])
    }

    /// A walk in the guest's account that won't read on this phone is still in the account,
    /// so the guest account isn't deleted with it.
    @Test func aGuestWithAWalkThatWontReadHereIsKeptWhenTheySignIn() async throws {
        let store = Store(root: root())
        defer { store.wipe() }
        let place = city()
        let walks = (0..<2).map { walk($0, in: place) }
        let server = SafetyServer()
        await server.seed(place)
        for walk in walks { await server.seed(walk) }
        await server.garble(walks[0].id)
        let client = client(server)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        var user = "guest", guest = true
        var claims: [Bool] = []
        let engine = SyncEngine(model: model, store: store, isSignedIn: { true }, userId: { user }, isGuest: { guest },
                                makeClient: { client }, guestClaimed: { claims.append($0) })
        await engine.sync()
        #expect(engine.status == .idle)
        #expect(model.walks.map(\.id) == [walks[1].id])
        user = "alice"; guest = false
        await engine.sync()
        #expect(claims == [false])
    }

    /// The usual way: everything the guest's account has is on the phone, so it can go.
    @Test func aGuestWhoseWalksAreAllHereCanGoWhenTheySignIn() async throws {
        let store = Store(root: root())
        defer { store.wipe() }
        let place = city()
        store.save([place])
        store.save(walk(0, in: place))
        let server = SafetyServer()
        let client = client(server)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        var user = "guest", guest = true
        var claims: [Bool] = []
        let engine = SyncEngine(model: model, store: store, isSignedIn: { true }, userId: { user }, isGuest: { guest },
                                makeClient: { client }, guestClaimed: { claims.append($0) })
        await engine.sync()
        #expect(claims.isEmpty)
        user = "alice"; guest = false
        await engine.sync()
        #expect(claims == [true])
        await engine.sync()
        #expect(claims == [true])
    }

    /// A pull saves another phone's walks before replaying them into places, which takes a
    /// while on a new phone. They're the account's own copies, so they're down as sent
    /// before then: the app stopping there never sends this phone's copy back over the account's.
    @Test func walksAPullSavesAreAlreadyDownAsSent() async throws {
        let root = root()
        let store = Store(root: root)
        defer { store.wipe() }
        let place = city()
        let other = walk(0, in: place)
        let server = SafetyServer()
        await server.seed(place)
        await server.seed(other)
        let client = client(server)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        let engine = SyncEngine(model: model, store: store, isSignedIn: { true }, makeClient: { client })
        let file = root.appending(path: "walks/\(other.id.uuidString).json")
        let seen = Seen()
        Store.walkWriteObserver.set { url in
            guard url == file, seen.sent == nil else { return }
            seen.sent = Store(root: root).loadSyncState().uploadedWalks.contains(other.id)
        }
        defer { Store.walkWriteObserver.set(nil) }
        await engine.sync()
        #expect(seen.sent == true)
        #expect(!(await server.calls).contains("sync:saveWalk"))
    }

    /// owner.json from before guests was just the user id, and still reads as a real account.
    @Test func anOldOwnerFileStillReads() throws {
        let root = root()
        let store = Store(root: root)
        defer { store.wipe() }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode("alice").write(to: root.appending(path: "owner.json"))
        #expect(store.loadOwner() == "alice")
        #expect(!store.loadOwnerIsGuest())
        store.save(owner: "guest", guest: true)
        #expect(store.loadOwner() == "guest")
        #expect(store.loadOwnerIsGuest())
    }
}

actor SafetyServer {
    private(set) var calls: [String] = []
    private(set) var places: [String: (updatedAt: Double, file: String)] = [:]
    private var placeGeneration: [String: Int] = [:]
    private(set) var walks: [String: String] = [:]
    /// The step count on each walk's row, as the real server keeps it.
    private(set) var walkSteps: [String: Double] = [:]
    func setSteps(_ id: UUID, _ steps: Double) { walkSteps[id.uuidString] = steps }
    private(set) var deleted: [String] = []
    /// The newest generation of each place deleted on purpose, as the deletedPlaces table keeps it.
    private(set) var deadGeneration: [String: Int] = [:]
    private var files: [String: Data] = [:]
    enum PushFault: String, CaseIterable, Sendable { case upload, save, acknowledgement }
    private var pushFault: PushFault?
    func failNextPush(_ phase: PushFault) { pushFault = phase }
    func uploadedWalk(_ id: UUID) throws -> Walk? {
        try walks[id.uuidString].flatMap { file in
            try files[file].map { try JSONDecoder().decode(Walk.self, from: $0) }
        }
    }
    private var failing: String?
    private var garbled: Set<String> = []
    private var paused = false
    private var downloadStarted = false
    private var downloadWaiter: CheckedContinuation<Void, Never>?
    private var resumers: [CheckedContinuation<Void, Never>] = []

    func seed(_ city: City) {
        files[city.id.uuidString] = try! JSONEncoder().encode(city)
        places[city.id.uuidString] = (city.lastChanged.ms, city.id.uuidString)
    }

    func seed(_ walk: Walk) {
        files[walk.id.uuidString] = try! JSONEncoder().encode(walk)
        walks[walk.id.uuidString] = walk.id.uuidString
    }

    /// Runs once, while the next walk is being saved to the account.
    private var duringSaveWalk: (@Sendable () async -> Void)?
    func duringNextSaveWalk(_ hook: @escaping @Sendable () async -> Void) { duringSaveWalk = hook }

    func fail(_ id: UUID?) { failing = id?.uuidString }
    func garble(_ id: UUID) { garbled.insert(id.uuidString) }
    func pauseDownloads() { paused = true }
    func waitForDownload() async {
        if !downloadStarted { await withCheckedContinuation { downloadWaiter = $0 } }
    }
    func resumeDownloads() {
        paused = false
        for resumer in resumers { resumer.resume() }
        resumers = []
    }

    func respond(_ request: URLRequest) async throws -> (Int, Data) {
        let url = request.url!
        let body = Self.body(request)
        if url.host == "files.walkies.test" {
            downloadStarted = true
            downloadWaiter?.resume()
            downloadWaiter = nil
            if paused { await withCheckedContinuation { resumers.append($0) } }
            let file = url.lastPathComponent
            if file == failing { return (500, Data()) }
            if garbled.contains(file) { return (200, Data("{\"nope\":".utf8)) }
            return (200, files[file]!)
        }
        if url.path == "/upload" {
            if pushFault == .upload { pushFault = nil; return (503, Data()) }
            let id = UUID().uuidString
            files[id] = body
            return (200, Data(#"{"storageId":"\#(id)"}"#.utf8))
        }
        let call = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        let path = call["path"] as! String
        let args = call["args"] as! [String: Any]
        calls.append(path)
        if path == "sync:saveWalk", pushFault == .save { pushFault = nil; return (503, Data()) }
        var value: Any = NSNull()
        switch path {
        case "teams:myTeams": value = [] as [String]
        case "sync:generateUploadUrl": value = "https://sync.walkies.test/upload"
        case "sync:savePlace":
            let id = args["clientId"] as! String
            // As sync:savePlace: a new copy joins the live generation or starts the next one;
            // one of a deleted generation stays deleted.
            let dead = deadGeneration[id] ?? -1, live = placeGeneration[id] ?? 0
            let adopt = args["adopt"] as? Bool == true
            let first = (args["after"] as? Int).map { $0 + 1 } ?? dead + 1
            let generation = adopt ? max(places[id] == nil ? 0 : live, first) : (args["generation"] as? Int ?? 0)
            if adopt && first <= dead || generation <= dead || (places[id] != nil && generation < live) { break }
            if adopt { value = generation }
            if let have = places[id], generation == live, (args["updatedAt"] as! Double) <= have.updatedAt { break }
            placeGeneration[id] = generation
            places[id] = (args["updatedAt"] as! Double, args["file"] as! String)
        case "sync:saveWalk":
            walks[args["clientId"] as! String] = args["file"] as? String
            walkSteps[args["clientId"] as! String] = args["steps"] as? Double
            if pushFault == .acknowledgement { pushFault = nil; return (503, Data()) }
            if let hook = duringSaveWalk {
                duringSaveWalk = nil
                await hook()
            }
        case "sync:deletePlace":
            let id = args["clientId"] as! String
            deleted.append(id)
            let generation = args["generation"] as? Int ?? (places[id] == nil ? deadGeneration[id] ?? 0 : placeGeneration[id] ?? 0)
            deadGeneration[id] = max(deadGeneration[id] ?? -1, generation)
            value = generation
            if places[id] != nil, (placeGeneration[id] ?? 0) <= generation { places[id] = nil }
        case "sync:snapshot":
            value = [
                "places": places.map { ["clientId": $0.key, "updatedAt": $0.value.updatedAt, "url": "https://files.walkies.test/\($0.value.file)",
                                        "generation": placeGeneration[$0.key] ?? 0] },
                "walks": walks.map { walk in
                    var row: [String: Any] = ["clientId": walk.key, "url": args["walkUrls"] as? Bool == false ? NSNull() : "https://files.walkies.test/\(walk.value)"]
                    if let steps = walkSteps[walk.key] { row["steps"] = steps }
                    return row
                },
                "secrets": [] as [String],
                "deletedPlaces": deadGeneration.map { ["clientId": $0.key, "generation": $0.value] },
            ] as [String: Any]
        case "sync:walkUrls":
            value = (args["clientIds"] as! [String]).compactMap { id in
                walks[id].map { ["clientId": id, "url": "https://files.walkies.test/\($0)"] }
            }
        default: break
        }
        return (200, try JSONSerialization.data(withJSONObject: ["status": "success", "value": value]))
    }

    private static func body(_ request: URLRequest) -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(contentsOf: buffer.prefix(n))
        }
        return data
    }
}

private nonisolated final class SafetyProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var server: SafetyServer?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let server = Self.server!
        Task { @Sendable [self] in
            do {
                let (status, data) = try await server.respond(request)
                client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch { client?.urlProtocol(self, didFailWithError: error) }
        }
    }
    override func stopLoading() {}
}

/// What a test saw part way through a sync.
private nonisolated final class Seen: @unchecked Sendable {
    var waiting: Int?
    var sent: Bool?
}
