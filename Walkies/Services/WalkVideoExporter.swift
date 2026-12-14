@preconcurrency import AVFoundation
import CoreGraphics
import CoreLocation
import CoreMedia
import CoreVideo
import Foundation
import MapKit
import UIKit

/// Renders a Walkies walk recap into a shareable 9:16 H.264 + AAC `.mp4` story video
/// completely on-device: sky-and-clouds logo intro, country-to-street satellite zoom,
/// clearing clouds, route & sparkles, secret sticker pop, separate top Walkies brand
/// banner, pure walk stats card, and Walkies' synthesized sound effects.
nonisolated enum WalkVideoExporter {
    enum ExportError: LocalizedError {
        case emptyRoute
        case mapSnapshotsUnavailable
        case writerFailed(String)

        var errorDescription: String? {
            switch self {
            case .emptyRoute:
                "This walk doesn't have enough GPS points to make a video."
            case .mapSnapshotsUnavailable:
                "Couldn't load the satellite map. Check your connection and try again."
            case .writerFailed(let detail):
                "Couldn't finish saving the video (\(detail))."
            }
        }
    }

    struct Progress: Sendable {
        /// 0...1 overall progress.
        let fraction: Double
        /// Plain status text shown in the sheet.
        let stage: String
    }

    struct Options: Sendable {
        var cloudTheme: String = "clouds.classic"
        var celebrationStyle: String = "celebration.confetti"
        var hideStartAndFinish: Bool = false
    }

    /// Snapshot paired with its exact measured Web Mercator extent so every zoom level
    /// aligns to the sub-pixel with the route and clouds at any latitude.
    struct MapLayer: @unchecked Sendable {
        let zoom: Double
        let image: UIImage
        /// Top-left and bottom-right corners in normalized Web Mercator [0, 1].
        let minX: Double
        let maxX: Double
        let minY: Double
        let maxY: Double
    }

    // MapKit can supply an opaque image in an RGBA container. Check it once
    // on the render thread, using the same 8-bit BGRA format as the movie.
    static func hasOpaquePixels(_ image: UIImage) -> Bool {
        guard let cg = image.cgImage, !cg.isMask else { return false }
        switch cg.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return true
        default: break
        }
        guard cg.bitsPerComponent <= 8,
              let ctx = CGContext(
                  data: nil, width: cg.width, height: cg.height,
                  bitsPerComponent: 8, bytesPerRow: cg.width * 4,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo
              ), let data = ctx.data else { return false }
        ctx.setBlendMode(.copy)
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        for pixel in 0..<(cg.width * cg.height) {
            if bytes[pixel * 4 + 3] != 255 { return false }
        }
        return true
    }

    private struct CloudHex {
        let revealTime: Double?
        let mercX: Double
        let mercY: Double
        let dx: Double
        let dy: Double
        let radiusMerc: Double
        let variant: Int
        let phase: Double
    }

    private struct RoadLineMerc {
        let isRoad: Bool
        let points: [(Double, Double)]
    }

    private struct IntroPuff {
        let x: Double
        let y: Double
        let size: Double
        let variant: Int
        let phase: Double
        let dirX: Double
        let dirY: Double
        let delay: Double
    }

    /// Exports `recap` to a temporary `.mp4` file and returns its URL.
    static func export(
        recap: WalkRecap,
        others: [City],
        options: Options = Options(),
        onProgress: @escaping @Sendable (Progress) -> Void
    ) async throws -> URL {
        let route = recap.route.isEmpty ? recap.walk.points.map(\.coordinate) : recap.route
        guard route.count >= 2 else { throw ExportError.emptyRoute }

        onProgress(Progress(fraction: 0.03, stage: "Preparing your walk…"))

        // Resolve a global place label if the walk didn't touch a saved suburb.
        let fallbackPlace: String?
        if recap.places.isEmpty {
            fallbackPlace = await reverseGeocodeLabel(for: route[route.count / 2])
        } else {
            fallbackPlace = nil
        }

        try Task.checkCancellation()
        let plan = WalkVideoPlan.make(recap: recap, fallbackPlaceLabel: fallbackPlace, hideStartAndFinish: options.hideStartAndFinish)

        // Fetch satellite snapshot pyramid in parallel (country/state -> street).
        onProgress(Progress(fraction: 0.08, stage: "Loading satellite maps…"))
        let layers = try await fetchSnapshotPyramid(stops: plan.zoomStops) { done, total in
            let f = 0.08 + 0.27 * (Double(done) / Double(max(1, total)))
            onProgress(Progress(fraction: f, stage: "Loading satellite maps…"))
        }
        guard !layers.isEmpty else { throw ExportError.mapSnapshotsUnavailable }
        try Task.checkCancellation()

        // Capture sticker art, app icon & SF Symbol on the main actor (UIImage asset lookup),
        // then do all heavy cloud prep, rendering, and encoding off the main thread.
        let (appIcon, appleLogo, stickerImages) = await MainActor.run { () -> (UIImage?, UIImage?, [String: UIImage]) in
            let icon = UIImage(named: "icon-app")
            let apple = UIImage(systemName: "apple.logo", withConfiguration: UIImage.SymbolConfiguration(pointSize: 32, weight: .semibold))?
                .withTintColor(UIColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 1), renderingMode: .alwaysOriginal)
            var map: [String: UIImage] = [:]
            for secret in recap.secrets {
                if let img = StickerImage.of(secret.entry) {
                    map[secret.entry.id] = img
                }
            }
            return (icon, apple, map)
        }

        onProgress(Progress(fraction: 0.36, stage: "Rendering video…"))

        // Clean up any stale exported clips older than 2 hours.
        cleanOldExports()

        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("walkies-walk-\(UUID().uuidString).mp4")

        let renderTask = Task.detached(priority: .userInitiated) {
            try renderAndEncode(
                recap: recap,
                others: others,
                plan: plan,
                layers: layers,
                options: options,
                appIcon: appIcon,
                appleLogo: appleLogo,
                stickerImages: stickerImages,
                outputURL: outputURL,
                onProgress: onProgress
            )
        }
        try await withTaskCancellationHandler {
            try await renderTask.value
            if Task.isCancelled {
                try? FileManager.default.removeItem(at: outputURL)
                throw CancellationError()
            }
        } onCancel: {
            renderTask.cancel()
        }

        onProgress(Progress(fraction: 1.0, stage: "Ready to share"))
        return outputURL
    }

    // MARK: Satellite pyramid

    private static func fetchSnapshotPyramid(
        stops: [WalkVideoPlan.ZoomStop],
        onStep: @escaping @Sendable (Int, Int) -> Void
    ) async throws -> [MapLayer] {
        let total = stops.count

        return try await withThrowingTaskGroup(of: MapLayer?.self) { group in
            for (idx, stop) in stops.enumerated() {
                group.addTask {
                    try Task.checkCancellation()
                    return await snapshotLayerWithTimeout(for: stop, fullResolution: idx == total - 1, timeoutSeconds: 12)
                }
            }
            var out: [MapLayer] = []
            var completed = 0
            for try await layer in group {
                try Task.checkCancellation()
                if let layer { out.append(layer) }
                completed += 1
                onStep(completed, total)
            }
            return out.sorted { $0.zoom < $1.zoom }
        }
    }

    @MainActor
    private static func snapshotLayerWithTimeout(
        for stop: WalkVideoPlan.ZoomStop,
        fullResolution: Bool,
        timeoutSeconds: Double
    ) async -> MapLayer? {
        let options = MKMapSnapshotter.Options()
        options.preferredConfiguration = MKImageryMapConfiguration(elevationStyle: .flat)
        // Fast-flying zoom dive stops render at half-res (540x960 = 4x fewer pixels for MapKit);
        // the hero walk stop renders at full 1080x1920.
        options.size = fullResolution
            ? CGSize(width: WalkVideoPlan.width, height: WalkVideoPlan.height)
            : CGSize(width: WalkVideoPlan.width / 2, height: WalkVideoPlan.height / 2)
        options.scale = 1.0
        options.region = MKCoordinateRegion(
            center: stop.center.cl,
            span: MKCoordinateSpan(latitudeDelta: stop.latSpan, longitudeDelta: stop.lonSpan)
        )

        return await WalkVideoSnapshot.fetchSnapshot(options: options, timeout: .seconds(timeoutSeconds)) { snapshot in
            let size = options.size
            let cPt = snapshot.point(for: stop.center.cl)
            let deltaLon = max(0.0002, min(15.0, stop.lonSpan * 0.25))
            let refLon = stop.center.lon + deltaLon > 179.5 ? (stop.center.lon - deltaLon) : (stop.center.lon + deltaLon)
            let refCoord = CLLocationCoordinate2D(latitude: stop.center.lat, longitude: refLon)
            let rPt = snapshot.point(for: refCoord)
            let cMercX = WalkVideoPlan.mercatorX(stop.center.lon)
            let cMercY = WalkVideoPlan.mercatorY(stop.center.lat)
            let rMercX = WalkVideoPlan.mercatorX(refCoord.longitude)
            let dPx = abs(Double(rPt.x - cPt.x))
            let dMerc = abs(rMercX - cMercX)
            guard dPx > 1, dMerc > 0 else { return nil }
            let pxPerMerc = dPx / dMerc
            let minX = cMercX - Double(cPt.x) / pxPerMerc
            let maxX = cMercX + (Double(size.width) - Double(cPt.x)) / pxPerMerc
            let minY = cMercY - Double(cPt.y) / pxPerMerc
            let maxY = cMercY + (Double(size.height) - Double(cPt.y)) / pxPerMerc
            return MapLayer(zoom: stop.zoom, image: snapshot.image, minX: minX, maxX: maxX, minY: minY, maxY: maxY)
        }
    }

    @MainActor
    private static func reverseGeocodeLabel(for coordinate: Coordinate) async -> String? {
        let geocoder = CLGeocoder()
        let location = CLLocation(latitude: coordinate.lat, longitude: coordinate.lon)
        return await WalkVideoSnapshot.waitForMap(timeout: .seconds(4)) { complete in
            geocoder.reverseGeocodeLocation(location) { places, _ in
                let label = places?.first.flatMap(formatPlaceLabel)
                Task { @MainActor in complete(label) }
            }
        } cancel: {
            geocoder.cancelGeocode()
        }
    }

    private static func formatPlaceLabel(_ placemark: CLPlacemark) -> String? {
        let locality = placemark.subLocality ?? placemark.locality ?? placemark.name ?? ""
        let parts = [placemark.administrativeArea, placemark.country].compactMap { $0 }.filter { !$0.isEmpty }
        let formatted = WalkVideoPlan.formatGlobalPlace(name: locality, detail: parts.joined(separator: ", "))
        return formatted.isEmpty ? nil : formatted
    }

    private static func cleanOldExports() {
        let dir = FileManager.default.temporaryDirectory
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let cutoff = Date().addingTimeInterval(-7200)
        for file in files where file.lastPathComponent.hasPrefix("walkies-walk-") && file.pathExtension == "mp4" {
            if let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate, date < cutoff {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    // MARK: Frame rendering + H.264/AAC encoding

    // One canvas per concurrent draw. The writer owns all canvases except
    // during concurrentPerform, when iteration i exclusively owns canvas i.
    private final class FrameCanvas: @unchecked Sendable {
        let clouds: CGContext
        var buffer: CVPixelBuffer?
        var finale: UIImage?

        init() throws {
            let width = WalkVideoPlan.width / 2
            let height = WalkVideoPlan.height / 2
            guard let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo
            ) else { throw ExportError.writerFailed("cloud context alloc failed") }
            clouds = context
        }

        func prepareBuffer(from pool: CVPixelBufferPool) -> Bool {
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess && buffer != nil
        }

        func drawFramePixels(_ draw: (CGContext) -> Void) {
            guard let pixels = buffer, CVPixelBufferLockBaseAddress(pixels, []) == kCVReturnSuccess else {
                buffer = nil
                return
            }
            defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
            guard let base = CVPixelBufferGetBaseAddress(pixels),
                  let ctx = CGContext(
                      data: base, width: WalkVideoPlan.width, height: WalkVideoPlan.height,
                      bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixels),
                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo
                  ) else {
                buffer = nil
                return
            }
            ctx.translateBy(x: 0, y: CGFloat(WalkVideoPlan.height))
            ctx.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(ctx)
            defer { UIGraphicsPopContext() }
            draw(ctx)
        }
    }

    private static let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

    static func renderAndEncode(
        recap: WalkRecap,
        others: [City],
        plan: WalkVideoPlan,
        layers: [MapLayer],
        options: Options,
        appIcon: UIImage?,
        appleLogo: UIImage?,
        stickerImages: [String: UIImage],
        outputURL: URL,
        onProgress: @escaping @Sendable (Progress) -> Void
    ) throws {
        let width = WalkVideoPlan.width
        let height = WalkVideoPlan.height
        let fps = WalkVideoPlan.fps

        try Task.checkCancellation()
        // Compute visible geographic envelope at finale zoom (+ generous margin) so distant
        // suburbs, off-screen hexes, and off-screen dashed roads are culled once up front.
        let finWorldPx = 256.0 * pow(2.0, plan.zFinale)
        let visHalfMercX = (Double(width) * 1.4) / finWorldPx
        let visHalfMercY = (Double(height) * 1.4) / finWorldPx

        func mercatorBoxOverlapsVisible(west: Double, east: Double, south: Double, north: Double) -> Bool {
            let minY = WalkVideoPlan.mercatorY(north)
            let maxY = WalkVideoPlan.mercatorY(south)
            guard maxY >= plan.walkMercatorY - visHalfMercY && minY <= plan.walkMercatorY + visHalfMercY else { return false }
            let cx = WalkVideoPlan.mercatorX((west + east) / 2.0)
            let halfSpan = max(0.0, (east - west) / 720.0)
            return abs(WalkVideoPlan.shortestMercatorDeltaX(cx, from: plan.walkMercatorX)) <= visHalfMercX + halfSpan
        }

        let mapLayers = layers.map { (map: $0, opaque: hasOpaquePixels($0.image)) }
        let touchedIDs = Set(recap.before.map(\.id))
        let untouchedOthers = others.filter { city in
            guard !touchedIDs.contains(city.id) else { return false }
            let b = city.boundary.bounds
            return mercatorBoxOverlapsVisible(west: b.west, east: b.east, south: b.south, north: b.north)
        }
        let beforeField = CloudField(cities: untouchedOthers + recap.before)
        let fullSprites = CloudSprites.sprites(for: options.cloudTheme)

        var revealTimes: [Hex: Double] = [:]
        for tr in plan.timedReveals {
            revealTimes[tr.reveal.hex] = tr.time
        }

        // Cull puffs, pre-clearings, and roads to the visible envelope around the walk.
        let worldSize = MKMapSize.world.width
        func inVisibleMerc(_ mx: Double, _ my: Double) -> Bool {
            abs(WalkVideoPlan.shortestMercatorDeltaX(mx, from: plan.walkMercatorX)) <= visHalfMercX
                && abs(my - plan.walkMercatorY) <= visHalfMercY
        }

        var cloudHexes: [CloudHex] = beforeField.puffs.compactMap { puff in
            let mx = puff.centre.x / worldSize
            let my = puff.centre.y / worldSize
            guard inVisibleMerc(mx, my) else { return nil }
            var rng = SplitMix64(seed: UInt64(bitPattern: Int64(CloudField.hash(puff.tile.hex))))
            let radMerc = puff.radius / worldSize
            return CloudHex(
                revealTime: revealTimes[puff.tile.hex],
                mercX: mx,
                mercY: my,
                dx: (rng.unit() - 0.5) * 0.25 * radMerc,
                dy: (rng.unit() - 0.5) * 0.25 * radMerc,
                radiusMerc: radMerc,
                variant: puff.variant % max(1, fullSprites.tops.count),
                phase: puff.phase
            )
        }
        var preClearings: [(x: Double, y: Double, r: Double)] = []
        for clearing in beforeField.clearings {
            let mx = clearing.centre.x / worldSize
            let my = clearing.centre.y / worldSize
            guard inVisibleMerc(mx, my) else { continue }
            let coord = Coordinate(
                lat: WalkVideoPlan.lat(fromMercatorY: my),
                lon: WalkVideoPlan.lon(fromMercatorX: mx)
            )
            if !plan.privacyMasks.isEmpty, plan.isMasked(coord, paddingMeters: 75) {
                var rng = SplitMix64(seed: UInt64(bitPattern: Int64(CloudField.hash(clearing.tile.hex))))
                let radMerc = (clearing.radius / CloudField.clearing * CloudField.spread) / worldSize
                cloudHexes.append(CloudHex(
                    revealTime: nil,  // Keep privacy masks covered throughout the movie.
                    mercX: mx,
                    mercY: my,
                    dx: (rng.unit() - 0.5) * 0.25 * radMerc,
                    dy: (rng.unit() - 0.5) * 0.25 * radMerc,
                    radiusMerc: radMerc,
                    variant: Int(rng.next() % UInt64(max(1, fullSprites.tops.count))),
                    phase: rng.unit() * 2.0 * .pi
                ))
            } else {
                preClearings.append((mx, my, clearing.radius / worldSize))
            }
        }
        let roadLines: [RoadLineMerc] = beforeField.lines.compactMap { line in
            guard line.kind == .road, line.points.count >= 2 else { return nil }
            let pts = line.points.map { ($0.x / worldSize, $0.y / worldSize) }
            // Keep any road whose segment bounding box intersects the visible envelope.
            var intersects = false
            for i in 1..<pts.count {
                let dx0 = WalkVideoPlan.shortestMercatorDeltaX(pts[i - 1].0, from: plan.walkMercatorX)
                let dx1 = WalkVideoPlan.shortestMercatorDeltaX(pts[i].0, from: plan.walkMercatorX)
                let y0 = pts[i - 1].1 - plan.walkMercatorY
                let y1 = pts[i].1 - plan.walkMercatorY
                if max(dx0, dx1) >= -visHalfMercX && min(dx0, dx1) <= visHalfMercX
                    && max(y0, y1) >= -visHalfMercY && min(y0, y1) <= visHalfMercY
                {
                    intersects = true
                    break
                }
            }
            return intersects ? RoadLineMerc(isRoad: true, points: pts) : nil
        }

        // Precompute route in Web Mercator + cumulative arc lengths + privacy mask flags once.
        let routeMerc: [(Double, Double)] = plan.route.map { (WalkVideoPlan.mercatorX($0.lon), WalkVideoPlan.mercatorY($0.lat)) }
        let routeMasked: [Bool] = plan.privacyMasks.isEmpty ? [] : plan.route.map { plan.isMasked($0) }
        var cumDist = [Double](repeating: 0, count: routeMerc.count)
        for i in 1..<routeMerc.count {
            let dx = WalkVideoPlan.shortestMercatorDeltaX(routeMerc[i].0, from: routeMerc[i - 1].0)
            let dy = routeMerc[i].1 - routeMerc[i - 1].1
            cumDist[i] = cumDist[i - 1] + hypot(dx, dy)
        }
        let totalMercLen = cumDist.last ?? 0
        let introPuffs = makeIntroPuffs()

        // Keep PCM ready so audio can advance whenever AVAssetWriter requests it.
        try Task.checkCancellation()
        let pcm = WalkVideoAudio.synthesize(plan: plan)
        let audioFormat = try makeAudioFormatDescription()
        let totalAudioFrames = pcm.count / WalkVideoAudio.channels

        // Each additional canvas costs ~10 MB for BGRA pixels and half-size clouds.
        let canvases = [try FrameCanvas()] + (0..<2).compactMap { _ in try? FrameCanvas() }
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 6_500_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalKey: fps * 2,
            ],
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false

        let pixelAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: pixelAttrs)
        guard writer.canAdd(videoInput) else { throw ExportError.writerFailed("cannot add video track") }
        writer.add(videoInput)

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: WalkVideoAudio.sampleRate,
            AVNumberOfChannelsKey: WalkVideoAudio.channels,
            AVEncoderBitRateKey: 192_000,
        ]
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        audioInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(audioInput) else { throw ExportError.writerFailed("cannot add audio track") }
        writer.add(audioInput)

        func discardUnfinishedMovie() {
            // Called only on the way out. Hand the writer to this work item
            // exclusively so a slow cancel cannot keep the share sheet waiting.
            let cleanup = DispatchWorkItem {
                if writer.status == .writing { writer.cancelWriting() }
                try? FileManager.default.removeItem(at: outputURL)
            }
            DispatchQueue.global(qos: .utility).async(execute: cleanup)
        }
        guard writer.startWriting() else {
            discardUnfinishedMovie()
            throw ExportError.writerFailed(writer.error?.localizedDescription ?? "startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)

        // Use pre-cached 96px mip sprites for fast half-res map clouds, and full-res sprites for the big intro puffs.
        let sprites = fullSprites.level(for: 96, on: canvases[0].clouds)
        let baseSprites = sprites.bases.map { UIImage(cgImage: $0) }
        let topSprites = sprites.tops.map { UIImage(cgImage: $0) }
        let shadowSprites = sprites.shadows.map { UIImage(cgImage: $0) }
        let eraserSprite = UIImage(cgImage: sprites.eraser)
        let introBaseSprites = fullSprites.bases.map { UIImage(cgImage: $0) }
        let introTopSprites = fullSprites.tops.map { UIImage(cgImage: $0) }

        let totalFrames = plan.totalFrames
        guard let pool = adaptor.pixelBufferPool else {
            discardUnfinishedMovie()
            throw ExportError.writerFailed("pixel buffer pool unavailable")
        }

        let audioChunkFrames = 4096
        func writeAudioChunk(_ chunk: Int) throws {
            let offset = chunk * audioChunkFrames
            let frames = min(audioChunkFrames, totalAudioFrames - offset)
            let sb = try makeAudioSampleBuffer(pcm: pcm, offsetFrames: offset, frameCount: frames, format: audioFormat)
            guard audioInput.append(sb) else {
                throw ExportError.writerFailed(writer.error?.localizedDescription ?? "append audio failed")
            }
        }

        // Once the finale camera settles and all reveals finish, cache the static map+clouds+route
        // backdrop so the last ~80 frames don't re-bake clouds every frame.
        var cachedFinaleBg: UIImage?
        let finaleCacheTime = plan.walkEnd + 0.90
        let firstFinaleFrame = (0..<totalFrames).first { Double($0) / Double(fps) >= finaleCacheTime } ?? totalFrames
        var pending: ArraySlice<FrameCanvas> = []

        func checkWriter() throws {
            if writer.status != .writing {
                throw ExportError.writerFailed(writer.error?.localizedDescription ?? "writer stopped")
            }
        }

        func prepareVideoFrame(_ frame: Int) throws {
            guard pending.isEmpty else { return }
            // End a batch on the first settled frame. Only that draw captures
            // the backdrop. Subsequent batches all read the same frozen image.
            let end = frame <= firstFinaleFrame ? min(totalFrames, firstFinaleFrame + 1) : totalFrames
            var count = 0
            for canvas in canvases.prefix(end - frame) {
                // Extra buffers are optional under memory pressure.
                guard canvas.prepareBuffer(from: pool) else { break }
                canvas.finale = cachedFinaleBg
                count += 1
            }
            guard count > 0 else { throw ExportError.writerFailed("pixel buffer creation failed") }
            let batch = canvases.prefix(count)
            DispatchQueue.concurrentPerform(iterations: batch.count) { [cloudHexes, preClearings, cumDist] offset in
                autoreleasepool {
                    let canvas = batch[offset]
                    canvas.drawFramePixels { ctx in
                        drawFrame(
                            t: Double(frame + offset) / Double(fps),
                            ctx: ctx,
                            cloudCtx: canvas.clouds,
                            recap: recap,
                            plan: plan,
                            layers: mapLayers,
                            cloudHexes: cloudHexes,
                            preClearings: preClearings,
                            roadLines: roadLines,
                            routeMerc: routeMerc,
                            routeMasked: routeMasked,
                            cumDist: cumDist,
                            totalMercLen: totalMercLen,
                            baseSprites: baseSprites,
                            topSprites: topSprites,
                            shadowSprites: shadowSprites,
                            eraserSprite: eraserSprite,
                            introBaseSprites: introBaseSprites,
                            introTopSprites: introTopSprites,
                            introPuffs: introPuffs,
                            appIcon: appIcon,
                            appleLogo: appleLogo,
                            stickerImages: stickerImages,
                            celebrationStyle: options.celebrationStyle,
                            cachedFinaleBg: &canvas.finale,
                            finaleCacheTime: finaleCacheTime
                        )
                    }
                }
            }
            try Task.checkCancellation()
            // A later draw can still fail to lock its buffer. Submit the
            // complete prefix, then retry from the first missing frame.
            pending = batch.prefix { $0.buffer != nil }
            for unused in batch.dropFirst(pending.count) {
                unused.buffer = nil
                unused.finale = nil
            }
            guard let last = pending.last else {
                throw ExportError.writerFailed("could not draw frame \(frame)")
            }
            cachedFinaleBg = last.finale
        }

        func writeVideoFrame(_ frame: Int) throws {
            guard let canvas = pending.popFirst(), let pb = canvas.buffer else {
                throw ExportError.writerFailed("could not draw frame \(frame)")
            }
            canvas.buffer = nil
            let pts = CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps))
            if !adaptor.append(pb, withPresentationTime: pts) {
                throw ExportError.writerFailed(writer.error?.localizedDescription ?? "append frame \(frame) failed")
            }

            if frame % 8 == 0 || frame == totalFrames - 1 {
                let f = 0.36 + 0.58 * (Double(frame + 1) / Double(totalFrames))
                onProgress(Progress(fraction: f, stage: "Rendering video…"))
            }
        }
        do {
            try WalkVideoWriterWait.writeTracks(
                videoFrames: totalFrames, audioChunks: (totalAudioFrames + audioChunkFrames - 1) / audioChunkFrames,
                prepareVideo: prepareVideoFrame,
                canWriteVideo: { videoInput.isReadyForMoreMediaData },
                canWriteAudio: { audioInput.isReadyForMoreMediaData },
                writeVideo: writeVideoFrame, writeAudio: writeAudioChunk,
                finishVideo: { videoInput.markAsFinished() }, finishAudio: { audioInput.markAsFinished() },
                checkWriter: checkWriter
            )
            try Task.checkCancellation()
        } catch {
            discardUnfinishedMovie()
            throw error
        }

        onProgress(Progress(fraction: 0.96, stage: "Saving video…"))
        let saving = DispatchGroup()
        saving.enter()
        writer.finishWriting { saving.leave() }
        do {
            try WalkVideoWriterWait.waitUntilReady({
                saving.wait(timeout: .now() + .milliseconds(50)) == .success
            }, whileWaiting: {})
        } catch {
            // Once finishing, let the completion own cleanup even if the UI has moved on.
            saving.notify(queue: .global(qos: .utility)) {
                try? FileManager.default.removeItem(at: outputURL)
            }
            throw error
        }

        if writer.status != .completed {
            try? FileManager.default.removeItem(at: outputURL)
            throw ExportError.writerFailed(writer.error?.localizedDescription ?? "finishWriting status \(writer.status.rawValue)")
        }
    }

    private static func makeAudioFormatDescription() throws -> CMAudioFormatDescription {
        let channels = WalkVideoAudio.channels
        let sampleRate = WalkVideoAudio.sampleRate
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(channels * MemoryLayout<Int16>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(channels * MemoryLayout<Int16>.size),
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var formatDesc: CMAudioFormatDescription?
        let fmtStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )
        guard fmtStatus == noErr, let audioFormat = formatDesc else {
            throw ExportError.writerFailed("audio format description failed")
        }
        return audioFormat
    }

    private static func makeAudioSampleBuffer(
        pcm: [Int16],
        offsetFrames: Int,
        frameCount: Int,
        format: CMAudioFormatDescription
    ) throws -> CMSampleBuffer {
        let channels = WalkVideoAudio.channels
        let sampleRate = WalkVideoAudio.sampleRate
        let byteCount = frameCount * channels * MemoryLayout<Int16>.size

        var blockBuffer: CMBlockBuffer?
        let bStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard bStatus == kCMBlockBufferNoErr, let block = blockBuffer else {
            throw ExportError.writerFailed("audio block buffer failed")
        }

        let startSample = offsetFrames * channels
        let copyStatus = pcm.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.advanced(by: startSample * MemoryLayout<Int16>.size) else { return OSStatus(-1) }
            return CMBlockBufferReplaceDataBytes(with: ptr, blockBuffer: block, offsetIntoDestination: 0, dataLength: byteCount)
        }
        guard copyStatus == kCMBlockBufferNoErr else {
            throw ExportError.writerFailed("audio copy failed")
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: CMTime(value: CMTimeValue(offsetFrames), timescale: CMTimeScale(sampleRate)),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let sStatus = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: format,
            sampleCount: frameCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard sStatus == noErr, let sb = sampleBuffer else {
            throw ExportError.writerFailed("audio sample buffer failed")
        }
        return sb
    }

    // MARK: Per-frame compositing

    private static func makeIntroPuffs() -> [IntroPuff] {
        var rng = SplitMix64(seed: 202_612)
        var out: [IntroPuff] = []
        let w = Double(WalkVideoPlan.width), h = Double(WalkVideoPlan.height)
        for row in 0..<7 {
            for col in 0..<5 {
                let bx = -60.0 + Double(col) * 300.0 + (rng.unit() - 0.5) * 140.0
                let by = -60.0 + Double(row) * 330.0 + (rng.unit() - 0.5) * 130.0
                let dx = bx - w / 2.0
                let dy = by - h / 2.0
                let len = max(1.0, hypot(dx, dy))
                let dirX = (dx >= 0 ? 1.0 : -1.0) * (0.7 + 0.5 * abs(dx) / (w / 2.0))
                let dirY = (dy / len) * 0.45
                out.append(IntroPuff(
                    x: bx, y: by,
                    size: 470.0 + rng.unit() * 270.0,
                    variant: Int(rng.next() % UInt64(CloudSprites.count)),
                    phase: rng.unit() * 2.0 * .pi,
                    dirX: dirX, dirY: dirY,
                    delay: rng.unit() * 0.14
                ))
            }
        }
        return out
    }

    private static func drawFrame(
        t: Double,
        ctx: CGContext,
        cloudCtx: CGContext,
        recap: WalkRecap,
        plan: WalkVideoPlan,
        layers: [(map: MapLayer, opaque: Bool)],
        cloudHexes: [CloudHex],
        preClearings: [(x: Double, y: Double, r: Double)],
        roadLines: [RoadLineMerc],
        routeMerc: [(Double, Double)],
        routeMasked: [Bool],
        cumDist: [Double],
        totalMercLen: Double,
        baseSprites: [UIImage],
        topSprites: [UIImage],
        shadowSprites: [UIImage],
        eraserSprite: UIImage,
        introBaseSprites: [UIImage],
        introTopSprites: [UIImage],
        introPuffs: [IntroPuff],
        appIcon: UIImage?,
        appleLogo: UIImage?,
        stickerImages: [String: UIImage],
        celebrationStyle: String,
        cachedFinaleBg: inout UIImage?,
        finaleCacheTime: Double
    ) {
        let W = CGFloat(WalkVideoPlan.width)
        let H = CGFloat(WalkVideoPlan.height)
        let cam = plan.camera(at: t, widestMapZoom: layers.first?.map.zoom)
        let progress = plan.routeProgress(at: t)

        // Skip drawing the underlying map & clouds while the intro sky curtain is 100% opaque.
        let introOpaque = t < plan.introPartStart - 0.02
        if !introOpaque {
            if t >= finaleCacheTime, let cached = cachedFinaleBg {
                cached.draw(in: CGRect(x: 0, y: 0, width: W, height: H))
            } else {
                // Work from the closest view out. Once an opaque map covers
                // every pixel, drawing the wider views underneath is wasted work.
                let viewport = CGRect(x: 0, y: 0, width: W, height: H)
                var visible: [(image: UIImage, rect: CGRect, alpha: CGFloat)] = []
                var needsOcean = true
                for idx in layers.indices.reversed() {
                    let (layer, opaque) = layers[idx]
                    let centerMercX = WalkVideoPlan.wrapMercatorX((layer.minX + layer.maxX) / 2.0)
                    let spanW = (layer.maxX - layer.minX) * cam.worldPixels
                    let pCenter = cam.screenPoint(mercatorX: centerMercX, mercatorY: layer.minY)
                    let pBottom = cam.screenPoint(mercatorX: centerMercX, mercatorY: layer.maxY)
                    let rect = CGRect(x: pCenter.x - spanW / 2.0, y: pCenter.y, width: spanW, height: pBottom.y - pCenter.y)
                    guard rect.width > 80, rect.height > 80 else { continue }
                    let isCoarsest = idx == 0
                    let isFinest = idx == layers.count - 1
                    let coversScreen = rect.minX <= 4 && rect.minY <= 4 && rect.maxX >= W - 4 && rect.maxY >= H - 4
                    if !isCoarsest && !isFinest && !coversScreen { continue }
                    let alpha: Double
                    if isCoarsest {
                        alpha = 1.0
                    } else {
                        let prevZoom = layers[idx - 1].map.zoom
                        let start = isFinest ? (layer.zoom - 1.2) : (prevZoom + (layer.zoom - prevZoom) * 0.55)
                        alpha = WalkVideoPlan.clamp((cam.zoom - start) / 0.65, 0.0, 1.0)
                    }
                    guard alpha > 0.01 else { continue }
                    visible.append((layer.image, rect, CGFloat(alpha)))
                    // The 4px allowance above is for transitions only.
                    if alpha == 1, rect.contains(viewport), opaque {
                        needsOcean = false
                        break
                    }
                }
                if needsOcean {
                    ctx.setFillColor(UIColor(red: 0.05, green: 0.16, blue: 0.19, alpha: 1).cgColor)
                    ctx.fill(viewport)
                }
                for layer in visible.reversed() {
                    layer.image.draw(in: layer.rect, blendMode: .normal, alpha: layer.alpha)
                }

                // 2. Walkies 2-pass cloud blanket (half-res offscreen canvas for 4x speed!).
                let cloudAlpha = WalkVideoPlan.clamp((cam.zoom - (plan.zWalk - 4.2)) / 1.4, 0.0, 1.0)
                if cloudAlpha > 0.01, !cloudHexes.isEmpty {
                    drawClouds(
                        t: t,
                        cam: cam,
                        dest: ctx,
                        cloudCtx: cloudCtx,
                        alpha: cloudAlpha,
                        cloudHexes: cloudHexes,
                        preClearings: preClearings,
                        roadLines: roadLines,
                        plan: plan,
                        baseSprites: baseSprites,
                        topSprites: topSprites,
                        shadowSprites: shadowSprites,
                        eraserSprite: eraserSprite
                    )
                }

                // 2b. High-altitude pulsing orange Walkies hex beacon + place label during country/state dive.
                if cam.zoom < plan.zWalk - 2.3, t > plan.introPartStart {
                    let fadeIn = WalkVideoPlan.clamp((t - (plan.introPartStart + 0.12)) / 0.35, 0.0, 1.0)
                    let fadeOut = 1.0 - WalkVideoPlan.clamp((cam.zoom - (plan.zWalk - 3.9)) / 1.4, 0.0, 1.0)
                    let ba = fadeIn * fadeOut
                    if ba > 0.01 {
                        let pt = cam.screenPoint(mercatorX: plan.walkMercatorX, mercatorY: plan.walkMercatorY)
                        drawHighAltitudeBeacon(ctx: ctx, at: CGPoint(x: pt.x, y: pt.y), label: plan.placeTitle, t: t, alpha: ba)
                    }
                }

                // 3. Walkies 3-layer route + walker head dot + sparkle bursts + found secret pins.
                if progress > 0.001, routeMerc.count >= 2 {
                    drawRoute(ctx: ctx, cam: cam, plan: plan, routeMerc: routeMerc, routeMasked: routeMasked, cumDist: cumDist, totalMercLen: totalMercLen, progress: progress, t: t, walkEnd: plan.walkEnd)
                }

                // Orange star pins on map where secrets were found.
                for ts in plan.timedSecrets where t >= ts.end - 0.15 {
                    let pinScale = WalkVideoPlan.springOut((t - (ts.end - 0.15)) / 0.4)
                    let pt = cam.screenPoint(for: ts.secret.coordinate)
                    drawSecretMapPin(ctx: ctx, at: CGPoint(x: pt.x, y: pt.y), scale: pinScale)
                }

                // 4. Gentle top & bottom vignette so cream pills & brand banner stay crisp.
                drawVignette(ctx: ctx, width: W, height: H)

                if t >= finaleCacheTime, cachedFinaleBg == nil, let snap = ctx.makeImage() {
                    cachedFinaleBg = UIImage(cgImage: snap)
                }
            }
        }

        // Sparkle bursts + tile count (computed outside cache so counts stay exact).
        var tilesShown = 0
        var lastPopAge = 99.0
        for (idx, tr) in plan.timedReveals.enumerated() where t >= tr.time {
            tilesShown += 1
            let age = t - tr.time
            if age < lastPopAge { lastPopAge = age }
            if !introOpaque, age < 0.9 {
                let pt = cam.screenPoint(for: tr.reveal.coordinate)
                drawSparkleBurst(ctx: ctx, at: CGPoint(x: pt.x, y: pt.y), age: age, seed: UInt64(idx + 1))
            }
        }

        // 5. Live walk HUD (enters as zoom lands, exits before finale brand banner).
        let hudIn = WalkVideoPlan.springOut(WalkVideoPlan.clamp((t - (plan.walkStart - 0.35)) / 0.45, 0.0, 1.0))
        let hudInOp = WalkVideoPlan.clamp((t - (plan.walkStart - 0.35)) / 0.25, 0.0, 1.0)
        let hudOutOp = 1.0 - WalkVideoPlan.easeOutCubic(WalkVideoPlan.clamp((t - (plan.walkEnd - 0.05)) / 0.30, 0.0, 1.0))
        let hudOp = hudInOp * hudOutOp
        if hudOp > 0.01 {
            let liftY = (1.0 - hudIn) * -28.0 - (1.0 - hudOutOp) * 20.0
            drawTopLiveHUD(
                ctx: ctx,
                placeTitle: plan.placeTitle,
                tilesShown: tilesShown,
                lastPopAge: lastPopAge,
                elapsed: recap.elapsed(at: progress),
                liftY: liftY,
                alpha: hudOp
            )
            drawBottomWatermark(ctx: ctx, appIcon: appIcon, alpha: hudOp)
        }

        // 6. Mid-walk Secret Found overlay.
        if let active = plan.activeSecret(at: t) {
            drawSecretPopOverlay(
                ctx: ctx,
                secret: active,
                sticker: stickerImages[active.secret.entry.id],
                t: t
            )
        }

        // 7. Finale: separate top dark-ink Walkies brand banner + bottom pure stats card.
        if t >= plan.walkEnd + 0.12 {
            let finAge = t - (plan.walkEnd + 0.12)
            drawFinaleTopBrandBanner(ctx: ctx, appIcon: appIcon, appleLogo: appleLogo, finAge: finAge)
            drawFinaleStatsCard(ctx: ctx, recap: recap, plan: plan, stickerImages: stickerImages, finAge: finAge)
        }

        // 8. Intro sky-and-parting-clouds curtain + Walkies logo.
        let partEnd = plan.introPartStart + 0.82
        if t < partEnd {
            drawIntroCurtain(
                ctx: ctx,
                t: t,
                plan: plan,
                introPuffs: introPuffs,
                baseSprites: introBaseSprites,
                topSprites: introTopSprites,
                appIcon: appIcon
            )
        }

        // 9. Celebratory bursts (confetti / bubbles / fireworks) on top of everything.
        for (i, ts) in plan.timedSecrets.enumerated() where t >= ts.start && t < ts.start + 2.4 {
            drawCelebrationBurst(ctx: ctx, style: celebrationStyle, age: t - ts.start, seed: UInt64(i + 1) &* 7919)
        }
        if t >= plan.walkEnd + 0.15 && t < plan.walkEnd + 2.55 {
            drawCelebrationBurst(ctx: ctx, style: celebrationStyle, age: t - (plan.walkEnd + 0.15), seed: 42_791)
        }
    }

    // MARK: Clouds

    private static func drawClouds(
        t: Double,
        cam: WalkVideoPlan.CameraState,
        dest: CGContext,
        cloudCtx: CGContext,
        alpha: Double,
        cloudHexes: [CloudHex],
        preClearings: [(x: Double, y: Double, r: Double)],
        roadLines: [RoadLineMerc],
        plan: WalkVideoPlan,
        baseSprites: [UIImage],
        topSprites: [UIImage],
        shadowSprites: [UIImage],
        eraserSprite: UIImage
    ) {
        let W = CGFloat(WalkVideoPlan.width)
        let H = CGFloat(WalkVideoPlan.height)
        let cw = CGFloat(cloudCtx.width)
        let ch = CGFloat(cloudCtx.height)
        let sx = cw / W
        let sy = ch / H
        let wp = cam.worldPixels
        let revealDur = 0.78

        cloudCtx.saveGState()
        cloudCtx.clear(CGRect(x: 0, y: 0, width: cw, height: ch))
        cloudCtx.translateBy(x: 0, y: ch)
        cloudCtx.scaleBy(x: sx, y: -sy)
        UIGraphicsPushContext(cloudCtx)

        struct Placed { let variant: Int; let rect: CGRect; let fade: CGFloat }
        var placed: [Placed] = []
        placed.reserveCapacity(cloudHexes.count)

        for h in cloudHexes {
            var fade = 1.0
            var expand = 1.0
            if let revT = h.revealTime, t >= revT {
                let age = t - revT
                if age >= revealDur { continue }
                let e = WalkVideoPlan.easeOutCubic(age / revealDur)
                fade = 1.0 - e
                expand = 1.0 + 0.52 * e
            }
            let pt = cam.screenPoint(mercatorX: h.mercX + h.dx, mercatorY: h.mercY + h.dy)
            let rad = h.radiusMerc * wp * expand
            if pt.x + rad < -80 || pt.x - rad > Double(W) + 80 || pt.y + rad < -80 || pt.y - rad > Double(H) + 80 { continue }
            let driftX = sin(t * 0.55 + h.phase) * 0.05 * rad
            let driftY = cos(t * 0.45 + h.phase * 1.7) * 0.045 * rad
            let swell = 1.0 + 0.035 * sin(t * 0.75 + h.phase * 2.3)
            let size = rad * 2.1 * swell
            let rect = CGRect(x: pt.x + driftX - size / 2.0, y: pt.y + driftY - size / 2.0, width: size, height: size)
            placed.append(Placed(variant: h.variant, rect: rect, fade: CGFloat(fade)))
        }

        // Pass 1: Shadows + undersides.
        for p in placed {
            let shadowRect = p.rect.offsetBy(dx: p.rect.width * 0.12, dy: p.rect.height * 0.14)
            shadowSprites[p.variant].draw(in: shadowRect, blendMode: .normal, alpha: p.fade * 0.65)
        }
        for p in placed {
            baseSprites[p.variant].draw(in: p.rect, blendMode: .normal, alpha: p.fade)
        }
        // Pass 2: Sunlit tops.
        for p in placed {
            topSprites[p.variant].draw(in: p.rect, blendMode: .normal, alpha: p.fade)
        }

        // Pass 3: Faint dashed hidden streets clipped to clouds, strictly culled to screen bounds.
        let roadAlpha = 0.34 * WalkVideoPlan.clamp((cam.zoom - (plan.zWalk - 2.0)) / 1.2, 0.0, 1.0)
        if roadAlpha > 0.01, !roadLines.isEmpty {
            let screenBox = CGRect(x: -40, y: -40, width: W + 80, height: H + 80)
            cloudCtx.saveGState()
            cloudCtx.setBlendMode(.sourceAtop)
            cloudCtx.setStrokeColor(UIColor(red: 0.36, green: 0.45, blue: 0.6, alpha: roadAlpha).cgColor)
            cloudCtx.setLineCap(.round)
            cloudCtx.setLineWidth(3.2)
            cloudCtx.setLineDash(phase: 0, lengths: [12, 14])
            var segCount = 0
            for road in roadLines where road.isRoad {
                var prev: CGPoint?
                for pt in road.points {
                    let s = cam.screenPoint(mercatorX: pt.0, mercatorY: pt.1)
                    let cur = CGPoint(x: s.x, y: s.y)
                    if let p = prev {
                        let segRect = CGRect(x: min(p.x, cur.x), y: min(p.y, cur.y), width: abs(cur.x - p.x), height: abs(cur.y - p.y))
                        if screenBox.intersects(segRect) {
                            cloudCtx.move(to: p)
                            cloudCtx.addLine(to: cur)
                            segCount += 1
                        }
                    }
                    prev = cur
                }
            }
            if segCount > 0 { cloudCtx.strokePath() }
            cloudCtx.restoreGState()
        }

        // Pass 4: Soft holes over pre-cleared tiles + freshly revealed tiles.
        for clr in preClearings {
            let pt = cam.screenPoint(mercatorX: clr.x, mercatorY: clr.y)
            let r = clr.r * wp * 1.12
            if pt.x + r < -40 || pt.x - r > Double(W) + 40 || pt.y + r < -40 || pt.y - r > Double(H) + 40 { continue }
            eraserSprite.draw(in: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2), blendMode: .destinationOut, alpha: 1.0)
        }
        let hexRadiusMerc = HexGrid.world.size / (2.0 * .pi * WorldProjection.radius)
        for tr in plan.timedReveals where t >= tr.time {
            let grow = 0.32 + 0.68 * WalkVideoPlan.easeOutCubic((t - tr.time) / 0.52)
            let pt = cam.screenPoint(for: tr.reveal.coordinate)
            let r = hexRadiusMerc * CloudField.clearing * wp * 1.15 * grow
            eraserSprite.draw(in: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2), blendMode: .destinationOut, alpha: 1.0)
        }

        UIGraphicsPopContext()
        cloudCtx.restoreGState()

        if let cloudImg = cloudCtx.makeImage() {
            UIImage(cgImage: cloudImg).draw(in: CGRect(x: 0, y: 0, width: W, height: H), blendMode: .normal, alpha: CGFloat(alpha))
        }
    }

    // MARK: Route, sparkles, pins, beacons

    private static func drawRoute(
        ctx: CGContext,
        cam: WalkVideoPlan.CameraState,
        plan: WalkVideoPlan,
        routeMerc: [(Double, Double)],
        routeMasked: [Bool],
        cumDist: [Double],
        totalMercLen: Double,
        progress: Double,
        t: Double,
        walkEnd: Double
    ) {
        let target = progress * totalMercLen
        let path = CGMutablePath()
        let hasMasks = !routeMasked.isEmpty
        var head: CGPoint?
        var penDown = false

        if !hasMasks || !routeMasked[0] {
            let p0 = cam.screenPoint(mercatorX: routeMerc[0].0, mercatorY: routeMerc[0].1)
            let pt = CGPoint(x: p0.x, y: p0.y)
            path.move(to: pt)
            head = pt
            penDown = true
        }

        for i in 1..<routeMerc.count {
            if cumDist[i] <= target || totalMercLen <= 0 {
                if hasMasks && routeMasked[i] {
                    penDown = false
                    head = nil
                    continue
                }
                let s = cam.screenPoint(mercatorX: routeMerc[i].0, mercatorY: routeMerc[i].1)
                let pt = CGPoint(x: s.x, y: s.y)
                if penDown { path.addLine(to: pt) } else { path.move(to: pt); penDown = true }
                head = pt
            } else {
                let seg = cumDist[i] - cumDist[i - 1]
                let f = seg > 0 ? (target - cumDist[i - 1]) / seg : 0
                let dx = WalkVideoPlan.shortestMercatorDeltaX(routeMerc[i].0, from: routeMerc[i - 1].0)
                let mx = WalkVideoPlan.wrapMercatorX(routeMerc[i - 1].0 + dx * f)
                let my = routeMerc[i - 1].1 + (routeMerc[i].1 - routeMerc[i - 1].1) * f
                let interpCoord = Coordinate(lat: WalkVideoPlan.lat(fromMercatorY: my), lon: WalkVideoPlan.lon(fromMercatorX: mx))
                if hasMasks && plan.isMasked(interpCoord) {
                    head = nil
                } else {
                    let s = cam.screenPoint(mercatorX: mx, mercatorY: my)
                    let pt = CGPoint(x: s.x, y: s.y)
                    if penDown { path.addLine(to: pt) } else { path.move(to: pt) }
                    head = pt
                }
                break
            }
        }
        guard !path.isEmpty else { return }

        ctx.saveGState()
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        // 3-layer Walkies TrailContrast stroke.
        ctx.addPath(path)
        ctx.setStrokeColor(UIColor.white.withAlphaComponent(0.90).cgColor)
        ctx.setLineWidth(22)
        ctx.strokePath()

        ctx.addPath(path)
        ctx.setStrokeColor(TrailContrast.edge.cg(TrailContrast.edgeAlpha))
        ctx.setLineWidth(15.5)
        ctx.strokePath()

        ctx.addPath(path)
        ctx.setStrokeColor(TrailContrast.teal.cg(1.0))
        ctx.setLineWidth(11.5)
        ctx.strokePath()

        // Walker dot at head while walking.
        if let head, t < walkEnd + 0.25 {
            let dotFade = t <= walkEnd ? 1.0 : 1.0 - WalkVideoPlan.clamp((t - walkEnd) / 0.25, 0.0, 1.0)
            ctx.setAlpha(CGFloat(dotFade))
            let pulse = (t * 1.1).truncatingRemainder(dividingBy: 1.0)
            let pr = CGFloat(22.0 + pulse * 36.0)
            ctx.setStrokeColor(UIColor.walkiesOrange.withAlphaComponent(0.55 * (1.0 - pulse)).cgColor)
            ctx.setLineWidth(6)
            ctx.strokeEllipse(in: CGRect(x: head.x - pr, y: head.y - pr, width: pr * 2, height: pr * 2))

            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: 4), blur: 12, color: UIColor.black.withAlphaComponent(0.32).cgColor)
            ctx.setFillColor(UIColor.white.cgColor)
            ctx.fillEllipse(in: CGRect(x: head.x - 22, y: head.y - 22, width: 44, height: 44))
            ctx.restoreGState()

            ctx.setFillColor(UIColor.walkiesOrange.cgColor)
            ctx.fillEllipse(in: CGRect(x: head.x - 14.5, y: head.y - 14.5, width: 29, height: 29))
        }
        ctx.restoreGState()
    }

    private static func drawSparkleBurst(ctx: CGContext, at origin: CGPoint, age: Double, seed: UInt64) {
        let life = 0.9
        guard age >= 0, age < life else { return }
        var rng = SplitMix64(seed: seed &* 2_654_435_761)
        let fade = 1.0 - age / life
        let ring = 22.0 + 135.0 * (1.0 - pow(1.0 - age / life, 3.0))

        ctx.saveGState()
        ctx.setStrokeColor(UIColor.white.withAlphaComponent(0.78 * fade).cgColor)
        ctx.setLineWidth(CGFloat(max(1.0, 6.0 * fade)))
        ctx.strokeEllipse(in: CGRect(x: origin.x - ring, y: origin.y - ring * 0.72, width: ring * 2, height: ring * 1.44))

        for i in 0..<16 {
            let angle = rng.unit() * 2.0 * .pi
            let speed = 110.0 + rng.unit() * 195.0
            let x = Double(origin.x) + cos(angle) * speed * age
            let y = Double(origin.y) + sin(angle) * speed * age * 0.76 + 90.0 * age * age
            let r = (i < 6 ? 10.0 + rng.unit() * 9.0 : 5.5 + rng.unit() * 5.5) * (0.6 + 0.4 * fade)
            let colour: UIColor = i < 6 ? .white : (i.isMultiple(of: 2) ? .walkiesOrange : UIColor(red: 1, green: 0.82, blue: 0.3, alpha: 1))
            ctx.setFillColor(colour.withAlphaComponent(fade).cgColor)
            ctx.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
        }
        ctx.restoreGState()
    }

    private static func drawSecretMapPin(ctx: CGContext, at pt: CGPoint, scale: Double) {
        guard scale > 0.01 else { return }
        ctx.saveGState()
        ctx.translateBy(x: pt.x, y: pt.y)
        ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 4), blur: 12, color: UIColor.black.withAlphaComponent(0.28).cgColor)
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.fillEllipse(in: CGRect(x: -26, y: -26, width: 52, height: 52))
        ctx.restoreGState()
        ctx.setFillColor(UIColor.walkiesOrange.cgColor)
        ctx.fillEllipse(in: CGRect(x: -19, y: -19, width: 38, height: 38))
        // 5-point white star inside.
        let star = CGMutablePath()
        for i in 0..<10 {
            let a = Double(i) * .pi / 5.0 - .pi / 2.0
            let r = i.isMultiple(of: 2) ? 11.5 : 5.2
            let p = CGPoint(x: cos(a) * r, y: sin(a) * r)
            if i == 0 { star.move(to: p) } else { star.addLine(to: p) }
        }
        star.closeSubpath()
        ctx.addPath(star)
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.fillPath()
        ctx.restoreGState()
    }

    private static func drawHighAltitudeBeacon(ctx: CGContext, at pt: CGPoint, label: String, t: Double, alpha: Double) {
        ctx.saveGState()
        ctx.setAlpha(CGFloat(alpha))
        for k in 0..<2 {
            let pulse = (t * 0.95 + Double(k) * 0.5).truncatingRemainder(dividingBy: 1.0)
            let rr = CGFloat(22.0 + pulse * 86.0)
            ctx.setStrokeColor(UIColor.walkiesOrange.withAlphaComponent(0.72 * (1.0 - pulse)).cgColor)
            ctx.setLineWidth(CGFloat(6.0 * (1.0 - pulse * 0.4)))
            ctx.strokeEllipse(in: CGRect(x: pt.x - rr, y: pt.y - rr, width: rr * 2, height: rr * 2))
        }
        drawHexPin(ctx: ctx, center: pt, radius: 28, lineWidth: 6)

        // Floating cream die-cut label pill above the beacon.
        let attrs: [NSAttributedString.Key: Any] = [
            .font: roundedFont(size: 30, weight: .heavy),
            .foregroundColor: inkUIColor,
        ]
        let str = NSAttributedString(string: label, attributes: attrs)
        let textSize = str.size()
        let pw = min(CGFloat(WalkVideoPlan.width) - 96, textSize.width + 48)
        let ph: CGFloat = 64
        let px = max(48, min(CGFloat(WalkVideoPlan.width) - pw - 48, pt.x - pw / 2))
        let py = max(120, pt.y - 114)
        let pillRect = CGRect(x: px, y: py, width: pw, height: ph)
        drawStickerCard(ctx: ctx, rect: pillRect, radius: ph / 2, fill: creamUIColor, borderWidth: 5)
        str.draw(in: CGRect(x: pillRect.minX + (pw - min(textSize.width, pw - 36)) / 2, y: pillRect.midY - textSize.height / 2, width: pw - 36, height: textSize.height))
        ctx.restoreGState()
    }

    // MARK: Intro curtain

    private static func drawIntroCurtain(
        ctx: CGContext,
        t: Double,
        plan: WalkVideoPlan,
        introPuffs: [IntroPuff],
        baseSprites: [UIImage],
        topSprites: [UIImage],
        appIcon: UIImage?
    ) {
        let W = CGFloat(WalkVideoPlan.width)
        let H = CGFloat(WalkVideoPlan.height)
        let partP = WalkVideoPlan.clamp((t - plan.introPartStart) / 0.82, 0.0, 1.0)

        // Bright Walkies sky gradient (matches the sky inside AppIcon).
        let skyAlpha = 1.0 - WalkVideoPlan.easeOutCubic(partP / 0.52)
        if skyAlpha > 0.005 {
            ctx.saveGState()
            ctx.setAlpha(CGFloat(skyAlpha))
            let colors = [
                UIColor(red: 0.37, green: 0.73, blue: 0.96, alpha: 1).cgColor,
                UIColor(red: 0.62, green: 0.84, blue: 0.98, alpha: 1).cgColor,
                UIColor(red: 0.83, green: 0.93, blue: 1.00, alpha: 1).cgColor,
            ] as CFArray
            if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 0.52, 1]) {
                ctx.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 0, y: H), options: [])
            }
            ctx.restoreGState()
        }

        // Lush parting intro clouds (2-pass).
        struct Placed { let variant: Int; let rect: CGRect; let fade: CGFloat }
        var placed: [Placed] = []
        for p in introPuffs {
            let localP = WalkVideoPlan.easeInOutCubic(WalkVideoPlan.clamp((partP - p.delay) / max(0.01, 1.0 - p.delay), 0.0, 1.0))
            let fade = 1.0 - pow(localP, 1.35)
            guard fade > 0.01 else { continue }
            let driftX = sin(t * 0.8 + p.phase) * 18.0
            let driftY = cos(t * 0.65 + p.phase * 1.4) * 12.0
            let spreadX = p.dirX * localP * 760.0
            let spreadY = p.dirY * localP * 540.0
            let sz = p.size * (1.0 + 0.42 * localP)
            placed.append(Placed(
                variant: p.variant % max(1, topSprites.count),
                rect: CGRect(x: p.x + driftX + spreadX - sz / 2.0, y: p.y + driftY + spreadY - sz / 2.0, width: sz, height: sz),
                fade: CGFloat(fade)
            ))
        }
        for p in placed { baseSprites[p.variant].draw(in: p.rect, blendMode: .normal, alpha: p.fade * 0.82) }
        for p in placed { topSprites[p.variant].draw(in: p.rect, blendMode: .normal, alpha: p.fade) }

        // Centered Walkies logo lockup + global place pill.
        let popIn = WalkVideoPlan.springOut(WalkVideoPlan.clamp(t / 0.48, 0.0, 1.0))
        let fadeOut = 1.0 - WalkVideoPlan.easeOutCubic(WalkVideoPlan.clamp((t - (plan.introPartStart - 0.06)) / 0.42, 0.0, 1.0))
        let op = WalkVideoPlan.clamp(t / 0.16, 0.0, 1.0) * fadeOut
        guard op > 0.01 else { return }

        let sc = (0.78 + 0.22 * popIn) * (1.0 + 0.14 * (1.0 - fadeOut))
        ctx.saveGState()
        ctx.setAlpha(CGFloat(op))
        ctx.translateBy(x: W / 2, y: H / 2 - 40)
        ctx.scaleBy(x: CGFloat(sc), y: CGFloat(sc))

        // App icon with white die-cut border.
        let iconSize: CGFloat = 224
        let iconRect = CGRect(x: -iconSize / 2, y: -230, width: iconSize, height: iconSize)
        drawRoundedIcon(ctx: ctx, image: appIcon, rect: iconRect, cornerRadius: 54, borderWidth: 10)

        // Bold rounded "Walkies" wordmark.
        let wmAttrs: [NSAttributedString.Key: Any] = [
            .font: roundedFont(size: 112, weight: .black),
            .foregroundColor: inkUIColor,
        ]
        let wm = NSAttributedString(string: "Walkies", attributes: wmAttrs)
        let wmSize = wm.size()
        wm.draw(at: CGPoint(x: -wmSize.width / 2, y: 20))

        // Global place sticker pill below wordmark.
        drawPlacePill(ctx: ctx, centerX: 0, y: 170, title: plan.placeTitle, fontSize: 33)

        ctx.restoreGState()
    }

    // MARK: HUD, Secret Pop, Finale Brand Banner & Stats Card

    private static func drawTopLiveHUD(
        ctx: CGContext,
        placeTitle: String,
        tilesShown: Int,
        lastPopAge: Double,
        elapsed: TimeInterval,
        liftY: Double,
        alpha: Double
    ) {
        let W = CGFloat(WalkVideoPlan.width)
        ctx.saveGState()
        ctx.setAlpha(CGFloat(alpha))
        ctx.translateBy(x: 0, y: CGFloat(liftY))

        drawPlacePill(ctx: ctx, centerX: W / 2, y: 124, title: placeTitle, fontSize: 34)

        // Twin counter pills: "+N tiles" and "MM:SS".
        let rowY: CGFloat = 224
        let tileNum = NSAttributedString(
            string: "+\(tilesShown) ",
            attributes: [.font: roundedFont(size: 52, weight: .black, monospacedDigits: true), .foregroundColor: UIColor.walkiesOrange]
        )
        let tileLbl = NSAttributedString(
            string: tilesShown == 1 ? "tile" : "tiles",
            attributes: [.font: roundedFont(size: 32, weight: .bold), .foregroundColor: inkUIColor.withAlphaComponent(0.68)]
        )
        let tileCombined = NSMutableAttributedString(attributedString: tileNum)
        tileCombined.append(tileLbl)
        let tileSz = tileCombined.size()
        let tileW = tileSz.width + 68
        let pillH: CGFloat = 94

        let clockStr = NSAttributedString(
            string: Format.duration(elapsed),
            attributes: [.font: roundedFont(size: 52, weight: .black, monospacedDigits: true), .foregroundColor: inkUIColor]
        )
        let clockSz = clockStr.size()
        let clockW = clockSz.width + 68
        let gap: CGFloat = 20
        let totalW = tileW + gap + clockW
        let startX = (W - totalW) / 2

        let bump = lastPopAge < 0.24 ? sin((lastPopAge / 0.24) * .pi) * 0.11 : 0.0
        let tileRect = CGRect(x: startX, y: rowY, width: tileW, height: pillH)
        ctx.saveGState()
        ctx.translateBy(x: tileRect.midX, y: tileRect.midY)
        ctx.scaleBy(x: CGFloat(1.0 + bump), y: CGFloat(1.0 + bump))
        let localTile = CGRect(x: -tileW / 2, y: -pillH / 2, width: tileW, height: pillH)
        drawStickerCard(ctx: ctx, rect: localTile, radius: pillH / 2, fill: creamUIColor, borderWidth: 7)
        tileCombined.draw(at: CGPoint(x: -tileSz.width / 2, y: -tileSz.height / 2))
        ctx.restoreGState()

        let clockRect = CGRect(x: startX + tileW + gap, y: rowY, width: clockW, height: pillH)
        drawStickerCard(ctx: ctx, rect: clockRect, radius: pillH / 2, fill: creamUIColor, borderWidth: 7)
        clockStr.draw(at: CGPoint(x: clockRect.midX - clockSz.width / 2, y: clockRect.midY - clockSz.height / 2))

        ctx.restoreGState()
    }

    private static func drawBottomWatermark(ctx: CGContext, appIcon: UIImage?, alpha: Double) {
        let W = CGFloat(WalkVideoPlan.width)
        let H = CGFloat(WalkVideoPlan.height)
        ctx.saveGState()
        ctx.setAlpha(CGFloat(alpha))
        let text = NSAttributedString(
            string: "Walkies",
            attributes: [.font: roundedFont(size: 30, weight: .heavy), .foregroundColor: inkUIColor]
        )
        let tSz = text.size()
        let pw = 46 + 14 + tSz.width + 44
        let ph: CGFloat = 72
        let rect = CGRect(x: (W - pw) / 2, y: H - 112 - ph, width: pw, height: ph)
        drawStickerCard(ctx: ctx, rect: rect, radius: ph / 2, fill: creamUIColor.withAlphaComponent(0.94), borderWidth: 5)
        drawRoundedIcon(ctx: ctx, image: appIcon, rect: CGRect(x: rect.minX + 14, y: rect.midY - 23, width: 46, height: 46), cornerRadius: 12, borderWidth: 0)
        text.draw(at: CGPoint(x: rect.minX + 74, y: rect.midY - tSz.height / 2))
        ctx.restoreGState()
    }

    private static func drawSecretPopOverlay(
        ctx: CGContext,
        secret: WalkVideoPlan.TimedSecret,
        sticker: UIImage?,
        t: Double
    ) {
        let W = CGFloat(WalkVideoPlan.width)
        let H = CGFloat(WalkVideoPlan.height)
        let inP = WalkVideoPlan.springOut((t - secret.start) / 0.42)
        let outP = t > secret.end - 0.28 ? WalkVideoPlan.easeInOutCubic((t - (secret.end - 0.28)) / 0.32) : 0.0
        let sc = (0.35 + 0.65 * inP) * (1.0 - 0.45 * outP)
        let op = WalkVideoPlan.clamp((t - secret.start) / 0.16, 0.0, 1.0) * (1.0 - outP)
        guard op > 0.01 else { return }

        ctx.saveGState()
        ctx.setFillColor(UIColor(red: 0.06, green: 0.10, blue: 0.12, alpha: 0.32 * op).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))

        ctx.setAlpha(CGFloat(op))
        ctx.translateBy(x: W / 2, y: H / 2 - 60)
        ctx.scaleBy(x: CGFloat(sc), y: CGFloat(sc))

        // Rotating warm golden sunburst.
        ctx.saveGState()
        ctx.translateBy(x: 0, y: -90)
        ctx.rotate(by: CGFloat((t - secret.start) * 0.42))
        let rays = 16
        for i in 0..<rays {
            let a0 = Double(i) / Double(rays) * 2.0 * .pi
            let a1 = (Double(i) + 0.46) / Double(rays) * 2.0 * .pi
            let r = 330.0
            let path = CGMutablePath()
            path.move(to: .zero)
            path.addLine(to: CGPoint(x: cos(a0) * r, y: sin(a0) * r))
            path.addLine(to: CGPoint(x: cos(a1) * r, y: sin(a1) * r))
            path.closeSubpath()
            ctx.addPath(path)
            ctx.setFillColor(UIColor(red: 1.0, green: 0.84, blue: 0.42, alpha: 0.42).cgColor)
            ctx.fillPath()
        }
        ctx.restoreGState()

        // Sticker artwork (or fallback category badge).
        let artRect = CGRect(x: -215, y: -305, width: 430, height: 430)
        if let sticker {
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: 14), blur: 24, color: UIColor.black.withAlphaComponent(0.32).cgColor)
            sticker.draw(in: aspectFitRect(imageSize: sticker.size, in: artRect))
            ctx.restoreGState()
        } else {
            drawStickerFallbackCircle(ctx: ctx, category: secret.secret.entry.category, rect: artRect.insetBy(dx: 60, dy: 60))
        }

        // Cream die-cut label card.
        let eyebrow = NSAttributedString(
            string: "SECRET FOUND",
            attributes: [.font: roundedFont(size: 27, weight: .heavy), .foregroundColor: burntUIColor, .kern: 2.0]
        )
        let titlePara = NSMutableParagraphStyle()
        titlePara.alignment = .center
        titlePara.lineBreakMode = .byWordWrapping
        let title = NSAttributedString(
            string: secret.secret.entry.title,
            attributes: [.font: roundedFont(size: 48, weight: .black), .foregroundColor: inkUIColor, .paragraphStyle: titlePara]
        )
        let maxTextW: CGFloat = 720
        let titleBox = title.boundingRect(with: CGSize(width: maxTextW, height: 220), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        let ebSz = eyebrow.size()
        let cardW = max(ebSz.width, ceil(titleBox.width)) + 96
        let cardH = ebSz.height + ceil(titleBox.height) + 64
        let cardRect = CGRect(x: -cardW / 2, y: 155, width: cardW, height: cardH)
        drawStickerCard(ctx: ctx, rect: cardRect, radius: 40, fill: creamUIColor, borderWidth: 7)
        eyebrow.draw(at: CGPoint(x: -ebSz.width / 2, y: cardRect.minY + 26))
        title.draw(in: CGRect(x: -maxTextW / 2, y: cardRect.minY + 26 + ebSz.height + 8, width: maxTextW, height: ceil(titleBox.height) + 8))

        ctx.restoreGState()
    }

    private static func drawFinaleTopBrandBanner(ctx: CGContext, appIcon: UIImage?, appleLogo: UIImage?, finAge: Double) {
        let W = CGFloat(WalkVideoPlan.width)
        let drop = WalkVideoPlan.springOut(finAge / 0.56)
        let op = WalkVideoPlan.clamp(finAge / 0.24, 0.0, 1.0)
        guard op > 0.01 else { return }

        ctx.saveGState()
        ctx.setAlpha(CGFloat(op))
        ctx.translateBy(x: 0, y: CGFloat((1.0 - drop) * -80.0))

        let bannerRect = CGRect(x: 62, y: 112, width: W - 124, height: 126)
        drawStickerCard(ctx: ctx, rect: bannerRect, radius: 40, fill: UIColor(red: 0.173, green: 0.141, blue: 0.125, alpha: 1), borderWidth: 7)

        // Left: Walkies boot icon + "Walkies" + orange "walkies.mikecann.app".
        let iconRect = CGRect(x: bannerRect.minX + 22, y: bannerRect.midY - 42, width: 84, height: 84)
        drawRoundedIcon(ctx: ctx, image: appIcon, rect: iconRect, cornerRadius: 20, borderWidth: 4)

        let title = NSAttributedString(
            string: "Walkies",
            attributes: [.font: roundedFont(size: 42, weight: .black), .foregroundColor: UIColor.white]
        )
        let url = NSAttributedString(
            string: "walkies.mikecann.app",
            attributes: [.font: roundedFont(size: 24, weight: .bold), .foregroundColor: UIColor(red: 1.0, green: 0.58, blue: 0.34, alpha: 1)]
        )
        let textX = iconRect.maxX + 20
        title.draw(at: CGPoint(x: textX, y: bannerRect.minY + 20))
        url.draw(at: CGPoint(x: textX, y: bannerRect.minY + 72))

        // Right: crisp white "Free on the App Store" pill.
        let badgeW: CGFloat = 248
        let badgeH: CGFloat = 76
        let badgeRect = CGRect(x: bannerRect.maxX - 24 - badgeW, y: bannerRect.midY - badgeH / 2, width: badgeW, height: badgeH)
        let badgePath = UIBezierPath(roundedRect: badgeRect, cornerRadius: 22).cgPath
        ctx.addPath(badgePath)
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.fillPath()

        if let apple = appleLogo {
            let aSz = apple.size
            apple.draw(at: CGPoint(x: badgeRect.minX + 20, y: badgeRect.midY - aSz.height / 2 - 2))
        }
        let small = NSAttributedString(
            string: "Free on the",
            attributes: [.font: roundedFont(size: 16, weight: .bold), .foregroundColor: UIColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 0.72)]
        )
        let big = NSAttributedString(
            string: "App Store",
            attributes: [.font: roundedFont(size: 27, weight: .black), .foregroundColor: UIColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 1)]
        )
        small.draw(at: CGPoint(x: badgeRect.minX + 64, y: badgeRect.minY + 13))
        big.draw(at: CGPoint(x: badgeRect.minX + 64, y: badgeRect.minY + 33))

        ctx.restoreGState()
    }

    private static func drawFinaleStatsCard(
        ctx: CGContext,
        recap: WalkRecap,
        plan: WalkVideoPlan,
        stickerImages: [String: UIImage],
        finAge: Double
    ) {
        let W = CGFloat(WalkVideoPlan.width)
        let H = CGFloat(WalkVideoPlan.height)
        let rise = WalkVideoPlan.springOut(finAge / 0.62)
        let op = WalkVideoPlan.clamp(finAge / 0.24, 0.0, 1.0)
        guard op > 0.01 else { return }

        let hasSecret = !recap.secrets.isEmpty
        let primaryPlace = recap.places.first
        let hasPlace = primaryPlace != nil

        // Measure dynamic card height so walks without secrets or outside saved places stay tight & balanced.
        var cardH: CGFloat = 340
        if hasSecret { cardH += 136 }
        if hasPlace { cardH += 134 }

        let cardRect = CGRect(x: 62, y: H - 92 - cardH, width: W - 124, height: cardH)

        ctx.saveGState()
        ctx.setAlpha(CGFloat(op))
        ctx.translateBy(x: 0, y: CGFloat((1.0 - rise) * 180.0))

        drawStickerCard(ctx: ctx, rect: cardRect, radius: 56, fill: creamUIColor, borderWidth: 8)

        var y = cardRect.minY + 34
        let innerX = cardRect.minX + 42
        let innerW = cardRect.width - 84

        // Eyebrow: "GEOGRAPHE, WESTERN AUSTRALIA · MORNING WALK"
        let eyebrowText = "\(plan.placeTitle.uppercased()) · \(plan.timeOfDayLabel.uppercased())"
        let ebPara = NSMutableParagraphStyle()
        ebPara.alignment = .center
        ebPara.lineBreakMode = .byTruncatingTail
        let eb = NSAttributedString(
            string: eyebrowText,
            attributes: [.font: roundedFont(size: 23, weight: .heavy), .foregroundColor: burntUIColor, .kern: 1.2, .paragraphStyle: ebPara]
        )
        eb.draw(in: CGRect(x: innerX, y: y, width: innerW, height: 32))
        y += 38

        // Hero: "+31 new tiles" (brisk count-up) or "Walk done".
        let countP = WalkVideoPlan.easeOutCubic((finAge - 0.14) / 0.55)
        let shownNum = Int((countP * Double(recap.newTiles)).rounded())
        let hero = NSMutableAttributedString()
        if recap.newTiles == 0 {
            hero.append(NSAttributedString(string: "Walk done", attributes: [.font: roundedFont(size: 80, weight: .black), .foregroundColor: inkUIColor]))
        } else {
            hero.append(NSAttributedString(string: "+", attributes: [.font: roundedFont(size: 80, weight: .black), .foregroundColor: UIColor.walkiesOrange]))
            hero.append(NSAttributedString(
                string: "\(shownNum) new \(recap.newTiles == 1 ? "tile" : "tiles")",
                attributes: [.font: roundedFont(size: 80, weight: .black, monospacedDigits: true), .foregroundColor: inkUIColor]
            ))
        }
        let heroSz = hero.size()
        hero.draw(at: CGPoint(x: cardRect.midX - heroSz.width / 2, y: y))
        y += heroSz.height + 6

        // Subtitle headline.
        let subPara = NSMutableParagraphStyle()
        subPara.alignment = .center
        let sub = NSAttributedString(
            string: plan.headline,
            attributes: [.font: roundedFont(size: 28, weight: .semibold), .foregroundColor: inkUIColor.withAlphaComponent(0.65), .paragraphStyle: subPara]
        )
        sub.draw(in: CGRect(x: innerX, y: y, width: innerW, height: 38))
        y += 52

        // 3-column stat bar with sand dividers.
        ctx.setFillColor(inkUIColor.withAlphaComponent(0.09).cgColor)
        ctx.fill(CGRect(x: innerX, y: y, width: innerW, height: 2))
        y += 18

        let thirdStatVal: String
        let thirdStatLbl: String
        if let steps = recap.walk.steps {
            thirdStatVal = steps.formatted()
            thirdStatLbl = "Steps"
        } else {
            thirdStatVal = "\(recap.secrets.count)"
            thirdStatLbl = recap.secrets.count == 1 ? "Secret" : "Secrets"
        }
        let cols: [(String, String)] = [
            (Format.distance(recap.walk.distance), "Distance"),
            (Format.duration(recap.walk.duration), "Time"),
            (thirdStatVal, thirdStatLbl),
        ]
        let colW = innerW / 3
        for (i, col) in cols.enumerated() {
            let cx = innerX + CGFloat(i) * colW + colW / 2
            let vStr = NSAttributedString(string: col.0, attributes: [.font: roundedFont(size: 44, weight: .black, monospacedDigits: true), .foregroundColor: inkUIColor])
            let lStr = NSAttributedString(string: col.1, attributes: [.font: roundedFont(size: 24, weight: .semibold), .foregroundColor: inkUIColor.withAlphaComponent(0.56)])
            let vSz = vStr.size(), lSz = lStr.size()
            vStr.draw(at: CGPoint(x: cx - vSz.width / 2, y: y))
            lStr.draw(at: CGPoint(x: cx - lSz.width / 2, y: y + vSz.height + 4))
            if i < 2 {
                ctx.setFillColor(inkUIColor.withAlphaComponent(0.1).cgColor)
                ctx.fill(CGRect(x: innerX + CGFloat(i + 1) * colW, y: y + 10, width: 2, height: 66))
            }
        }
        y += 98
        ctx.setFillColor(inkUIColor.withAlphaComponent(0.09).cgColor)
        ctx.fill(CGRect(x: innerX, y: y, width: innerW, height: 2))
        y += 22

        // Secret found chip (when at least one secret was found).
        if let firstSecret = recap.secrets.first {
            let chipRect = CGRect(x: innerX, y: y, width: innerW, height: 112)
            ctx.addPath(UIBezierPath(roundedRect: chipRect, cornerRadius: 28).cgPath)
            ctx.setFillColor(sandUIColor.withAlphaComponent(0.54).cgColor)
            ctx.fillPath()

            let artRect = CGRect(x: chipRect.minX + 22, y: chipRect.midY - 42, width: 84, height: 84)
            if let img = stickerImages[firstSecret.entry.id] {
                img.draw(in: aspectFitRect(imageSize: img.size, in: artRect))
            } else {
                drawStickerFallbackCircle(ctx: ctx, category: firstSecret.entry.category, rect: artRect)
            }

            let extra = recap.secrets.count > 1 ? " (+\(recap.secrets.count - 1) more)" : ""
            let sEb = NSAttributedString(
                string: "SECRET FOUND",
                attributes: [.font: roundedFont(size: 21, weight: .heavy), .foregroundColor: burntUIColor, .kern: 1.2]
            )
            let sTitle = NSAttributedString(
                string: firstSecret.entry.title + extra,
                attributes: [.font: roundedFont(size: 32, weight: .heavy), .foregroundColor: inkUIColor]
            )
            sEb.draw(at: CGPoint(x: artRect.maxX + 20, y: chipRect.minY + 22))
            sTitle.draw(in: CGRect(x: artRect.maxX + 20, y: chipRect.minY + 50, width: chipRect.maxX - artRect.maxX - 40, height: 42))
            y += 136
        }

        // Suburb progress bar.
        if let place = primaryPlace {
            let barP = WalkVideoPlan.easeOutCubic((finAge - 0.35) / 0.95)
            let shown = place.before + (place.after - place.before) * barP
            let pName = NSAttributedString(string: place.name, attributes: [.font: roundedFont(size: 33, weight: .heavy), .foregroundColor: inkUIColor])
            let pPct = NSAttributedString(string: shown.percentText, attributes: [.font: roundedFont(size: 37, weight: .black, monospacedDigits: true), .foregroundColor: UIColor.walkiesOrange])
            let pctSz = pPct.size()
            pName.draw(at: CGPoint(x: innerX, y: y))
            pPct.draw(at: CGPoint(x: innerX + innerW - pctSz.width, y: y - 2))
            y += 48

            let trackRect = CGRect(x: innerX, y: y, width: innerW, height: 18)
            ctx.addPath(UIBezierPath(roundedRect: trackRect, cornerRadius: 9).cgPath)
            ctx.setFillColor(sandUIColor.cgColor)
            ctx.fillPath()

            let fillW = max(18, innerW * CGFloat(WalkVideoPlan.clamp(shown, 0.0, 1.0)))
            let fillRect = CGRect(x: innerX, y: y, width: fillW, height: 18)
            ctx.addPath(UIBezierPath(roundedRect: fillRect, cornerRadius: 9).cgPath)
            ctx.setFillColor(UIColor.walkiesOrange.cgColor)
            ctx.fillPath()
            y += 28

            let deltaPct = String(format: "%.1f", max(0, (place.after - place.before) * 100.0))
            let foot = NSAttributedString(
                string: "+\(deltaPct)% this walk · \(place.tilesLeft) tiles left",
                attributes: [.font: roundedFont(size: 24, weight: .semibold), .foregroundColor: inkUIColor.withAlphaComponent(0.58)]
            )
            foot.draw(at: CGPoint(x: innerX, y: y))
        }

        ctx.restoreGState()
    }

    // MARK: Celebrations (confetti, bubbles, fireworks)

    private static func drawCelebrationBurst(ctx: CGContext, style: String, age: Double, seed: UInt64) {
        let W = Double(WalkVideoPlan.width)
        let H = Double(WalkVideoPlan.height)
        let life = 2.4
        guard age >= 0, age < life else { return }
        var rng = SplitMix64(seed: seed)

        ctx.saveGState()
        switch style {
        case "celebration.bubbles":
            let colours: [UIColor] = [.white, badgeTealUIColor, badgeGreenUIColor, .systemPink]
            for i in 0..<36 {
                let delay = rng.unit() * 0.55
                let bLife = 1.1 + rng.unit() * 0.85
                let a = age - delay
                let x = W * rng.unit() + sin(a * 2.0 + Double(i)) * 36.0
                let bottom = H * (0.76 + rng.unit() * 0.2)
                let speed = 260.0 + rng.unit() * 340.0
                let radius = 16.0 + rng.unit() * 38.0
                guard a >= 0, a < bLife + 0.18 else { continue }
                let pop = max(0.0, (a - bLife) / 0.18)
                let r = radius * (1.0 + pop * 0.5)
                let y = bottom - speed * min(a, bLife)
                let fade = min(1.0, a * 6.0) * (1.0 - pop)
                let col = colours[i % colours.count]
                let rect = CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)
                if pop == 0 {
                    ctx.setFillColor(col.withAlphaComponent(0.18 * fade).cgColor)
                    ctx.fillEllipse(in: rect)
                }
                ctx.setStrokeColor(col.withAlphaComponent(0.7 * fade).cgColor)
                ctx.setLineWidth(3.5)
                ctx.strokeEllipse(in: rect)
            }
        case "celebration.fireworks":
            let colours: [UIColor] = [.walkiesOrange, badgeTealUIColor, .systemPink, .systemYellow, .white]
            for burst in 0..<3 {
                let ox = W * (0.2 + Double(burst) * 0.3)
                let oy = H * (0.22 + rng.unit() * 0.2)
                let a = age - Double(burst) * 0.35
                for i in 0..<32 {
                    let angle = Double(i) / 32.0 * 2.0 * .pi + rng.unit() * 0.1
                    let speed = 180.0 + rng.unit() * 320.0
                    guard a >= 0, a < 1.5 else { continue }
                    let fade = min(1.0, a * 12.0) * max(0.0, 1.0 - a / 1.5)
                    let t0 = max(0.0, a - 0.08)
                    let p0 = CGPoint(x: ox + cos(angle) * speed * t0, y: oy + sin(angle) * speed * t0 + 180.0 * t0 * t0)
                    let p1 = CGPoint(x: ox + cos(angle) * speed * a, y: oy + sin(angle) * speed * a + 180.0 * a * a)
                    ctx.setStrokeColor(colours[(i + burst) % colours.count].withAlphaComponent(fade).cgColor)
                    ctx.setLineWidth(5)
                    ctx.setLineCap(.round)
                    ctx.move(to: p0)
                    ctx.addLine(to: p1)
                    ctx.strokePath()
                }
            }
        default:
            let colours: [UIColor] = [
                .walkiesOrange,
                UIColor(red: 1.0, green: 0.82, blue: 0.30, alpha: 1),
                UIColor(cgColor: TrailContrast.teal.cg(1)),
                badgeGreenUIColor,
                UIColor(red: 0.95, green: 0.45, blue: 0.60, alpha: 1),
                .white,
            ]
            let fade = min(1.0, (life - age) / 0.55)
            for i in 0..<72 {
                let fromLeft = i.isMultiple(of: 2)
                let startX = fromLeft ? W * 0.12 : W * 0.88
                let angle = (fromLeft ? -1.16 : -1.98) + (rng.unit() - 0.5) * 0.92
                let speed = 1250.0 + rng.unit() * 950.0
                let x = startX + cos(angle) * speed * age
                let y = H * 0.78 + sin(angle) * speed * age + 1350.0 * age * age
                let spin = rng.unit() * 11.0 * age
                let col = colours[Int(rng.next() % UInt64(colours.count))]
                let cw = 18.0 + rng.unit() * 10.0
                let ch = 10.0 + rng.unit() * 6.0
                ctx.saveGState()
                ctx.translateBy(x: x, y: y)
                ctx.rotate(by: CGFloat(spin))
                ctx.setFillColor(col.withAlphaComponent(fade).cgColor)
                ctx.fill(CGRect(x: -cw / 2, y: -ch / 2, width: cw, height: ch))
                ctx.restoreGState()
            }
        }
        ctx.restoreGState()
    }

    // MARK: Drawing helpers

    private static let creamUIColor = UIColor(red: 0.984, green: 0.957, blue: 0.902, alpha: 1)
    private static let sandUIColor = UIColor(red: 0.918, green: 0.859, blue: 0.753, alpha: 1)
    private static let inkUIColor = UIColor(red: 0.231, green: 0.192, blue: 0.169, alpha: 1)
    private static let burntUIColor = UIColor(red: 0.79, green: 0.34, blue: 0.23, alpha: 1)
    private static let badgeGreenUIColor = UIColor(red: 0.62, green: 0.77, blue: 0.58, alpha: 1)
    private static let badgeTealUIColor = UIColor(red: 0.29, green: 0.58, blue: 0.58, alpha: 1)

    private static func roundedFont(size: CGFloat, weight: UIFont.Weight, monospacedDigits: Bool = false) -> UIFont {
        let base = UIFont.systemFont(ofSize: size, weight: weight)
        var desc = base.fontDescriptor.withDesign(.rounded) ?? base.fontDescriptor
        if monospacedDigits {
            desc = desc.addingAttributes([
                .featureSettings: [[
                    UIFontDescriptor.FeatureKey.type: kNumberSpacingType,
                    UIFontDescriptor.FeatureKey.selector: kMonospacedNumbersSelector,
                ]],
            ])
        }
        return UIFont(descriptor: desc, size: size)
    }

    private static func drawVignette(ctx: CGContext, width: CGFloat, height: CGFloat) {
        let cs = CGColorSpaceCreateDeviceRGB()
        let dark = UIColor(red: 0.05, green: 0.09, blue: 0.11, alpha: 0.34).cgColor
        let clear = UIColor(red: 0.05, green: 0.09, blue: 0.11, alpha: 0.0).cgColor
        if let topGrad = CGGradient(colorsSpace: cs, colors: [dark, clear] as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(topGrad, start: .zero, end: CGPoint(x: 0, y: height * 0.28), options: [])
        }
        if let botGrad = CGGradient(colorsSpace: cs, colors: [clear, dark] as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(botGrad, start: CGPoint(x: 0, y: height * 0.70), end: CGPoint(x: 0, y: height), options: [])
        }
    }

    private static func drawStickerCard(ctx: CGContext, rect: CGRect, radius: CGFloat, fill: UIColor, borderWidth: CGFloat) {
        let path = UIBezierPath(roundedRect: rect, cornerRadius: radius).cgPath
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 14), blur: 34, color: UIColor.black.withAlphaComponent(0.26).cgColor)
        ctx.addPath(path)
        ctx.setFillColor(fill.cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        if borderWidth > 0 {
            ctx.saveGState()
            ctx.addPath(UIBezierPath(roundedRect: rect.insetBy(dx: borderWidth / 2, dy: borderWidth / 2), cornerRadius: max(0, radius - borderWidth / 2)).cgPath)
            ctx.setStrokeColor(UIColor.white.cgColor)
            ctx.setLineWidth(borderWidth)
            ctx.strokePath()
            ctx.restoreGState()
        }
    }

    private static func drawPlacePill(ctx: CGContext, centerX: CGFloat, y: CGFloat, title: String, fontSize: CGFloat) {
        let parts = title.split(separator: ",", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        let attr = NSMutableAttributedString()
        if parts.count == 2 {
            attr.append(NSAttributedString(string: parts[0] + ", ", attributes: [.font: roundedFont(size: fontSize, weight: .heavy), .foregroundColor: inkUIColor]))
            attr.append(NSAttributedString(string: parts[1], attributes: [.font: roundedFont(size: fontSize - 2, weight: .bold), .foregroundColor: inkUIColor.withAlphaComponent(0.70)]))
        } else {
            attr.append(NSAttributedString(string: title, attributes: [.font: roundedFont(size: fontSize, weight: .heavy), .foregroundColor: inkUIColor]))
        }
        let maxTextW = CGFloat(WalkVideoPlan.width) - 210
        let tSz = attr.size()
        let drawW = min(tSz.width, maxTextW)
        let ph: CGFloat = 80
        let pw = 24 + 42 + 14 + drawW + 32
        let rect = CGRect(x: centerX - pw / 2, y: y, width: pw, height: ph)
        drawStickerCard(ctx: ctx, rect: rect, radius: ph / 2, fill: creamUIColor, borderWidth: 7)
        drawHexPin(ctx: ctx, center: CGPoint(x: rect.minX + 44, y: rect.midY), radius: 21, lineWidth: 3.5)
        attr.draw(in: CGRect(x: rect.minX + 78, y: rect.midY - tSz.height / 2, width: drawW, height: tSz.height))
    }

    private static func drawHexPin(ctx: CGContext, center: CGPoint, radius: CGFloat, lineWidth: CGFloat) {
        let path = CGMutablePath()
        for i in 0..<6 {
            let a = (Double(i) * 60.0 - 90.0) * .pi / 180.0
            let p = CGPoint(x: center.x + radius * CGFloat(cos(a)), y: center.y + radius * CGFloat(sin(a)))
            if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        path.closeSubpath()
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(UIColor.walkiesOrange.cgColor)
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(UIColor.white.cgColor)
        ctx.setLineWidth(lineWidth)
        ctx.setLineJoin(.round)
        ctx.strokePath()
        let dotR = radius * 0.27
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.fillEllipse(in: CGRect(x: center.x - dotR, y: center.y - dotR, width: dotR * 2, height: dotR * 2))
        ctx.restoreGState()
    }

    private static func drawRoundedIcon(ctx: CGContext, image: UIImage?, rect: CGRect, cornerRadius: CGFloat, borderWidth: CGFloat) {
        let path = UIBezierPath(roundedRect: rect, cornerRadius: cornerRadius).cgPath
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 12), blur: 28, color: UIColor.black.withAlphaComponent(0.26).cgColor)
        ctx.addPath(path)
        ctx.setFillColor(creamUIColor.cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        if let image {
            image.draw(in: rect)
        } else {
            ctx.setFillColor(UIColor.walkiesOrange.cgColor)
            ctx.fill(rect)
        }
        ctx.restoreGState()

        if borderWidth > 0 {
            ctx.saveGState()
            ctx.addPath(UIBezierPath(roundedRect: rect.insetBy(dx: borderWidth / 2, dy: borderWidth / 2), cornerRadius: max(0, cornerRadius - borderWidth / 2)).cgPath)
            ctx.setStrokeColor(UIColor.white.cgColor)
            ctx.setLineWidth(borderWidth)
            ctx.strokePath()
            ctx.restoreGState()
        }
    }

    private static func drawStickerFallbackCircle(ctx: CGContext, category: String, rect: CGRect) {
        let style = StickerStyle(category: category)
        ctx.saveGState()
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.fillEllipse(in: rect)
        ctx.setFillColor(UIColor(style.colour).cgColor)
        ctx.fillEllipse(in: rect.insetBy(dx: rect.width * 0.06, dy: rect.height * 0.06))
        if let sym = UIImage(systemName: style.symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: rect.width * 0.38, weight: .bold))?
            .withTintColor(.white, renderingMode: .alwaysOriginal)
        {
            let s = sym.size
            sym.draw(at: CGPoint(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2))
        }
        ctx.restoreGState()
    }

    private static func aspectFitRect(imageSize: CGSize, in bounds: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return bounds }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h)
    }
}
