import AVFoundation
import Foundation
import Testing
import UIKit
@testable import Walkies

@Suite("Walk video end-to-end export", .serialized)
struct WalkVideoExportTimingTests {
    private func makeRecap() -> WalkRecap {
        let start = Date(timeIntervalSince1970: 1_765_400_000)
        // ~1.5 km loop with 16 points and 12 revealed tiles + 1 secret.
        let coords: [Coordinate] = (0...15).map { i in
            let angle = Double(i) / 15.0 * 2.0 * .pi
            return Coordinate(
                lat: -33.6322 + sin(angle) * 0.0022,
                lon: 115.3942 + cos(angle) * 0.0026
            )
        }
        let pts = coords.enumerated().map { idx, c in
            TrackPoint(lat: c.lat, lon: c.lon, time: start.timeIntervalSince1970 + Double(idx * 60), accuracy: 5, speed: 1.4)
        }
        let walk = Walk(startedAt: start, endedAt: start.addingTimeInterval(900), points: pts, steps: 2100, newTiles: 12)
        let cityId = UUID()
        let boundary = Boundary(polygons: [GeoPolygon(outer: [
            Coordinate(lat: -33.640, lon: 115.386),
            Coordinate(lat: -33.640, lon: 115.402),
            Coordinate(lat: -33.624, lon: 115.402),
            Coordinate(lat: -33.624, lon: 115.386),
        ], holes: [])])
        let allHexes = Set(City.hexes(inside: BoundaryShape(boundary, projection: HexGrid.world.projection), grid: .world))
        let cityBefore = City(
            id: cityId,
            name: "Geographe",
            detail: "City of Busselton, Western Australia, Australia",
            boundary: boundary,
            tiles: allHexes,
            visited: [],
            roads: [RoadLine(kind: .road, points: coords)]
        )
        let reveals: [WalkRecap.Reveal] = (0..<12).map { i in
            let c = coords[i % coords.count]
            let h = HexGrid.world.hex(containing: c)
            return WalkRecap.Reveal(place: cityId, hex: h, coordinate: c, at: Double(i + 1) / 13.0)
        }
        let secretEntry = LoreEntry(
            id: "kwilena-means-dolphin",
            title: "Kwilena Means Dolphin",
            body: "Story",
            category: "first-nations",
            place: LoreEntry.Place(name: "Kwilena Park", lat: -33.6322, lon: 115.3961),
            sticker: "Dolphin",
            sources: [],
            suburb: "Geographe"
        )
        return WalkRecap(
            walk: walk,
            route: coords,
            routeTimes: (0...15).map { Double($0 * 60) },
            reveals: reveals,
            secrets: [WalkRecap.Secret(entry: secretEntry, coordinate: coords[7], at: 0.5)],
            places: [WalkRecap.Place(id: cityId, name: "Geographe", before: 0.25, after: 0.30, newTiles: 12, tilesLeft: 140, detail: "Western Australia, Australia")],
            prediction: nil,
            isBest: false,
            before: [cityBefore],
            after: [cityBefore]
        )
    }

