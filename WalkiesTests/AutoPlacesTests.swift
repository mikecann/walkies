import CoreLocation
import Foundation
import simd
import Testing
@testable import Walkies

/// Places that add themselves (issue #2): what to look up or add for some spots, the
/// boundary rule, and the model adding them where you are and where you've walked.
/// AutoPlacesTest.kt checks the same on Android.
@MainActor
@Suite(.serialized)
struct AutoPlacesTests {
    let grid = HexGrid.world
    let origin = Coordinate(lat: -33.65, lon: 115.35)

    /// A square suburb `half` metres either side of `x` metres east of `origin`.
    func place(_ name: String, osmId: Int, x: Double, half: Double = 1000) -> PlaceResult {
        let centre = grid.projection.project(origin) + SIMD2(x, 0)
        let ring = [SIMD2(-half, -half), SIMD2(half, -half), SIMD2(half, half), SIMD2(-half, half), SIMD2(-half, -half)]
            .map { grid.projection.unproject(centre + $0) }
        return PlaceResult(id: osmId, name: name, detail: "Tests", kind: "suburb",
                           boundary: Boundary(polygons: [GeoPolygon(outer: ring, holes: [])]), area: 4 * half * half, osmId: osmId)
    }

    func spot(x: Double, y: Double = 0) -> Coordinate {
        grid.projection.unproject(grid.projection.project(origin) + SIMD2(x, y))
    }

    func here(x: Double, y: Double = 0, accuracy: Double = 5) -> AutoPlaces.Spot {
        AutoPlaces.Spot(point: spot(x: x, y: y), accuracy: accuracy)
    }

    /// Samples every 10 m from one spot to another, as CoverageTracer gives them.
    func track(_ from: (x: Double, y: Double), _ to: (x: Double, y: Double)) -> [Coordinate] {
        let a = SIMD2(from.x, from.y), b = SIMD2(to.x, to.y)
        let n = max(1, Int((simd_distance(a, b) / 10).rounded(.up)))
        return (0...n).map { i in
            let p = a + (b - a) * Double(i) / Double(n)
            return spot(x: p.x, y: p.y)
        }
    }

    func shape(_ place: PlaceResult) -> BoundaryShape { BoundaryShape(place.boundary, projection: grid.projection) }

    func store() -> Store {
        let base = ProcessInfo.processInfo.environment["WALKIES_TEST_ROOT"].map { URL(fileURLWithPath: $0) }
            ?? URL.temporaryDirectory.appending(path: "WalkiesAutoPlacesTests")
        return Store(root: base.appending(path: UUID().uuidString))
    }

    func location(_ c: Coordinate, accuracy: Double = 5, after seconds: Double = 0, speed: Double = 1) -> CLLocation {
        CLLocation(coordinate: c.cl, altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: 5,
                   course: 90, speed: speed, timestamp: Date.now.addingTimeInterval(seconds))
    }

    /// A finished walk east along the middle from `from` to `to` metres, a fix every 10 m.
    func walk(from: Double, to: Double, endedAt: Date) -> Walk {
        let start = endedAt.addingTimeInterval(-600)
        let points = stride(from: from, through: to, by: 10).enumerated().map { i, x in
            let c = spot(x: x)
            return TrackPoint(lat: c.lat, lon: c.lon, time: start.timeIntervalSince1970 + Double(i) * 8, accuracy: 5, speed: 1.25)
        }
        return Walk(startedAt: start, endedAt: endedAt, points: points, distance: to - from, newTiles: 0)
    }

    /// Stands in for OpenStreetMap: the suburb whose square holds the spot, and a count.
    final class FakeOSM {
        var suburbs: [PlaceResult] = []
        var lookups: [Coordinate] = []
        var inFlight = 0
        var mostAtOnce = 0
        var delay: Duration = .zero

        func lookUp(_ spot: Coordinate) async throws -> AutoPlaces.Lookup {
            lookups.append(spot)
            inFlight += 1
            mostAtOnce = max(mostAtOnce, inFlight)
            defer { inFlight -= 1 }
            if delay > .zero { try await Task.sleep(for: delay) }
            let p = HexGrid.world.projection.project(spot)
            return AutoPlaces.Lookup(place: suburbs.first { BoundaryShape($0.boundary, projection: HexGrid.world.projection).contains(p) })
        }
    }

    func model(_ store: Store, osm: FakeOSM) async -> AppModel {
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        await model.waitForHistory()
        model.lookUpSuburb = { try await osm.lookUp($0) }
        model.buildPlace = { place, walks in CityBuilder.build(from: place, ways: [], walks: walks) }
        // As if the app had just come to the front.
        model.foreground(true)
        return model
    }

    // MARK: What to do about a spot

    @Test func aSpotInOneOfYourPlacesNeedsNothing() {
        let home = place("Home", osmId: 1, x: 0)
        let next = AutoPlaces().next(here: here(x: 100), tracks: [], places: [shape(home)], known: [], isYours: { _ in false }, now: .now)
        #expect(next == .nothing)
    }

