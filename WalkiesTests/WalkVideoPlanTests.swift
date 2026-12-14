import Foundation
import Testing
@testable import Walkies

@Suite("Walk video plan & audio")
struct WalkVideoPlanTests {
    @Test("Global place formatting works across countries and regions")
    func globalPlaceFormatting() {
        #expect(WalkVideoPlan.formatGlobalPlace(name: "Geographe", detail: "Western Australia, Australia") == "Geographe, Western Australia")
        #expect(WalkVideoPlan.formatGlobalPlace(name: "Geographe", detail: "City of Busselton, Western Australia, Australia") == "Geographe, Western Australia")
        #expect(WalkVideoPlan.formatGlobalPlace(name: "Geographe", detail: "Geographe, Western Australia, 6280, Australia") == "Geographe, Western Australia")
        #expect(WalkVideoPlan.formatGlobalPlace(name: "Shibuya", detail: "Tokyo, Japan") == "Shibuya, Tokyo")
        #expect(WalkVideoPlan.formatGlobalPlace(name: "Mission District", detail: "San Francisco, California, United States") == "Mission District, California")
        #expect(WalkVideoPlan.formatGlobalPlace(name: "Marina Bay", detail: "Singapore") == "Marina Bay, Singapore")
        #expect(WalkVideoPlan.formatGlobalPlace(name: "Fremantle", detail: "") == "Fremantle")
        #expect(WalkVideoPlan.formatGlobalPlace(name: "", detail: "Perth, Western Australia, Australia") == "Perth, Western Australia")
    }

    @Test("Timeline, zoom pyramid, secret pause and audio synthesis are consistent")
    func planAndAudioConsistency() {
        let start = Date(timeIntervalSince1970: 1_765_400_000) // morning-ish
        let pts = [
            TrackPoint(lat: -33.6350, lon: 115.3905, time: start.timeIntervalSince1970, accuracy: 5, speed: 1.3),
            TrackPoint(lat: -33.6335, lon: 115.3940, time: start.timeIntervalSince1970 + 600, accuracy: 5, speed: 1.3),
            TrackPoint(lat: -33.6310, lon: 115.3960, time: start.timeIntervalSince1970 + 1200, accuracy: 5, speed: 1.3),
            TrackPoint(lat: -33.6295, lon: 115.3920, time: start.timeIntervalSince1970 + 1800, accuracy: 5, speed: 1.3),
        ]
        let walk = Walk(startedAt: start, endedAt: start.addingTimeInterval(1800), points: pts, steps: 2400, newTiles: 3)
        let cityId = UUID()
        let entry = LoreEntry(
            id: "kwilena-means-dolphin",
            title: "Kwilena Means Dolphin",
            body: "Story",
            category: "first-nations",
            place: LoreEntry.Place(name: "Kwilena Park", lat: -33.6322, lon: 115.3961),
            sticker: "Dolphin sticker",
            sources: [],
            suburb: "Geographe"
        )
        let reveals = [
            WalkRecap.Reveal(place: cityId, hex: Hex(q: 1, r: 1), coordinate: Coordinate(lat: -33.6345, lon: 115.3915), at: 0.15),
            WalkRecap.Reveal(place: cityId, hex: Hex(q: 2, r: 1), coordinate: Coordinate(lat: -33.6330, lon: 115.3945), at: 0.45),
            WalkRecap.Reveal(place: cityId, hex: Hex(q: 3, r: 1), coordinate: Coordinate(lat: -33.6300, lon: 115.3935), at: 0.85),
        ]
        let recap = WalkRecap(
            walk: walk,
            route: pts.map(\.coordinate),
            routeTimes: [0, 600, 1200, 1800],
            reveals: reveals,
            secrets: [WalkRecap.Secret(entry: entry, coordinate: Coordinate(lat: -33.6322, lon: 115.3961), at: 0.60)],
            places: [WalkRecap.Place(id: cityId, name: "Geographe", before: 0.31, after: 0.34, newTiles: 3, tilesLeft: 148, detail: "City of Busselton, Western Australia, Australia")],
            prediction: nil,
            isBest: false,
            before: [],
            after: []
        )

        let plan = WalkVideoPlan.make(recap: recap)
        #expect(plan.placeTitle == "Geographe, Western Australia")
        #expect(plan.zoomStops.count >= 4)
        #expect(plan.zoomStops.first!.zoom <= 6.0)
        #expect(plan.zoomStops.last!.zoom == plan.zWalk)
        for i in 1..<plan.zoomStops.count {
            #expect(plan.zoomStops[i].zoom > plan.zoomStops[i - 1].zoom)
        }

        // Camera dives from country/state altitude down to street level.
        let camCountry = plan.camera(at: plan.zoomStart)
        let camWalk = plan.camera(at: plan.walkStart)
        let camFinale = plan.camera(at: plan.totalDuration)
        #expect(camCountry.zoom < 6.5)
        #expect(plan.camera(at: plan.zoomStart, widestMapZoom: plan.zWalk).zoom == plan.zWalk)
        #expect(plan.camera(at: plan.walkStart, widestMapZoom: plan.zWalk).zoom == camWalk.zoom)
        #expect(camWalk.zoom > 13.0)
        #expect(camFinale.zoom < camWalk.zoom)
        #expect(camFinale.screenFocusY < camWalk.screenFocusY)

        // Route progress holds flat during the secret pop window.
        #expect(plan.timedSecrets.count == 1)
        let sec = plan.timedSecrets[0]
        let pStart = plan.routeProgress(at: sec.start + 0.05)
        let pMid = plan.routeProgress(at: (sec.start + sec.end) / 2.0)
        let pEnd = plan.routeProgress(at: sec.end - 0.05)
        #expect(abs(pStart - pMid) < 0.001)
        #expect(abs(pMid - pEnd) < 0.001)
        #expect(plan.routeProgress(at: plan.walkEnd) == 1.0)

        // Synthesized stereo audio covers the full duration and is non-silent.
        let pcm = WalkVideoAudio.synthesize(plan: plan)
        #expect(pcm.count == Int((plan.totalDuration * Double(WalkVideoAudio.sampleRate)).rounded()) * 2)
        #expect(pcm.contains { abs(Int($0)) > 1000 })
    }