    @Test("RGBA maps can hide other layers only if every pixel is opaque")
    func checkMapOpacity() {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 5, height: 3), format: format)
        for solid in [true, false] {
            let image = renderer.image { context in
                UIColor.green.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 5, height: 3))
                if !solid { context.cgContext.clear(CGRect(x: 4, y: 2, width: 1, height: 1)) }
            }
            #expect(WalkVideoExporter.hasOpaquePixels(image) == solid)
        }
    }

    // On Tinker Desk set TEST_RUNNER_WALKIES_LIVE_MAPS=1 before xcodebuild test.
    @Test("Load satellite maps and create the actual shareable movie", .timeLimit(.minutes(2)),
          .enabled(if: ProcessInfo.processInfo.environment["WALKIES_LIVE_MAPS"] == "1"))
    func exportWithSatelliteMaps() async throws {
        let recap = makeRecap()
        let started = ContinuousClock.now
        let url = try await WalkVideoExporter.export(recap: recap, others: []) { update in
            print("Live export", started.duration(to: .now), update.stage, update.fraction)
        }
        defer { try? FileManager.default.removeItem(at: url) }
        try await verifyMovie(at: url, plan: WalkVideoPlan.make(recap: recap))
    }

    @Test("renderAndEncode completes without deadlocking and writes both H.264 video and AAC audio tracks", .timeLimit(.minutes(1)))
    func renderAndEncodeCompletesQuicklyWithVideoAndAudio() async throws {
        let recap = makeRecap()
        let plan = WalkVideoPlan.make(recap: recap)
        // Synthetic colored map layers matching plan.zoomStops (no network needed).
        let layers: [WalkVideoExporter.MapLayer] = plan.zoomStops.enumerated().map { idx, stop in
            let size = idx == plan.zoomStops.count - 1 ? CGSize(width: 1080, height: 1920) : CGSize(width: 540, height: 960)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let img = UIGraphicsImageRenderer(size: size, format: format).image { r in
                UIColor(red: 0.08, green: 0.32 + CGFloat(idx) * 0.06, blue: 0.38, alpha: 1).setFill()
                r.fill(CGRect(origin: .zero, size: size))
            }
            let wp = 256.0 * pow(2.0, stop.zoom)
            let halfW = (Double(WalkVideoPlan.width) * 0.55) / wp
            let halfH = (Double(WalkVideoPlan.height) * 0.55) / wp
            let cx = WalkVideoPlan.mercatorX(stop.center.lon)
            let cy = WalkVideoPlan.mercatorY(stop.center.lat)
            return WalkVideoExporter.MapLayer(zoom: stop.zoom, image: img, minX: cx - halfW, maxX: cx + halfW, minY: cy - halfH, maxY: cy + halfH)
        }

        let outURL = FileManager.default.temporaryDirectory.appendingPathComponent("walkies-timing-test-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: outURL) }

        let startedAt = Date()
        try WalkVideoExporter.renderAndEncode(
            recap: recap,
            others: [],
            plan: plan,
            layers: layers,
            options: WalkVideoExporter.Options(),
            appIcon: nil,
            appleLogo: nil,
            stickerImages: [:],
            outputURL: outURL,
            onProgress: { _ in }
        )
        let elapsed = Date().timeIntervalSince(startedAt)
        print("WalkVideoExportTimingTests: encoded \(plan.totalFrames) frames in \(String(format: "%.2f", elapsed))s")

        try await verifyMovie(at: outURL, plan: plan)
    }

    private func verifyMovie(at url: URL, plan: WalkVideoPlan) async throws {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        try #require(videoTracks.count == 1)
        try #require(audioTracks.count == 1)
        #expect(abs(duration - plan.totalDuration) < 0.35)
        let naturalSize = try await videoTracks[0].load(.naturalSize)
        #expect(Int(naturalSize.width) == WalkVideoPlan.width)
        #expect(Int(naturalSize.height) == WalkVideoPlan.height)

        // Compressed samples can arrive in decode order. Check every presentation
        // time so a dropped, duplicated or missing last frame fails the test.
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: videoTracks[0], outputSettings: nil)
        output.alwaysCopiesSampleData = false
        try #require(reader.canAdd(output))
        reader.add(output)
        try #require(reader.startReading())
        var ticks: [Int64] = []
        while let sample = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            ticks.append(CMTimeConvertScale(pts, timescale: CMTimeScale(WalkVideoPlan.fps), method: .default).value)
        }
        #expect(reader.status == .completed)
        // The compressed stream can include a constant reordering offset.
        // Check the playback origin on the track and spacing on the samples.
        let playbackRange = try await videoTracks[0].load(.timeRange)
        #expect(playbackRange.start == .zero)
        let first = try #require(ticks.min())
        let relativeTicks = ticks.sorted().map { $0 - first }
        #expect(relativeTicks == (0..<plan.totalFrames).map { Int64($0) })

        let vFormats = try await videoTracks[0].load(.formatDescriptions)
        let aFormats = try await audioTracks[0].load(.formatDescriptions)
        #expect(vFormats.first.map { CMFormatDescriptionGetMediaSubType($0) } == kCMVideoCodecType_H264)
        #expect(aFormats.first.map { CMFormatDescriptionGetMediaSubType($0) } == kAudioFormatMPEG4AAC)
    }
}