    @Test func aSpotInAKnownNeighbourAddsItWithoutALookup() {
        let home = place("Home", osmId: 1, x: 0)
        let next = place("Next door", osmId: 2, x: 2000)
        #expect(AutoPlaces().next(here: here(x: 2100), tracks: [], places: [shape(home)], known: [home, next],
                                  isYours: { $0.osmId == 1 }, now: .now) == .add(next))
        // A neighbour you deleted, or one that's far too big, doesn't count.
        var declined = AutoPlaces()
        declined.decline(osmId: 2)
        #expect(declined.next(here: here(x: 2100), tracks: [], places: [], known: [next], isYours: { _ in false }, now: .now) == .nothing)
        let huge = place("Shire", osmId: 3, x: 2000, half: 15_000)
        #expect(AutoPlaces().next(here: here(x: 2100), tracks: [], places: [], known: [huge], isYours: { _ in false }, now: .now)
                == .lookUp(spot(x: 2100)))
    }

    @Test func aDeletedPlaceWithoutAnOSMIdIsKnownByNameWhereItWas() {
        var old = CityBuilder.build(from: place("Abbey", osmId: 2, x: 2000), ways: [], walks: [])
        old.osmId = nil
        var auto = AutoPlaces()
        auto.decline(old)
        #expect(auto.declined.isEmpty)
        // OpenStreetMap's outline now, a little different from the one saved back then.
        let now = place("abbey", osmId: 2, x: 2100)
        #expect(auto.isDeclined(now))
        #expect(auto.next(here: here(x: 2100), tracks: [], places: [], known: [now], isYours: { _ in false }, now: .now) == .nothing)
        // Another suburb with that name somewhere else, or another suburb there, still can.
        #expect(!auto.isDeclined(place("Abbey", osmId: 3, x: 20_000)))
        #expect(!auto.isDeclined(place("Broadwater", osmId: 4, x: 2000)))
    }

    @Test func aRememberedMissIsntLookedUpAgainForAMonth() {
        var auto = AutoPlaces()
        let sea = spot(x: 5000)
        auto.looked(at: sea, found: AutoPlaces.Lookup(place: nil), isYours: { _ in false }, now: .now)
        // Anywhere in the same square, about 200 m across.
        let nearby = Coordinate(lat: sea.lat, lon: (sea.lon / AutoPlaces.cellSize).rounded(.down) * AutoPlaces.cellSize + 0.0001)
        #expect(auto.next(here: nil, tracks: [[sea, nearby]], places: [], known: [], isYours: { _ in false }, now: .now) == .nothing)
        let later = Date.now.addingTimeInterval(31 * 24 * 3600)
        #expect(auto.next(here: nil, tracks: [[sea]], places: [], known: [], isYours: { _ in false }, now: later) == .lookUp(sea))
        auto.tidy(now: later)
        #expect(auto.missedUntil.isEmpty)
    }

    @Test func aMissOnlyCoversAbout200Metres() {
        var auto = AutoPlaces()
        let sea = spot(x: 5000)
        auto.looked(at: sea, found: AutoPlaces.Lookup(place: nil), isYours: { _ in false }, now: .now)
        #expect(auto.missed(at: sea, now: .now))
        // 300 m away, in any direction, is somewhere else.
        for other in [spot(x: 5300), spot(x: 4700), spot(x: 5000, y: 300), spot(x: 5000, y: -300)] {
            #expect(!auto.missed(at: other, now: .now))
        }
        #expect(AutoPlaces.cellSize * 111_320 < 250)
    }

    @Test func onlyTheFirstSpotThatNeedsItIsLookedUp() {
        let next = AutoPlaces().next(here: nil, tracks: [[spot(x: 5000), spot(x: 9000)]], places: [], known: [], isYours: { _ in false }, now: .now)
        #expect(next == .lookUp(spot(x: 5000)))
    }

    @Test func aLookupThatFindsNoSuburbIsAMissButOneOfYoursIsnt() {
        let home = place("Home", osmId: 1, x: 0)
        let tiny = place("Tiny", osmId: 4, x: 0, half: 100)
        var auto = AutoPlaces()
        // One of yours: nothing's ruled out, so the suburb over the border still can be added.
        auto.looked(at: spot(x: 100), found: AutoPlaces.Lookup(place: home), isYours: { $0.osmId == 1 }, now: .now)
        #expect(auto.found.isEmpty)
        #expect(!auto.missed(at: spot(x: 100), now: .now))
        auto.looked(at: spot(x: 3000), found: AutoPlaces.Lookup(place: tiny), isYours: { _ in false }, now: .now)
        #expect(auto.found.isEmpty)
        #expect(auto.missed(at: spot(x: 3000), now: .now))
        let found = place("Found", osmId: 5, x: 8000)
        auto.looked(at: spot(x: 8000), found: AutoPlaces.Lookup(place: found), isYours: { _ in false }, now: .now)
        #expect(auto.found == [found])
        #expect(!auto.missed(at: spot(x: 8000), now: .now))
        // A hex already asked about this time isn't asked again.
        #expect(auto.next(here: here(x: 100), tracks: [], places: [], known: [], isYours: { _ in false },
                          asked: [grid.hex(containing: spot(x: 100))], now: .now) == .nothing)
    }

    @Test func theSmallestSuburbSizedBoundaryWins() {
        let tiny = place("Tiny", osmId: 10, x: 0, half: 100)
        let suburb = place("Suburb", osmId: 9, x: 0, half: 2000)
        let shire = place("Shire", osmId: 8, x: 0, half: 15_000)
        #expect(AutoPlaces.pick([shire, suburb, tiny], order: [10, 9, 8]) == suburb)
        #expect(AutoPlaces.pick([shire], order: [8]) == nil)
        #expect(AutoPlaces.pick([], order: []) == nil)
    }

    // MARK: Borders

    @Test func openingTheAppJustOverTheBorderFromHomeDoesNothing() {
        let home = place("Home", osmId: 1, x: 0)
        let next = place("Next door", osmId: 2, x: 2000)
        let auto = AutoPlaces()
        func decide(_ spot: AutoPlaces.Spot, known: [PlaceResult] = []) -> AutoPlaces.Next {
            auto.next(here: spot, tracks: [], places: [shape(home)], known: known, isYours: { $0.osmId == 1 }, now: .now)
        }
        // Home's edge is 1000 m east. 40 m over it is GPS wobble from home.
        #expect(decide(here(x: 1040)) == .nothing)
        #expect(decide(here(x: 1040), known: [home, next]) == .nothing)
        // Far enough over to be sure.
        #expect(decide(here(x: 1060)) == .lookUp(spot(x: 1060)))
        #expect(decide(here(x: 1060), known: [home, next]) == .add(next))
        // A vaguer fix needs to be further over.
        #expect(decide(here(x: 1060, accuracy: 80)) == .nothing)
        #expect(decide(here(x: 1100, accuracy: 80)) == .lookUp(spot(x: 1100)))
    }

    @Test func walkingAlongABorderStreetAddsNothing() {
        let home = place("Home", osmId: 1, x: 0)
        let next = place("Next door", osmId: 2, x: 2000)
        let other = place("Other", osmId: 3, x: 4000)
        // Up the street on home's border, the GPS wobbling 20 m either side of it.
        var wobble: [Coordinate] = []
        for (i, y) in stride(from: -800.0, through: 800, by: 10).enumerated() {
            wobble.append(spot(x: 1000 + (i % 2 == 0 ? 20 : -20), y: y))
        }
        let auto = AutoPlaces()
        #expect(auto.next(here: nil, tracks: [wobble], places: [shape(home)], known: [], isYours: { $0.osmId == 1 }, now: .now) == .nothing)
        #expect(auto.next(here: nil, tracks: [wobble], places: [shape(home)], known: [home, next], isYours: { $0.osmId == 1 }, now: .now) == .nothing)
        // The same along a border between two suburbs that aren't yours.
        let between = wobble.map { spot(x: grid.projection.project($0).x - grid.projection.project(origin).x + 2000,
                                         y: grid.projection.project($0).y - grid.projection.project(origin).y) }
        #expect(auto.next(here: nil, tracks: [between], places: [shape(home)], known: [next, other], isYours: { $0.osmId == 1 }, now: .now) == .nothing)
        // A stray fix well in, but only one, doesn't count either.
        var stray = wobble
        stray.insert(spot(x: 1080, y: 0), at: 80)
        #expect(auto.next(here: nil, tracks: [stray], places: [shape(home)], known: [home, next], isYours: { $0.osmId == 1 }, now: .now) == .nothing)
        // Turning off it and walking 100 m in does.
        let into = track((1000, 0), (1100, 0))
        #expect(auto.next(here: nil, tracks: [wobble + into], places: [shape(home)], known: [home, next], isYours: { $0.osmId == 1 }, now: .now) == .add(next))
        #expect(AutoPlaces.wentInto(shape(next), along: into))
        #expect(!AutoPlaces.wentInto(shape(next), along: track((1000, 0), (1060, 0))))
    }

    // MARK: Waiting and backing off

    @Test func aSuburbWhoseStreetsWontDownloadWaitsLongerEachTime() {
        let abbey = place("Abbey", osmId: 21, x: 2000)
        var auto = AutoPlaces()
        let start = Date.now
        var waits: [Double] = []
        for _ in 0..<12 {
            auto.failedToBuild(abbey, now: start)
            waits.append(auto.buildFailures["21"]!.retryAt.timeIntervalSince(start).rounded())
        }
        #expect(waits.prefix(4) == [300, 600, 1200, 2400])
        #expect(waits.last == AutoPlaces.buildRetryCap)
        #expect(AutoPlaces.buildRetryCap == 86_400)
        // Waiting, it's skipped and the walks wait with it; then it's tried again.
        let walk = [track((1100, 0), (2000, 0))]
        #expect(auto.next(here: here(x: 2000), tracks: walk, places: [], known: [abbey], isYours: { _ in false }, now: start) == .later)
        #expect(auto.next(here: here(x: 2000), tracks: walk, places: [], known: [abbey], isYours: { _ in false },
                          now: start.addingTimeInterval(24 * 3600 + 1)) == .add(abbey))
        // Added in the end: it starts from scratch.
        auto.added(abbey)
        #expect(auto.buildFailures.isEmpty)
    }

    @Test func aFailedLookupWaitsAndOtherSpotsCarryOn() {
        let next = place("Next door", osmId: 2, x: 2000)
        var auto = AutoPlaces()
        auto.lookUpFailed(now: .now)
        // Nothing's asked for five minutes, but a suburb whose outline is known still adds.
        #expect(auto.next(here: here(x: 9000), tracks: [], places: [], known: [], isYours: { _ in false }, now: .now) == .later)
        #expect(auto.next(here: here(x: 2000), tracks: [], places: [], known: [next], isYours: { _ in false }, now: .now) == .add(next))
        #expect(auto.next(here: here(x: 9000), tracks: [], places: [], known: [], isYours: { _ in false },
                          now: .now.addingTimeInterval(301)) == .lookUp(spot(x: 9000)))
    }

    // MARK: The fallback

    @Test func theFallbacksAnswerFollowsTheSameRule() {
        // Nominatim's reverse lookup gives one boundary, and the country it's in.
        #expect(AutoPlaces.suburbCandidates([AutoPlaces.Relation(id: 11688696, adminLevel: "9")], country: "au") == [11688696])
        // In Australia, never the council.
        #expect(AutoPlaces.suburbCandidates([AutoPlaces.Relation(id: 11688682, adminLevel: "6")], country: "au").isEmpty)
        #expect(AutoPlaces.suburbCandidates([AutoPlaces.Relation(id: 57539, adminLevel: "6")], country: "gb") == [57539])
        #expect(AutoPlaces.suburbCandidates([AutoPlaces.Relation(id: 8005, adminLevel: "11")], country: "nl").isEmpty)
        #expect(AutoPlaces.suburbCandidates([AutoPlaces.Relation(id: 8004, adminLevel: nil)], country: "gb").isEmpty)
        // Finding nothing only rules a spot out for a day, since Overpass never answered.
        var auto = AutoPlaces()
        let spot = spot(x: 5000)
        auto.looked(at: spot, found: AutoPlaces.Lookup(place: nil, fallback: true), isYours: { _ in false }, now: .now)
        #expect(auto.missed(at: spot, now: .now.addingTimeInterval(23 * 3600)))
        #expect(!auto.missed(at: spot, now: .now.addingTimeInterval(25 * 3600)))
    }

    @Test func withOverpassDownTheFallbackNeverAddsTheCouncil() async throws {
        let session = OSMStub.session { url in
            if OSMClient.overpassEndpoints.contains(url) {
                return (200, #"{"remark":"runtime error: Query timed out","elements":[]}"#)
            }
            if url.path == "/reverse" {
                return (200, #"{"osm_type":"relation","osm_id":11688682,"extratags":{"admin_level":"6"},"address":{"country_code":"au"}}"#)
            }
            return (500, "")
        }
        let found = try await OSMClient.suburb(at: Coordinate(lat: -33.635, lon: 115.385), session: session)
        // The City of Busselton is the council, not a suburb, at every zoom.
        #expect(found == AutoPlaces.Lookup(place: nil, fallback: true))
        #expect(OSMStub.asked.contains { $0.path == "/reverse" && $0.query?.contains("extratags=1") == true })
        #expect(zooms(OSMStub.asked) == AutoPlaces.fallbackZooms)
        #expect(!OSMStub.asked.contains { $0.path == "/lookup" })
    }

    @Test func aStreetsQueryThatTimedOutIsAnErrorNotAPlaceWithFewerStreets() async throws {
        // Overpass gives up partway with a 200, a remark and only some of the streets.
        let session = OSMStub.session { url in
            if OSMClient.overpassEndpoints.contains(url) {
                return (200, #"{"remark":"runtime error: Query timed out in \"query\" at line 2 after 121 seconds.","elements":[{"type":"way","id":1,"tags":{"highway":"residential"},"geometry":[{"lat":-33.64,"lon":115.38},{"lat":-33.63,"lon":115.39}]}]}"#)
            }
            return (500, "")
        }
        await #expect(throws: OSMError.self) {
            try await OSMClient.walkableWays(south: -33.64, west: 115.38, north: -33.63, east: 115.39, session: session)
        }
    }

    @Test func aStreetsQueryThatTimedOutOnOneServerIsAskedOfTheOther() async throws {
        let session = OSMStub.session { url in
            if url == OSMClient.overpassEndpoints[0] { return (200, #"{"remark":"runtime error: Query timed out","elements":[]}"#) }
            if url == OSMClient.overpassEndpoints[1] {
                return (200, #"{"elements":[{"type":"way","id":1,"tags":{"highway":"residential"},"geometry":[{"lat":-33.64,"lon":115.38},{"lat":-33.63,"lon":115.39}]},{"type":"way","id":2,"tags":{"highway":"residential"},"geometry":[{"lat":-33.64,"lon":115.39},{"lat":-33.63,"lon":115.38}]}]}"#)
            }
            return (500, "")
        }
        let ways = try await OSMClient.walkableWays(south: -33.64, west: 115.38, north: -33.63, east: 115.39, session: session)
        #expect(ways.count == 2)
        #expect(OSMStub.asked == OSMClient.overpassEndpoints)
    }

    @Test func aNeighboursQueryThatTimedOutIsAnErrorNotAnEmptyList() async throws {
        let session = OSMStub.session { url in
            if OSMClient.overpassEndpoints.contains(url) { return (200, #"{"remark":"runtime error: Query timed out","elements":[]}"#) }
            return (500, "")
        }
        await #expect(throws: OSMError.self) {
            try await OSMClient.placesNear(south: -33.7, west: 115.3, north: -33.6, east: 115.4, session: session)
        }
        // Not an empty list of neighbours, which would be kept for a month.
        #expect(!OSMStub.asked.contains { $0.path == "/lookup" })
    }

    @Test func withOverpassDownTheFallbackFindsTheLocality() async throws {
        let session = OSMStub.session { url in
            if OSMClient.overpassEndpoints.contains(url) { return (504, "") }
            if url.path == "/reverse" {
                return (200, #"{"osm_type":"relation","osm_id":11688696,"extratags":{"admin_level":"9"},"address":{"country_code":"au"}}"#)
            }
            if url.path == "/lookup" {
                return (200, #"[{"place_id":5,"osm_type":"relation","osm_id":11688696,"name":"Geographe","geojson":{"type":"Polygon","coordinates":[[[115.38,-33.64],[115.39,-33.64],[115.39,-33.63],[115.38,-33.63],[115.38,-33.64]]]}}]"#)
            }
            return (500, "")
        }
        let found = try await OSMClient.suburb(at: Coordinate(lat: -33.635, lon: 115.385), session: session)
        #expect(found.place?.osmId == 11688696)
        #expect(found.fallback)
        // The locality is as small as it gets in Australia, so no other zoom is asked.
        #expect(zooms(OSMStub.asked) == [12])
    }

    /// shared/fixtures/places/reverse-fallback.json: what Nominatim really answered at a
    /// few spots, at each zoom, and the outlines of the boundaries it gave.
    func fallbackFixture() throws -> (cases: [[String: Any]], outlines: [[String: Any]]) {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "shared/fixtures/places/reverse-fallback.json")
        let fixture = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return (try #require(fixture["cases"] as? [[String: Any]]), try #require(fixture["lookup"] as? [[String: Any]]))
    }

    func fallbackCase(_ prefix: String) throws -> [String: Any] {
        try #require(try fallbackFixture().cases.first { ($0["name"] as? String)?.hasPrefix(prefix) == true })
    }

    /// The zooms the reverse lookups asked at, in order.
    func zooms(_ asked: [URL]) -> [Int] {
        asked.filter { $0.path == "/reverse" }.compactMap { url in
            URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "zoom" }?.value.flatMap { Int($0) }
        }
    }

    /// OpenStreetMap with Overpass down, and Nominatim answering as it did at this spot.
    func overpassDown(_ test: [String: Any], outlines: [[String: Any]]) -> URLSession {
        let answers = test["reverse"] as? [String: Any] ?? [:]
        func json(_ value: Any) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: value), as: UTF8.self) }
        return OSMStub.session { url in
            if OSMClient.overpassEndpoints.contains(url) { return (504, "") }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let value = { (name: String) in query.first { $0.name == name }?.value }
            if url.path == "/reverse", let answer = value("zoom").flatMap({ answers[$0] }) { return (200, json(answer)) }
            if url.path == "/lookup", let ids = value("osm_ids")?.split(separator: ",").map(String.init) {
                return (200, json(outlines.filter { ids.contains("R\($0["osm_id"] as? Int ?? 0)") }))
            }
            return (500, "")
        }
    }

    @Test func theFallbackMatchesTheSharedFixture() async throws {
        let fixture = try fallbackFixture()
        let outlines = fixture.outlines.compactMap(OSMClient.place)
        for test in fixture.cases {
            let name = test["name"] as? String ?? "?"
            let answers = test["reverse"] as? [String: [String: Any]] ?? [:]
            var asked: [Int] = []
            let candidates = try await AutoPlaces.fallbackCandidates { zoom in
                asked.append(zoom)
                return OSMClient.reverseAnswer(try #require(answers[String(zoom)], "\(name) asked at zoom \(zoom)"))
            }
            #expect(asked == test["asked"] as? [Int], "\(name)")
            #expect(candidates == test["candidates"] as? [Int], "\(name)")
            #expect(AutoPlaces.pick(outlines, order: candidates)?.osmId == test["osmId"] as? Int, "\(name)")
        }
    }

    @Test func inEnglandTheFallbackFindsTheParishPastTheCounty() async throws {
        let fixture = try fallbackFixture()
        let porlock = try fallbackCase("Porlock")
        let session = overpassDown(porlock, outlines: fixture.outlines)
        let found = try await OSMClient.suburb(at: Coordinate(lat: 51.2092, lon: -3.5953), session: session)
        // Somerset at zoom 12 is far too big, so it asks again closer in.
        #expect(found.place?.osmId == 2676434)
        #expect(found.place?.name == "Porlock")
        #expect(found.fallback)
        #expect(zooms(OSMStub.asked) == [12, 14])
        #expect(OSMStub.asked.filter { $0.path == "/lookup" }.count == 1)
    }

    @Test func whenEveryZoomFindsNothingTheSpotIsRuledOutForADay() async throws {
        let fixture = try fallbackFixture()
        let bay = try fallbackCase("Out in Geographe Bay")
        let session = overpassDown(bay, outlines: fixture.outlines)
        let point = Coordinate(lat: -33.6, lon: 115.38)
        let found = try await OSMClient.suburb(at: point, session: session)
        // Busselton's name pin at every zoom, and never a boundary to look up.
        #expect(found == AutoPlaces.Lookup(place: nil, fallback: true))
        #expect(zooms(OSMStub.asked) == AutoPlaces.fallbackZooms)
        #expect(!OSMStub.asked.contains { $0.path == "/lookup" })
        var auto = AutoPlaces()
        auto.looked(at: point, found: found, isYours: { _ in false }, now: .now)
        #expect(auto.missed(at: point, now: .now.addingTimeInterval(23 * 3600)))
        #expect(!auto.missed(at: point, now: .now.addingTimeInterval(25 * 3600)))
    }

    @Test func oneRequestAtATimeToOpenStreetMap() async throws {
        let lane = OSMLane(spacing: .milliseconds(100))
        let counter = Counter()
        let clock = ContinuousClock()
        let start = clock.now
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<3 {
                group.addTask {
                    try await lane.run {
                        await counter.enter(at: clock.now)
                        try await Task.sleep(for: .milliseconds(20))
                        await counter.leave()
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(await counter.mostAtOnce == 1)
        let starts = await counter.starts.map { start.duration(to: $0) }.sorted()
        #expect(starts[1] - starts[0] >= .milliseconds(100))
        #expect(starts[2] - starts[1] >= .milliseconds(100))
    }

    actor Counter {
        var inFlight = 0
        var mostAtOnce = 0
        var starts: [ContinuousClock.Instant] = []
        func enter(at instant: ContinuousClock.Instant) {
            inFlight += 1
            mostAtOnce = max(mostAtOnce, inFlight)
            starts.append(instant)
        }
        func leave() { inFlight -= 1 }
    }

    // MARK: The rule both phones share

    struct RuleFixture: Decodable {
        struct Case: Decodable {
            struct Relation: Decodable {
                var id: Int
                var admin_level: String?
                var country: String?

                enum CodingKeys: String, CodingKey {
                    case id, admin_level
                    case country = "ISO3166-1"
                }
            }
            var name: String
            var relations: [Relation]
            var expected: [Int]
        }
        struct PlaceID: Decodable {
            var osmId: Int
            var id: UUID
        }
        var cases: [Case]
        var placeIds: [PlaceID]
    }

    func ruleFixture() throws -> RuleFixture {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "shared/fixtures/places/suburb-rule.json")
        return try JSONDecoder().decode(RuleFixture.self, from: Data(contentsOf: url))
    }

    @Test func theSuburbRuleMatchesTheSharedFixture() throws {
        for test in try ruleFixture().cases {
            let relations = test.relations.map { AutoPlaces.Relation(id: $0.id, adminLevel: $0.admin_level, country: $0.country) }
            #expect(AutoPlaces.suburbCandidates(relations) == test.expected, "\(test.name)")
        }
    }

    @Test func aPlaceGetsTheSameIdFromItsBoundaryOnEveryPhone() throws {
        for expected in try ruleFixture().placeIds {
            #expect(City.id(forOSM: expected.osmId) == expected.id)
        }
        let built = CityBuilder.build(from: place("Built", osmId: 123, x: 0), ways: [], walks: [])
        #expect(built.id.uuidString == "B57E647F-BA14-30F9-82D7-B1F6F899A740")
        var noRelation = place("Drawn", osmId: 0, x: 0)
        noRelation.osmId = nil
        #expect(CityBuilder.build(from: noRelation, ways: [], walks: []).id != CityBuilder.build(from: noRelation, ways: [], walks: []).id)
    }

    @Test func whatsBeenLookedUpReadsBackAndOlderFilesStillRead() throws {
        let store = store()
        defer { store.wipe() }
        var auto = AutoPlaces(walksSince: Date(timeIntervalSinceReferenceDate: 812345600))
        auto.looked(at: spot(x: 5000), found: AutoPlaces.Lookup(place: nil), isYours: { _ in false }, now: .now)
        auto.looked(at: spot(x: 2000), found: AutoPlaces.Lookup(place: place("Abbey", osmId: 21, x: 2000)), isYours: { _ in false }, now: .now)
        auto.decline(osmId: 7)
        var legacy = CityBuilder.build(from: place("Busselton", osmId: 8, x: 8000), ways: [], walks: [])
        legacy.osmId = nil
        auto.decline(legacy)
        auto.checked([walk(from: 0, to: 100, endedAt: .now)])
        auto.lookUpFailed(now: .now)
        auto.failedToBuild(place("Abbey", osmId: 21, x: 2000), now: .now)
        store.save(autoPlaces: auto)
        let read = try #require(store.loadAutoPlaces())
        #expect(read.missedUntil == auto.missedUntil)
        #expect(read.found == auto.found)
        #expect(read.declined == [7])
        #expect(read.declinedPlaces == auto.declinedPlaces)
        #expect(read.declinedPlaces.map(\.name) == ["Busselton"])
        #expect(read.walksSince == auto.walksSince)
        #expect(read.checkedWalks == auto.checkedWalks)
        #expect(read.lookUpAgainAt == auto.lookUpAgainAt)
        #expect(read.buildFailures == auto.buildFailures)
        // One from before most of this was kept.
        let old = try JSONDecoder().decode(AutoPlaces.self, from: Data(#"{"declined":[3],"found":[]}"#.utf8))
        #expect(old.declined == [3])
        #expect(old.declinedPlaces.isEmpty)
        #expect(old.walksSince == nil)
    }

    // MARK: The model

    @Test func aFreshAccountGetsTheSuburbItsIn() async throws {
        let store = store()
        defer { store.wipe() }
        let osm = FakeOSM()
        let here = place("Geographe", osmId: 11688696, x: 0)
        osm.suburbs = [here]
        let model = await model(store, osm: osm)
        var findingWhileLooking = false
        model.lookUpSuburb = { [weak model] spot in
            findingWhileLooking = model?.findingFirstPlace ?? false
            return try await osm.lookUp(spot)
        }
        // Nothing until the account's places have come down.
        model.noteWhereYouAre(location(spot(x: 100)))
        await model.waitForPlacesYouveBeen()
        #expect(osm.lookups.isEmpty)
        model.pulledAccount()
        await model.waitForPlacesYouveBeen()
        // The place chip says it's finding your suburb meanwhile.
        #expect(findingWhileLooking)
        #expect(osm.lookups == [spot(x: 100)])
        #expect(model.cities.map(\.name) == ["Geographe"])
        #expect(model.cities.first?.id == City.id(forOSM: 11688696))
        #expect(model.selectedCityID == model.cities.first?.id)
        #expect(model.flyToSelected == 1)
        #expect(model.addedPlaceNotice == nil)
        #expect(!model.findingFirstPlace)
        #expect(model.showWalkHint)
        // Saved, so the next launch doesn't ask again.
        #expect(store.loadAutoPlaces()?.found.isEmpty == true)
    }

    @Test func openingTheAppAtHomeDoesNothing() async throws {
        let store = store()
        defer { store.wipe() }
        let osm = FakeOSM()
        let home = CityBuilder.build(from: place("Home", osmId: 1, x: 0), ways: [], walks: [])
        store.save([home])
        let model = await model(store, osm: osm)
        model.pulledAccount()
        model.noteWhereYouAre(location(spot(x: 300)))
        await model.waitForPlacesYouveBeen()
        // Just over the border from home, which is GPS wobble from inside it.
        model.foreground(true)
        model.noteWhereYouAre(location(spot(x: 1040)))
        await model.waitForPlacesYouveBeen()
        // A vague fix somewhere else is passed over too.
        model.foreground(true)
        model.noteWhereYouAre(location(spot(x: 9000), accuracy: 60))
        await model.waitForPlacesYouveBeen()
        #expect(osm.lookups.isEmpty)
        #expect(model.cities.map(\.id) == [home.id])
        #expect(model.flyToSelected == 0)
        // Still waiting for a good one, which then counts.
        #expect(model.checkSpotOnNextFix)
        model.noteWhereYouAre(location(spot(x: 9000), accuracy: 20))
        await model.waitForPlacesYouveBeen()
        #expect(osm.lookups == [spot(x: 9000)])
    }

    @Test func goingToTheBackgroundStopsTheSpotCheck() async throws {
        let store = store()
        defer { store.wipe() }
        let osm = FakeOSM()
        osm.suburbs = [place("Abbey", osmId: 21, x: 0)]
        let model = await model(store, osm: osm)
        // Opened indoors with no good fix, then closed: a fix from later, in a car on
        // the way somewhere, say, doesn't count.
        model.foreground(false)
        #expect(!model.checkSpotOnNextFix)
        model.noteWhereYouAre(location(spot(x: 100)))
        model.pulledAccount()
        await model.waitForPlacesYouveBeen()
        #expect(osm.lookups.isEmpty)
        // A spot taken but not checked yet (the account hadn't come down) is dropped too.
        let otherStore = self.store()
        defer { otherStore.wipe() }
        let other = await self.model(otherStore, osm: osm)
        other.noteWhereYouAre(location(spot(x: 100)))
        other.foreground(false)
        other.pulledAccount()
        await other.waitForPlacesYouveBeen()
        #expect(osm.lookups.isEmpty)
        #expect(model.cities.isEmpty)
    }

    @Test func aFixFromACarIsPassedOver() async throws {
        let store = store()
        defer { store.wipe() }
        let osm = FakeOSM()
        osm.suburbs = [place("Abbey", osmId: 21, x: 0)]
        let model = await model(store, osm: osm)
        model.pulledAccount()
        // Faster than a walk.
        model.noteWhereYouAre(location(spot(x: 100), speed: 15))
        await model.waitForPlacesYouveBeen()
        #expect(osm.lookups.isEmpty)
        #expect(model.checkSpotOnNextFix)
        // Out of the car and on foot, with the app still open.
        model.noteWhereYouAre(location(spot(x: 100), speed: 1))
        await model.waitForPlacesYouveBeen()
        #expect(osm.lookups.count == 1)
        #expect(model.cities.map(\.name) == ["Abbey"])
    }

    @Test func signingOutInTheBackgroundDoesntArmTheSpotCheck() async throws {
        let store = store()
        defer { store.wipe() }
        let model = await model(store, osm: FakeOSM())
        model.foreground(false)
        model.wipeLocalData()
        #expect(!model.checkSpotOnNextFix)
        model.foreground(true)
        model.wipeLocalData()
        #expect(model.checkSpotOnNextFix)
    }

    @Test func aWalkAcrossTwoNewSuburbsAddsEachOnce() async throws {
        let store = store()
        defer { store.wipe() }
        let osm = FakeOSM()
        let a = place("Abbey", osmId: 21, x: 2000)
        let b = place("Broadwater", osmId: 22, x: 4000)
        osm.suburbs = [a, b]
        let home = CityBuilder.build(from: place("Home", osmId: 20, x: 0), ways: [], walks: [])
        store.save([home])
        let model = await model(store, osm: osm)
        model.checkSpotOnNextFix = false
        model.pulledAccount()
        await model.waitForPlacesYouveBeen()
        model.startWalk()
        // From home, through Abbey and into Broadwater, 50 m every 40 seconds. Clear of
        // the borders, so no spot is exactly on one.
        for (i, x) in stride(from: 505.0, through: 3605, by: 50).enumerated() {
            model.tracker.onLocation?(location(spot(x: x), after: Double(i) * 40))
        }
        model.endWalk()
        await model.waitForPlacesYouveBeen()
        #expect(model.cities.map(\.name).sorted() == ["Abbey", "Broadwater", "Home"])
        #expect(osm.lookups.count == 2)
        // The walk's tiles count in both.
        #expect(model.cities.allSatisfy { !$0.visited.isEmpty })
        // You were already looking at home, so that stays and a note says what's new.
        #expect(model.selectedCityID == home.id)
        #expect(model.addedPlaceNotice?.name == "Broadwater")
        // Done with that walk: opening the app again asks nothing.
        model.addPlacesYouveBeen()
        await model.waitForPlacesYouveBeen()
        #expect(osm.lookups.count == 2)
    }

    @Test func theWalkYoureOnCountsInAPlaceThatAddsItselfPartway() async throws {
        let store = store()
        defer { store.wipe() }
        let osm = FakeOSM()
        osm.suburbs = [place("Abbey", osmId: 21, x: 2000)]
        let home = CityBuilder.build(from: place("Home", osmId: 20, x: 0), ways: [], walks: [])
        store.save([home])
        let model = await model(store, osm: osm)
        model.checkSpotOnNextFix = false
        model.pulledAccount()
        await model.waitForPlacesYouveBeen()
        model.startWalk()
        // Ten minutes into a walk from home into Abbey, the app's opened.
        for (i, x) in stride(from: 505.0, through: 2005, by: 50).enumerated() {
            model.tracker.onLocation?(location(spot(x: x), after: Double(i) * 20))
        }
        let walked = Set(CoverageTracer.samples(for: try #require(model.activeWalk).points).map { grid.hex(containing: $0) })
        model.foreground(true)
        model.noteWhereYouAre(location(spot(x: 2005), after: 31 * 20))
        await model.waitForPlacesYouveBeen()
        let abbey = try #require(model.cities.first { $0.name == "Abbey" })
        let inAbbey = walked.filter { BoundaryShape(abbey.boundary, projection: grid.projection).contains(grid.centre(of: $0)) }
        #expect(!inAbbey.isEmpty)
        #expect(inAbbey.isSubset(of: abbey.visited))
        // New on this walk, so the summary and quests see them.
        #expect(model.freshTiles[abbey.id]?.isEmpty == false)
        model.endWalk()
        await model.waitForPlacesYouveBeen()
        let walk = try #require(model.walks.last)
        #expect(walk.newTileHexesByPlace?[abbey.id.uuidString]?.isEmpty == false)
        #expect(model.questTileCounts[walk.id]?[abbey.id] == walk.newTileHexesByPlace?[abbey.id.uuidString]?.count)
        // The walk's end finds nothing more to add.
        #expect(osm.lookups.count == 1)
    }

    @Test func aWalkIntoANewSuburbCountsItsTilesThereForQuestsOnce() async throws {
        let store = store()
        defer { store.wipe() }
        let osm = FakeOSM()
        let abbeyPlace = place("Abbey", osmId: 21, x: 2000)
        osm.suburbs = [abbeyPlace]
        let home = CityBuilder.build(from: place("Home", osmId: 20, x: 0), ways: [], walks: [])
        store.save([home])
        let model = await model(store, osm: osm)
        var reuploaded: [UUID] = []
        model.walksChanged = { reuploaded += $0 }
        model.checkSpotOnNextFix = false
        model.pulledAccount()
        await model.waitForPlacesYouveBeen()
        model.startWalk()
        for (i, x) in stride(from: 505.0, through: 2505, by: 50).enumerated() {
            model.tracker.onLocation?(location(spot(x: x), after: Double(i) * 40))
        }
        model.endWalk()
        await model.waitForPlacesYouveBeen()
        let abbey = try #require(model.cities.first { $0.name == "Abbey" })
        let walk = try #require(model.walks.last)
        #expect(!abbey.visited.isEmpty)
        // Abbey's tiles are new on the walk that's just ended, once each.
        #expect(walk.newTileHexesByPlace?[abbey.id.uuidString] == abbey.visited)
        #expect(walk.newTilesByPlace?[abbey.id.uuidString] == abbey.visited.count)
        #expect(walk.newTiles == walk.newTileHexesByPlace?.values.reduce(0) { $0 + $1.count })
        #expect(model.questTileCounts[walk.id]?[abbey.id] == abbey.visited.count)
        #expect(model.questTileCounts[walk.id]?[home.id] == walk.newTileHexesByPlace?[home.id.uuidString]?.count)
        // The same as the next launch works out, and it goes up again.
        #expect(Progression.backfill(walks: model.walks, cities: model.cities).counts[walk.id] == model.questTileCounts[walk.id])
        #expect(store.loadWalks().first { $0.id == walk.id }?.newTileHexesByPlace == walk.newTileHexesByPlace)
        #expect(reuploaded == [walk.id])

        // Deleted and added again by hand, the walk still counts them once.
        model.deleteCity(abbey.id)
        try await model.addPlace(abbeyPlace) { _ in }
        #expect(model.cities.first { $0.id == abbey.id }?.visited == abbey.visited)
        #expect(model.walks.last?.newTileHexesByPlace == walk.newTileHexesByPlace)
        #expect(model.questTileCounts[walk.id]?[abbey.id] == abbey.visited.count)
        #expect(reuploaded == [walk.id])
        store.flush()
        let relaunched = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        await relaunched.waitForHistory()
        #expect(relaunched.questTileCounts[walk.id] == model.questTileCounts[walk.id])
    }

    @Test func aWalkThatEndsWhileAPlaceIsBuildingCountsForQuests() async throws {
        let store = store()
        defer { store.wipe() }
        let model = await model(store, osm: FakeOSM())
        model.startWalk()
        for (i, x) in stride(from: 1505.0, through: 2505, by: 50).enumerated() {
            model.tracker.onLocation?(location(spot(x: x), after: Double(i) * 20))
        }
        model.buildPlace = { [weak model] place, walks in
            model?.endWalk()
            return CityBuilder.build(from: place, ways: [], walks: walks)
        }
        try await model.addPlace(place("Abbey", osmId: 21, x: 2000)) { _ in }
        let abbey = try #require(model.cities.first)
        let walk = try #require(model.walks.last)
        #expect(!abbey.visited.isEmpty)
        #expect(walk.newTileHexesByPlace?[abbey.id.uuidString] == abbey.visited)
        #expect(model.questTileCounts[walk.id]?[abbey.id] == abbey.visited.count)
    }

    @Test func aPlaceAddedByHandLeavesOlderWalksQuestsAlone() async throws {
        let store = store()
        defer { store.wipe() }
        let model = await model(store, osm: FakeOSM())
        let since = try #require(model.autoPlaces.walksSince)
        // A walk from before places added themselves, so it was never looked at.
        var old = walk(from: 1500, to: 2500, endedAt: since.addingTimeInterval(-3600))
        old.newTilesByPlace = [:]
        old.newTileHexesByPlace = [:]
        await model.addRemote(cities: [], walks: [old], progress: nil, secrets: [:])
        try await model.addPlace(place("Abbey", osmId: 21, x: 2000)) { _ in }
        let abbey = try #require(model.cities.first)
        // Its tiles are explored, as they always were, but it's not new on that walk.
        #expect(!abbey.visited.isEmpty)
        #expect(model.walks.first?.newTileHexesByPlace?[abbey.id.uuidString] == nil)
        #expect(model.questTileCounts[old.id]?[abbey.id] == nil)
    }

    @Test func addingAPlaceByHandPartwayThroughAWalkCountsTheWalk() async throws {
        let store = store()
        defer { store.wipe() }
        let model = await model(store, osm: FakeOSM())
        let abbey = place("Abbey", osmId: 21, x: 2000)
        model.startWalk()
        for (i, x) in stride(from: 1505.0, through: 2505, by: 50).enumerated() {
            model.tracker.onLocation?(location(spot(x: x), after: Double(i) * 20))
        }
        try await model.addPlace(abbey) { _ in }
        let added = try #require(model.cities.first)
        #expect(!added.visited.isEmpty)
        #expect(model.freshTiles[added.id] == added.visited)

        // A walk that ends while the place is being built counts too.
        let otherStore = self.store()
        defer { otherStore.wipe() }
        let other = await self.model(otherStore, osm: FakeOSM())
        other.startWalk()
        for (i, x) in stride(from: 1505.0, through: 2505, by: 50).enumerated() {
            other.tracker.onLocation?(location(spot(x: x), after: Double(i) * 20))
        }
        other.buildPlace = { [weak other] place, walks in
            other?.endWalk()
            return CityBuilder.build(from: place, ways: [], walks: walks)
        }
        try await other.addPlace(abbey) { _ in }
        #expect(other.activeWalk == nil)
        #expect(other.cities.first?.visited.isEmpty == false)
    }

    @Test func anOlderWalkThatDownloadsLaterIsStillLookedAt() async throws {
        let store = store()
        defer { store.wipe() }
        let osm = FakeOSM()
        osm.suburbs = [place("Abbey", osmId: 21, x: 2000), place("Broadwater", osmId: 22, x: -2000)]
        let model = await model(store, osm: osm)
        model.checkSpotOnNextFix = false
        let since = try #require(model.autoPlaces.walksSince)
        // The 11:00 walk comes down first, then the 10:00 one.
        let later = walk(from: 1500, to: 2500, endedAt: since.addingTimeInterval(120))
        let earlier = walk(from: -2500, to: -1500, endedAt: since.addingTimeInterval(60))
        await model.addRemote(cities: [], walks: [later], progress: nil, secrets: [:])
        model.pulledAccount()
        await model.waitForPlacesYouveBeen()
        #expect(model.cities.map(\.name) == ["Abbey"])
        await model.addRemote(cities: [], walks: [earlier], progress: nil, secrets: [:])
        model.pulledAccount()
        await model.waitForPlacesYouveBeen()
        #expect(model.cities.map(\.name).sorted() == ["Abbey", "Broadwater"])
        #expect(Set(model.autoPlaces.checkedWalks.keys) == [later.id.uuidString, earlier.id.uuidString])
        // A walk from before the update never adds anything, however late it comes.
        osm.suburbs.append(place("Carbunup", osmId: 23, x: 6000))
        let before = walk(from: 5500, to: 6500, endedAt: since.addingTimeInterval(-60))
        await model.addRemote(cities: [], walks: [before], progress: nil, secrets: [:])
        model.pulledAccount()
        await model.waitForPlacesYouveBeen()
        #expect(model.cities.count == 2)
        #expect(osm.lookups.count == 2)
    }

    @Test func oneLookupAtATime() async throws {
        let store = store()
        defer { store.wipe() }
        let osm = FakeOSM()
        osm.delay = .milliseconds(50)
        let model = await model(store, osm: osm)
        model.pulledAccount()
        model.noteWhereYouAre(location(spot(x: 50_000)))
        model.addPlacesYouveBeen()
        model.pulledAccount()
        model.addPlacesYouveBeen()
        await model.waitForPlacesYouveBeen()
        #expect(osm.mostAtOnce == 1)
        // Nothing there: the sea, say. Remembered, so it isn't asked about again.
        #expect(osm.lookups.count == 1)
        model.foreground(true)
        model.noteWhereYouAre(location(spot(x: 50_000)))
        await model.waitForPlacesYouveBeen()
        #expect(osm.lookups.count == 1)
        #expect(model.cities.isEmpty)
    }

    @Test func aFailedLookupWaitsBeforeTryingAgainEvenAfterARelaunch() async throws {
        let store = store()
        defer { store.wipe() }
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        await model.waitForHistory()
        var calls = 0
        model.lookUpSuburb = { _ in
            calls += 1
            throw URLError(.notConnectedToInternet)
        }
        model.foreground(true)
        model.pulledAccount()
        model.noteWhereYouAre(location(spot(x: 0)))
        await model.waitForPlacesYouveBeen()
        model.pulledAccount()
        await model.waitForPlacesYouveBeen()
        #expect(calls == 1)
        #expect(!model.findingFirstPlace)
        #expect(model.autoPlaces.missedUntil.isEmpty)
        // iOS relaunching the app in the background doesn't skip the wait.
        let relaunched = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        await relaunched.waitForHistory()
        relaunched.lookUpSuburb = model.lookUpSuburb
        relaunched.foreground(true)
        relaunched.pulledAccount()
        relaunched.noteWhereYouAre(location(spot(x: 0)))
        await relaunched.waitForPlacesYouveBeen()
        #expect(calls == 1)
        #expect(relaunched.autoPlaces.lookUpAgainAt != nil)
    }

    @Test func aSuburbThatWontBuildWaitsItsTurnEvenAfterARelaunch() async throws {
        let store = store()
        defer { store.wipe() }
        let osm = FakeOSM()
        osm.suburbs = [place("Abbey", osmId: 21, x: 0)]
        let model = await model(store, osm: osm)
        var builds = 0
        model.buildPlace = { _, _ in
            builds += 1
            throw URLError(.timedOut)
        }
        model.pulledAccount()
        model.noteWhereYouAre(location(spot(x: 100)))
        await model.waitForPlacesYouveBeen()
        #expect(builds == 1)
        #expect(model.autoPlaces.found.map(\.osmId) == [21])
        #expect(model.autoPlaces.buildFailures["21"]?.count == 1)
        model.pulledAccount()
        await model.waitForPlacesYouveBeen()
        #expect(builds == 1)
        let relaunched = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        await relaunched.waitForHistory()
        relaunched.lookUpSuburb = model.lookUpSuburb
        relaunched.buildPlace = model.buildPlace
        relaunched.foreground(true)
        relaunched.pulledAccount()
        relaunched.noteWhereYouAre(location(spot(x: 100)))
        await relaunched.waitForPlacesYouveBeen()
        #expect(builds == 1)
        // Found once: no more lookups while it waits.
        #expect(osm.lookups.count == 1)
    }

    @Test func aPlaceYouDeleteDoesntAddItselfAgain() async throws {
        let store = store()
        defer { store.wipe() }
        let osm = FakeOSM()
        osm.suburbs = [place("Abbey", osmId: 21, x: 0)]
        let model = await model(store, osm: osm)
        model.pulledAccount()
        model.noteWhereYouAre(location(spot(x: 100)))
        await model.waitForPlacesYouveBeen()
        let added = try #require(model.cities.first)
        model.deleteCity(added.id)
        for _ in 0..<2 {
            model.foreground(true)
            model.noteWhereYouAre(location(spot(x: 100)))
            await model.waitForPlacesYouveBeen()
        }
        #expect(model.cities.isEmpty)
        #expect(model.autoPlaces.declined == [21])
        // One more look to learn the spot's in a place you deleted, and then no more.
        #expect(osm.lookups.count == 2)
    }

    @Test func anOlderPlaceYouDeleteDoesntAddItselfAgainEither() async throws {
        let store = store()
        defer { store.wipe() }
        let osm = FakeOSM()
        let abbey = place("Abbey", osmId: 21, x: 0)
        osm.suburbs = [abbey, place("Abbey", osmId: 31, x: 20_000)]
        // Saved before OSM ids were kept: a random id and none from OpenStreetMap.
        var old = CityBuilder.build(from: abbey, ways: [], walks: [])
        old.id = UUID()
        old.osmId = nil
        store.save([old])
        let model = await model(store, osm: osm)
        model.pulledAccount()
        await model.waitForPlacesYouveBeen()
        model.deleteCity(old.id)
        #expect(model.autoPlaces.declinedPlaces.map(\.name) == ["Abbey"])
        for _ in 0..<2 {
            model.foreground(true)
            model.noteWhereYouAre(location(spot(x: 100)))
            await model.waitForPlacesYouveBeen()
        }
        #expect(model.cities.isEmpty)
        // One more look to learn the spot's in the place you deleted, and then no more.
        #expect(osm.lookups.count == 1)
        // The Abbey somewhere else still adds itself.
        model.foreground(true)
        model.noteWhereYouAre(location(spot(x: 20_000)))
        await model.waitForPlacesYouveBeen()
        #expect(model.cities.map(\.osmId) == [31])
    }

    @Test func aPlaceDeletedWhileItsBuildingIsntAdded() async throws {
        let store = store()
        defer { store.wipe() }
        let osm = FakeOSM()
        let abbey = place("Abbey", osmId: 21, x: 0)
        osm.suburbs = [abbey]
        let model = await model(store, osm: osm)
        // Meanwhile it comes down from the account and you delete it.
        model.buildPlace = { [weak model] place, walks in
            let city = CityBuilder.build(from: place, ways: [], walks: walks)
            model?.add(city)
            model?.deleteCity(city.id)
            return city
        }
        model.pulledAccount()
        model.noteWhereYouAre(location(spot(x: 100)))
        await model.waitForPlacesYouveBeen()
        #expect(model.cities.isEmpty)
        #expect(model.autoPlaces.declined == [21])
        #expect(model.addedPlaceNotice == nil)
    }

    @Test func twoCopiesOfOneSuburbBothStay() async throws {
        let store = store()
        defer { store.wipe() }
        let suburb = place("Abbey", osmId: 21, x: 0)
        var mine = CityBuilder.build(from: suburb, ways: [], walks: [])
        mine.id = UUID()
        let hexes = Array(mine.tiles)
        mine.visited = [hexes[0]]
        var theirs = mine
        theirs.id = UUID()
        theirs.visited = [hexes[1]]
        store.save([mine])
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        await model.waitForHistory()
        var deleted: [UUID] = []
        model.placesDeleted = { deleted += $0 }
        await model.addRemote(cities: [theirs], walks: [], progress: nil, secrets: [:])
        // An older version added it on another phone with its own id. Both stay, as
        // they were: nothing's deleted from the account that you didn't delete.
        #expect(Set(model.cities.map(\.id)) == [mine.id, theirs.id])
        #expect(model.cities.first { $0.id == mine.id }?.visited == [hexes[0]])
        #expect(model.cities.first { $0.id == theirs.id }?.visited == [hexes[1]])
        #expect(deleted.isEmpty)
        store.flush()
        #expect(store.loadCities().count == 2)
    }

    @Test func addingASuburbYouHaveJustGoesThere() async throws {
        let store = store()
        defer { store.wipe() }
        let home = CityBuilder.build(from: place("Home", osmId: 1, x: 0), ways: [], walks: [])
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: false)
        await model.waitForHistory()
        model.add(home)
        model.add(CityBuilder.build(from: place("Home", osmId: 1, x: 0), ways: [], walks: []))
        #expect(model.cities.count == 1)
    }

    @Test func walkingIntoANewSuburbAutoCreatesAndJoinsItBeforeTheWalkEnds() async throws {
        let store = store()
        defer { store.wipe() }
        let osm = FakeOSM()
        let abbey = place("Abbey", osmId: 21, x: 2000)
        osm.suburbs = [abbey]
        let home = CityBuilder.build(from: place("Home", osmId: 20, x: 0), ways: [], walks: [])
        store.save([home])
        let model = await model(store, osm: osm)
        model.checkSpotOnNextFix = false
        model.pulledAccount()
        await model.waitForPlacesYouveBeen()
        model.startWalk()
        // Walk from Home across the border and 200 m into Abbey without ending the walk.
        for (i, x) in stride(from: 900.0, through: 1200, by: 50).enumerated() {
            model.tracker.onLocation?(location(spot(x: x), after: Double(i) * 40))
        }
        await model.waitForPlacesYouveBeen()
        let added = try #require(model.cities.first { $0.name == "Abbey" })
        #expect(model.activeWalk != nil)
        #expect(model.selectedCityID == added.id)
        #expect(model.freshTiles[added.id]?.isEmpty == false)
        #expect(model.addedPlaceNotice?.id == added.id)
    }

    @Test func confirmedAlwaysOnWalkAutoCreatesAndJoinsSuburbMidWalk() async throws {
        let store = store()
        defer { store.wipe() }
        let osm = FakeOSM()
        let abbey = place("Abbey", osmId: 21, x: 2000)
        osm.suburbs = [abbey]
        let home = CityBuilder.build(from: place("Home", osmId: 20, x: 0), ways: [], walks: [])
        store.save([home])
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: true)
        await model.waitForHistory()
        model.lookUpSuburb = { try await osm.lookUp($0) }
        model.buildPlace = { place, walks in CityBuilder.build(from: place, ways: [], walks: walks) }
        model.pulledAccount()
        await model.waitForPlacesYouveBeen()
        // Walk 200 m inside Abbey in the background (always-on) until the walk confirms.
        for (i, x) in stride(from: 1500.0, through: 1750, by: 25).enumerated() {
            model.recordAlwaysOnForTesting(TrackPoint(
                lat: spot(x: x).lat, lon: spot(x: x).lon,
                time: Date.now.timeIntervalSince1970 + Double(i) * 20, accuracy: 5, speed: 1.25
            ))
        }
        await model.waitForPlacesYouveBeen()
        let added = try #require(model.cities.first { $0.name == "Abbey" })
        #expect(model.activeWalk != nil && !model.autoWalkPending)
        #expect(model.selectedCityID == added.id)
        #expect(model.freshTiles[added.id]?.isEmpty == false)
    }

    @Test func consolidatedCityLikeSanFranciscoIsSuburbSizedAndOldMissesClearOnUpgrade() throws {
        // ~600 km² (like San Francisco including the Farallon Islands) is now accepted; 900 km² is still too big.
        let sf = place("San Francisco", osmId: 111968, x: 0, half: 12_250)
        let county = place("County", osmId: 999999, x: 0, half: 15_000)
        #expect(AutoPlaces.isSuburbSized(sf))
        #expect(!AutoPlaces.isSuburbSized(county))
        // An auto-places.json saved under rules v1 (no rulesVersion) clears old 30-day misses
        // so cities like San Francisco are re-checked straight away, while keeping declined places.
        let oldJSON = #"{"missedUntil":{"18882,-61216":9999999999},"declined":[3],"found":[]}"#
        let decoded = try JSONDecoder().decode(AutoPlaces.self, from: Data(oldJSON.utf8))
        #expect(decoded.missedUntil.isEmpty)
        #expect(decoded.declined == [3])
        #expect(decoded.rulesVersion == AutoPlaces.currentRulesVersion)
        // Distant islands whose bounding box exceeds Convex's 5,000 km² cap are still rejected.
        let islandA = place("Island A", osmId: 1, x: 0, half: 1000).boundary.polygons[0]
        let islandB = place("Island B", osmId: 2, x: 100_000, half: 1000).boundary.polygons[0]
        let farB = GeoPolygon(outer: islandB.outer.map { Coordinate(lat: $0.lat + 0.8, lon: $0.lon) }, holes: [])
        let archipelago = PlaceResult(id: 99, name: "Islands", detail: "Sea", kind: "suburb",
                                      boundary: Boundary(polygons: [islandA, farB]), area: 8_000_000, osmId: 99)
        #expect(!AutoPlaces.isSuburbSized(archipelago))
    }

    @Test func aSuburbThatQualifiesAfterSmallStepsStillTriggersMidWalk() async throws {
        let store = store()
        defer { store.wipe() }
        let osm = FakeOSM()
        let abbey = place("Abbey", osmId: 21, x: 2000)
        osm.suburbs = [abbey]
        let home = CityBuilder.build(from: place("Home", osmId: 20, x: 0), ways: [], walks: [])
        store.save([home])
        let model = await model(store, osm: osm)
        model.checkSpotOnNextFix = false
        model.pulledAccount()
        await model.waitForPlacesYouveBeen()
        model.startWalk()
        // Home ends at x = 1000. Step across in 11 m increments, awaiting each check:
        // at 71 m past the border stretch is still < 50 m; by 93 m it qualifies and must add immediately.
        var t = 0.0
        for x in stride(from: 980.0, through: 1100.0, by: 11.0) {
            model.tracker.onLocation?(location(spot(x: x), after: t))
            t += 10
            await model.waitForPlacesYouveBeen()
        }
        let added = try #require(model.cities.first { $0.name == "Abbey" })
        #expect(model.selectedCityID == added.id)
    }

    @Test func aLateDownloadDoesntStealSelectionAfterYouCrossIntoAnotherSavedPlace() async throws {
        let store = store()
        defer { store.wipe() }
        let osm = FakeOSM()
        let abbey = place("Abbey", osmId: 21, x: 2000)
        osm.suburbs = [abbey]
        let home = CityBuilder.build(from: place("Home", osmId: 20, x: 0), ways: [], walks: [])
        let broadwater = CityBuilder.build(from: place("Broadwater", osmId: 22, x: 4000), ways: [], walks: [])
        store.save([home, broadwater])
        let model = await model(store, osm: osm)
        model.checkSpotOnNextFix = false
        model.pulledAccount()
        await model.waitForPlacesYouveBeen()
        // While Abbey is downloading, the walker crosses into Broadwater and stops (stationary fix).
        model.buildPlace = { [weak model] place, walks in
            model?.tracker.onLocation?(self.location(self.spot(x: 3200), after: 500, speed: 0))
            return CityBuilder.build(from: place, ways: [], walks: walks)
        }
        model.startWalk()
        for (i, x) in stride(from: 2800.0, through: 2960, by: 40).enumerated() {
            model.tracker.onLocation?(location(spot(x: x), after: Double(i) * 30))
        }
        await model.waitForPlacesYouveBeen()
        #expect(model.cities.contains { $0.name == "Abbey" })
        #expect(model.selectedCityID == broadwater.id)
    }

    @Test func aShortOutingOfflineSurvivesRelaunchAndCreditsTheNewSuburb() async throws {
        let store = store()
        defer { store.wipe() }
        let abbey = place("Abbey", osmId: 21, x: 2000)
        // Session 1: offline — a 200 m confirmed auto-walk closes in Abbey before discovery succeeds.
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: true)
        await model.waitForHistory()
        model.lookUpSuburb = { _ in throw URLError(.notConnectedToInternet) }
        model.pulledAccount()
        let t0 = Date.now.timeIntervalSince1970 - 3600
        for (i, x) in stride(from: 1500.0, through: 1700, by: 25).enumerated() {
            model.recordAlwaysOnForTesting(TrackPoint(lat: spot(x: x).lat, lon: spot(x: x).lon, time: t0 + Double(i) * 20, accuracy: 5, speed: 1.25))
        }
        // Gap closes the 200 m (< 300 m) confirmed outing as a short outing.
        model.recordAlwaysOnForTesting(TrackPoint(lat: spot(x: 1700).lat, lon: spot(x: 1700).lon, time: t0 + 3000, accuracy: 5, speed: 0))
        await model.waitForPlacesYouveBeen()
        #expect(model.walks.isEmpty)
        #expect(model.autoPlaces.pendingOutings.count == 1)
        let outingId = try #require(model.autoPlaces.pendingOutings.first?.id)
        store.flush()

        // Session 2: relaunched online after the 5-minute lookup backoff — discovery finds Abbey
        // and awards the short outing's TileCredit and quest count.
        var auto = try #require(store.loadAutoPlaces())
        auto.lookUpAgainAt = nil
        store.save(autoPlaces: auto)
        let osm = FakeOSM()
        osm.suburbs = [abbey]
        let online = AppModel(store: store, servicesEnabled: false, alwaysOn: true)
        await online.waitForHistory()
        online.lookUpSuburb = { try await osm.lookUp($0) }
        online.buildPlace = { place, walks in CityBuilder.build(from: place, ways: [], walks: walks) }
        online.pulledAccount()
        await online.waitForPlacesYouveBeen()
        let added = try #require(online.cities.first { $0.name == "Abbey" })
        #expect(added.tileCredits?.contains(where: { $0.id == outingId && !$0.hexes.isEmpty }) == true)
        #expect((online.questTileCounts[outingId]?[added.id] ?? 0) > 0)
        #expect(online.autoPlaces.pendingOutings.isEmpty)
    }

    @Test func fuzzySavedBorderHexesDontStarveMidWalkDiscoveryOfANewSuburb() async throws {
        let store = store()
        defer { store.wipe() }
        let homePlace = place("Home", osmId: 20, x: 0)
        let abbey = place("Abbey", osmId: 21, x: 3500)
        let home = CityBuilder.build(from: homePlace, ways: [], walks: [])
        store.save([home])
        let model = await model(store, osm: FakeOSM())
        model.checkSpotOnNextFix = false
        var lookups = 0
        // Between x = 1000 and x = 2500 (outside Home's saved outline), OSM still resolves to Home.
        model.lookUpSuburb = { spot in
            lookups += 1
            let x = self.grid.projection.project(spot).x - self.grid.projection.project(self.origin).x
            return AutoPlaces.Lookup(place: x < 2500 ? homePlace : abbey)
        }
        model.pulledAccount()
        await model.waitForPlacesYouveBeen()
        model.startWalk()
        // Walk across 12+ distinct hexes (> 1200 m) outside Home's outline that resolve to Home,
        // then 200 m into Abbey. Without caching `isYours` hexes per session, the 10-lookup cap
        // would loop forever on the first 10 hexes and never discover Abbey.
        var t = 0.0
        for x in stride(from: 1050.0, through: 2800.0, by: 50.0) {
            model.tracker.onLocation?(location(spot(x: x), after: t))
            t += 40
            await model.waitForPlacesYouveBeen()
        }
        #expect(model.cities.contains { $0.name == "Abbey" })
        #expect(lookups < 30)
    }

    @Test func anEarlierShortOutingKeepsCreditOverALaterKeptWalkOnTheSameTiles() async throws {
        let store = store()
        defer { store.wipe() }
        let abbey = place("Abbey", osmId: 21, x: 2000)
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: true)
        await model.waitForHistory()
        // Stay offline while both outings finish so Abbey is added afterward.
        model.lookUpSuburb = { _ in throw URLError(.notConnectedToInternet) }
        model.pulledAccount()
        let base = try #require(model.autoPlaces.walksSince).timeIntervalSince1970 + 60
        // 1) Earlier confirmed short automatic outing (200 m) over x = 1500..1700.
        for (i, x) in stride(from: 1500.0, through: 1700, by: 25).enumerated() {
            model.recordAlwaysOnForTesting(TrackPoint(lat: spot(x: x).lat, lon: spot(x: x).lon, time: base + Double(i) * 20, accuracy: 5, speed: 1.25))
        }
        model.recordAlwaysOnForTesting(TrackPoint(lat: spot(x: 1700).lat, lon: spot(x: 1700).lon, time: base + 1200, accuracy: 5, speed: 0))
        await model.waitForPlacesYouveBeen()
        let shortId = try #require(model.autoPlaces.pendingOutings.first?.id)

        // 2) Later kept walk (400 m) starting 30 minutes later over the exact same x = 1500..1700 plus 1700..1900.
        let later = base + 1800
        for (i, x) in stride(from: 1500.0, through: 1900, by: 25).enumerated() {
            model.recordAlwaysOnForTesting(TrackPoint(lat: spot(x: x).lat, lon: spot(x: x).lon, time: later + Double(i) * 20, accuracy: 5, speed: 1.25))
        }
        model.recordAlwaysOnForTesting(TrackPoint(lat: spot(x: 1900).lat, lon: spot(x: 1900).lon, time: later + 1800, accuracy: 5, speed: 0))
        await model.waitForPlacesYouveBeen()
        let keptWalk = try #require(model.walks.last)
        store.flush()

        // Now add Abbey (replaying unbuilt walks + pending short outings chronologically).
        var auto = try #require(store.loadAutoPlaces())
        auto.lookUpAgainAt = nil
        store.save(autoPlaces: auto)
        let osm = FakeOSM()
        osm.suburbs = [abbey]
        let online = AppModel(store: store, servicesEnabled: false, alwaysOn: true)
        await online.waitForHistory()
        online.lookUpSuburb = { try await osm.lookUp($0) }
        online.buildPlace = { place, walks in CityBuilder.build(from: place, ways: [], walks: walks) }
        online.pulledAccount()
        await online.waitForPlacesYouveBeen()
        let added = try #require(online.cities.first { $0.name == "Abbey" })
        let shortCredit = try #require(added.tileCredits?.first { $0.id == shortId })
        let keptHexes = Set(online.walks.first { $0.id == keptWalk.id }?.newTileHexesByPlace?[added.id.uuidString] ?? [])
        #expect(!shortCredit.hexes.isEmpty)
        #expect(!keptHexes.isEmpty)
        // Shared tiles belong to the earlier short outing; the 1700..1900 extension belongs to the later walk.
        #expect(shortCredit.hexes.isDisjoint(with: keptHexes))
        #expect(online.questTileCounts[shortId]?[added.id] == shortCredit.hexes.count)
        #expect(online.questTileCounts[keptWalk.id]?[added.id] == keptHexes.count)
    }

    @Test func aSuburbPulledFromSyncCreditsPendingShortOutingsBeforeClearingThem() async throws {
        let store = store()
        defer { store.wipe() }
        let abbeyPlace = place("Abbey", osmId: 21, x: 2000)
        // Phone 1 finishes a 200 m short outing offline in unsaved Abbey.
        let model = AppModel(store: store, servicesEnabled: false, alwaysOn: true)
        await model.waitForHistory()
        model.lookUpSuburb = { _ in throw URLError(.notConnectedToInternet) }
        model.pulledAccount()
        let t0 = try #require(model.autoPlaces.walksSince).timeIntervalSince1970 + 60
        for (i, x) in stride(from: 1500.0, through: 1700, by: 25).enumerated() {
            model.recordAlwaysOnForTesting(TrackPoint(lat: spot(x: x).lat, lon: spot(x: x).lon, time: t0 + Double(i) * 20, accuracy: 5, speed: 1.25))
        }
        model.recordAlwaysOnForTesting(TrackPoint(lat: spot(x: 1700).lat, lon: spot(x: 1700).lon, time: t0 + 1200, accuracy: 5, speed: 0))
        await model.waitForPlacesYouveBeen()
        let shortId = try #require(model.autoPlaces.pendingOutings.first?.id)

        // Phone 2 added Abbey and sync delivers it before discovery runs again.
        let syncedAbbey = CityBuilder.build(from: abbeyPlace, ways: [], walks: [])
        await model.addRemote(cities: [syncedAbbey], walks: [], progress: nil, secrets: [:])
        model.pulledAccount()
        await model.waitForPlacesYouveBeen()

        let abbey = try #require(model.cities.first { $0.id == syncedAbbey.id })
        let credit = try #require(abbey.tileCredits?.first { $0.id == shortId })
        #expect(!credit.hexes.isEmpty)
        #expect(credit.hexes.isSubset(of: abbey.visited))
        #expect(model.questTileCounts[shortId]?[abbey.id] == credit.hexes.count)
        // #12: Synced short-outing credits also record lastWalked dates so tiles age into mist.
        let expectedMinute = Mist.minute(credit.at.timeIntervalSince1970)
        for hex in credit.hexes {
            #expect(abbey.lastWalked?[hex] == expectedMinute)
        }
        #expect(model.autoPlaces.pendingOutings.isEmpty)
    }

    @Test func aSealedShortOutingRecoveredAfterRelaunchBecomesAPendingOuting() async throws {
        let store = store()
        defer { store.wipe() }
        let abbey = place("Abbey", osmId: 21, x: 2000)
        // Simulate a crash right after writing the sealed short-outing checkpoint, before auto-places.json was written.
        let t0 = Date.now.timeIntervalSince1970 - 600
        let points = stride(from: 1500.0, through: 1700, by: 25).enumerated().map { i, x in
            TrackPoint(lat: spot(x: x).lat, lon: spot(x: x).lon, time: t0 + Double(i) * 20, accuracy: 5, speed: 1.25)
        }
        let sealed = Walk(
            startedAt: Date(timeIntervalSince1970: t0),
            endedAt: Date(timeIntervalSince1970: t0 + 160),
            points: points, distance: 200, newTiles: 0,
            newTilesByPlace: [:], newTileHexesByPlace: [:], addedTilesByPlace: [:],
            automatic: true, stage: .sealed, short: true
        )
        #expect(store.saveWalkCheckpoint(sealed))

        // Relaunch runs commitAfterRelaunch -> persists pendingOuting before deleting the sealed checkpoint.
        let osm = FakeOSM()
        osm.suburbs = [abbey]
        let relaunched = AppModel(store: store, servicesEnabled: false, alwaysOn: true)
        await relaunched.waitForHistory()
        #expect(relaunched.autoPlaces.pendingOutings.map(\.id) == [sealed.id])
        #expect(store.loadAutoPlaces()?.pendingOutings.map(\.id) == [sealed.id])
        #expect(store.loadWalks().isEmpty)
        relaunched.lookUpSuburb = { try await osm.lookUp($0) }
        relaunched.buildPlace = { place, walks in CityBuilder.build(from: place, ways: [], walks: walks) }
        relaunched.pulledAccount()
        await relaunched.waitForPlacesYouveBeen()

        let added = try #require(relaunched.cities.first { $0.name == "Abbey" })
        #expect(added.tileCredits?.contains(where: { $0.id == sealed.id && !$0.hexes.isEmpty }) == true)
    }

    @Test func startingANewWalkOnTheOtherSideOfAStraddlingHexStillQueriesTheNeighbor() async throws {
        let store = store()
        defer { store.wipe() }
        let homePlace = place("Home", osmId: 20, x: 0)
        let abbey = place("Abbey", osmId: 21, x: 2000)
        let home = CityBuilder.build(from: homePlace, ways: [], walks: [])
        store.save([home])
        let model = await model(store, osm: FakeOSM())
        model.checkSpotOnNextFix = false
        // Pick two coordinates inside the exact same world hex (well outside Home's margin):
        // the west one resolves to Home, the east one resolves to Abbey.
        let straddlingHex = grid.hex(containing: spot(x: 1200))
        let centre = grid.centre(of: straddlingHex)
        let westSide = grid.projection.unproject(centre - SIMD2(10, 0))
        let eastSide = grid.projection.unproject(centre + SIMD2(15, 0))
        #expect(grid.hex(containing: westSide) == straddlingHex)
        #expect(grid.hex(containing: eastSide) == straddlingHex)
        var lookups = 0
        model.lookUpSuburb = { spot in
            lookups += 1
            let px = self.grid.projection.project(spot).x
            return AutoPlaces.Lookup(place: px < centre.x ? homePlace : abbey)
        }
        model.pulledAccount()
        await model.waitForPlacesYouveBeen()

        // Walk 1 steps on the west side of the straddling hex at walking pace -> resolves to Home and caches it for walk 1.
        let walkStart = grid.projection.unproject(centre - SIMD2(25, 0))
        model.startWalk()
        model.tracker.onLocation?(location(walkStart, after: -5))
        model.tracker.onLocation?(location(westSide, after: 0))
        await model.waitForPlacesYouveBeen()
        // Walk 1 looks up both the `startWalk` foreground spot (`walkStart`) and the track's first interpolated sample.
        #expect(lookups == 2)
        model.endWalk()
        await model.waitForPlacesYouveBeen()
        #expect(model.cities.count == 1)
        let beforeWalk2 = lookups

        // Next spot check on the east side of that same hex -> must NOT be suppressed by Walk 1's cache.
        model.checkSpotOnNextFix = true
        model.noteWhereYouAre(location(eastSide, after: 0))
        await model.waitForPlacesYouveBeen()
        #expect(lookups == beforeWalk2 + 1)
        #expect(model.cities.contains { $0.name == "Abbey" })
    }

    @Test func aRetriedShortOutingCreditsASuburbThatArrivedViaSyncBeforeCommit() async throws {
        let store = store()
        defer { store.wipe() }
        let abbeyPlace = place("Abbey", osmId: 21, x: 2000)
        let abbey = CityBuilder.build(from: abbeyPlace, ways: [], walks: [])
        // Simulate a sealed 200 m short outing saved when Abbey wasn't in cities yet, and
        // whose auto-places.json write failed, so Abbey arrived via sync before retry/relaunch.
        let t0 = Date.now.timeIntervalSince1970 - 600
        let points = stride(from: 1500.0, through: 1700, by: 25).enumerated().map { i, x in
            TrackPoint(lat: spot(x: x).lat, lon: spot(x: x).lon, time: t0 + Double(i) * 20, accuracy: 5, speed: 1.25)
        }
        let sealed = Walk(
            startedAt: Date(timeIntervalSince1970: t0),
            endedAt: Date(timeIntervalSince1970: t0 + 160),
            points: points, distance: 200, newTiles: 0,
            newTilesByPlace: [:], newTileHexesByPlace: [:], addedTilesByPlace: [:],
            automatic: true, stage: .sealed, short: true
        )
        store.save([abbey])
        #expect(store.saveWalkCheckpoint(sealed))
        let relaunched = AppModel(store: store, servicesEnabled: false, alwaysOn: true)
        await relaunched.waitForHistory()
        let savedAbbey = try #require(relaunched.cities.first { $0.id == abbey.id })
        let credit = try #require(savedAbbey.tileCredits?.first { $0.id == sealed.id })
        #expect(!credit.hexes.isEmpty)
        #expect(credit.hexes.isSubset(of: savedAbbey.visited))
        #expect(store.loadWalks().isEmpty)
    }

    @Test func anOfflineDueOutingOnOneSideOfAStraddlingHexDoesntSuppressTheActiveWalkOnTheOther() async throws {
        let store = store()
        defer { store.wipe() }
        let homePlace = place("Home", osmId: 20, x: 0)
        let abbey = place("Abbey", osmId: 21, x: 2000)
        let home = CityBuilder.build(from: homePlace, ways: [], walks: [])
        store.save([home])
        let model = await model(store, osm: FakeOSM())
        model.checkSpotOnNextFix = false
        let straddlingHex = grid.hex(containing: spot(x: 1200))
        let centre = grid.centre(of: straddlingHex)
        let westStart = grid.projection.unproject(centre - SIMD2(25, 0))
        let westSide = grid.projection.unproject(centre - SIMD2(10, 0))
        let eastStart = grid.projection.unproject(centre + SIMD2(10, 0))
        let eastEnd = grid.projection.unproject(centre + SIMD2(120, 0))
        #expect(grid.hex(containing: westSide) == straddlingHex)
        #expect(grid.hex(containing: eastStart) == straddlingHex)
        // Seed a finished offline due walk that only crossed the west side of the straddling hex.
        let since = try #require(model.autoPlaces.walksSince)
        let tOld = since.addingTimeInterval(60).timeIntervalSince1970
        let oldWalk = Walk(
            startedAt: Date(timeIntervalSince1970: tOld),
            endedAt: Date(timeIntervalSince1970: tOld + 40),
            points: [
                TrackPoint(lat: westStart.lat, lon: westStart.lon, time: tOld, accuracy: 5, speed: 1.25),
                TrackPoint(lat: westSide.lat, lon: westSide.lon, time: tOld + 15, accuracy: 5, speed: 1.25),
            ],
            distance: 15, newTiles: 0
        )
        await model.addRemote(cities: [], walks: [oldWalk], progress: nil, secrets: [:])
        model.lookUpSuburb = { spot in
            let px = self.grid.projection.project(spot).x
            return AutoPlaces.Lookup(place: px < centre.x ? homePlace : abbey)
        }
        model.pulledAccount()
        // Start an active walk on the east side of the exact same straddling hex.
        model.startWalk()
        let nowSec = Date.now.timeIntervalSince1970
        model.tracker.onLocation?(location(eastStart, after: -5))
        for (i, frac) in stride(from: 0.2, through: 1.0, by: 0.2).enumerated() {
            let pt = eastStart.lerp(to: eastEnd, frac)
            model.tracker.onLocation?(CLLocation(
                coordinate: pt.cl, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                course: 90, speed: 1.25, timestamp: Date(timeIntervalSince1970: nowSec + Double(i) * 15)
            ))
        }
        await model.waitForPlacesYouveBeen()
        #expect(model.cities.contains { $0.name == "Abbey" })
    }

    @Test func anOfflineFinishedWalkWithOverTenFuzzyBorderHexesStillDiscoversTheNewSuburbWhenIdle() async throws {
        let store = store()
        defer { store.wipe() }
        let homePlace = place("Home", osmId: 20, x: 0)
        let abbey = place("Abbey", osmId: 21, x: 3500)
        let home = CityBuilder.build(from: homePlace, ways: [], walks: [])
        store.save([home])
        let model = await model(store, osm: FakeOSM())
        model.checkSpotOnNextFix = false
        let since = try #require(model.autoPlaces.walksSince)
        // Finished offline walk crossing 12+ distinct hexes (> 1200 m) outside Home that resolve to Home, then 250 m in Abbey.
        let offline = walk(from: 1050, to: 2800, endedAt: since.addingTimeInterval(600))
        await model.addRemote(cities: [], walks: [offline], progress: nil, secrets: [:])
        model.lookUpSuburb = { spot in
            let x = self.grid.projection.project(spot).x - self.grid.projection.project(self.origin).x
            return AutoPlaces.Lookup(place: x < 2500 ? homePlace : abbey)
        }
        // Two idle discovery runs (each capped at 10 lookups): run 2 must pick up past the first 10 Home spots and discover Abbey.
        model.pulledAccount()
        await model.waitForPlacesYouveBeen()
        model.addPlacesYouveBeen()
        await model.waitForPlacesYouveBeen()
        #expect(model.cities.contains { $0.name == "Abbey" })
    }
}

/// Answers OSMClient's requests in place of OpenStreetMap.
nonisolated final class OSMStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var answer: (URL) -> (Int, String) = { _ in (500, "") }
    nonisolated(unsafe) static var asked: [URL] = []

    static func session(_ answer: @escaping (URL) -> (Int, String)) -> URLSession {
        Self.answer = answer
        asked = []
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OSMStub.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        Self.asked.append(url)
        let (status, body) = Self.answer(url)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