    @Test("Routes crossing the ±180° antimeridian stay centered at street zoom")
    func antimeridianWalkStaysCentered() {
        let start = Date(timeIntervalSince1970: 1_765_400_000)
        let pts = [
            TrackPoint(lat: -16.800, lon: 179.996, time: start.timeIntervalSince1970, accuracy: 5, speed: 1.3),
            TrackPoint(lat: -16.801, lon: -179.996, time: start.timeIntervalSince1970 + 600, accuracy: 5, speed: 1.3),
        ]
        let walk = Walk(startedAt: start, endedAt: start.addingTimeInterval(600), points: pts)
        let recap = WalkRecap(
            walk: walk, route: pts.map(\.coordinate), routeTimes: [0, 600],
            reveals: [], secrets: [], places: [], prediction: nil, isBest: false, before: [], after: []
        )
        let plan = WalkVideoPlan.make(recap: recap, fallbackPlaceLabel: "Taveuni, Fiji")
        #expect(abs(plan.walkCenter.lon) > 179.9)
        #expect(plan.zWalk > 14.5)
        let cam = plan.camera(at: plan.walkStart)
        let p0 = cam.screenPoint(for: pts[0].coordinate)
        let p1 = cam.screenPoint(for: pts[1].coordinate)
        #expect(p0.x > 0 && p0.x < Double(WalkVideoPlan.width))
        #expect(p1.x > 0 && p1.x < Double(WalkVideoPlan.width))
    }

    @Test("Hide start and finish trims ~150 m off each end and masks nearby reveals")
    func hideStartAndFinishTrimsEndpoints() {
        let start = Date(timeIntervalSince1970: 1_765_400_000)
        // Straight ~1.2 km walk north along lon 115.394
        let pts = (0...12).map { i in
            TrackPoint(lat: -33.6350 + Double(i) * 0.0009, lon: 115.3940, time: start.timeIntervalSince1970 + Double(i * 60), accuracy: 5, speed: 1.4)
        }
        let walk = Walk(startedAt: start, endedAt: start.addingTimeInterval(720), points: pts, newTiles: 3)
        let cityId = UUID()
        let reveals = [
            WalkRecap.Reveal(place: cityId, hex: Hex(q: 0, r: 0), coordinate: pts[0].coordinate, at: 0.02),
            WalkRecap.Reveal(place: cityId, hex: Hex(q: 0, r: 1), coordinate: pts[6].coordinate, at: 0.50),
            WalkRecap.Reveal(place: cityId, hex: Hex(q: 0, r: 2), coordinate: pts[12].coordinate, at: 0.98),
        ]
        let recap = WalkRecap(
            walk: walk, route: pts.map(\.coordinate), routeTimes: (0...12).map { Double($0 * 60) },
            reveals: reveals, secrets: [], places: [], prediction: nil, isBest: false, before: [], after: []
        )

        let full = WalkVideoPlan.make(recap: recap, hideStartAndFinish: false)
        let hidden = WalkVideoPlan.make(recap: recap, hideStartAndFinish: true)
        #expect(full.privacyMasks.isEmpty)
        #expect(hidden.privacyMasks.count == 2)
        #expect(hidden.route.first!.distance(to: pts.first!.coordinate) > 130)
        #expect(hidden.route.last!.distance(to: pts.last!.coordinate) > 130)
        // Endpoint reveals are suppressed; midpoint reveal remains.
        #expect(hidden.timedReveals.count == 1)
        #expect(hidden.timedReveals[0].reveal.hex == Hex(q: 0, r: 1))

        // Very short walks (< 350 m) are left untouched.
        let tinyPts = [
            TrackPoint(lat: -33.6350, lon: 115.3940, time: start.timeIntervalSince1970, accuracy: 5, speed: 1.3),
            TrackPoint(lat: -33.6340, lon: 115.3940, time: start.timeIntervalSince1970 + 80, accuracy: 5, speed: 1.3),
        ]
        let tinyWalk = Walk(startedAt: start, endedAt: start.addingTimeInterval(80), points: tinyPts)
        let tinyRecap = WalkRecap(
            walk: tinyWalk, route: tinyPts.map(\.coordinate), routeTimes: [0, 80],
            reveals: [], secrets: [], places: [], prediction: nil, isBest: false, before: [], after: []
        )
        let tinyPlan = WalkVideoPlan.make(recap: tinyRecap, hideStartAndFinish: true)
        #expect(tinyPlan.privacyMasks.isEmpty)
        #expect(tinyPlan.route.count == 2)
    }
}
