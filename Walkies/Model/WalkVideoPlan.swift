import Foundation

/// Pure, deterministic choreography for a shareable 9:16 Walkies story video:
/// global place naming, intro cloud curtain, country-to-street zoom pyramid,
/// route & tile reveal schedule, secret pops, finale framing, and audio cues.
nonisolated struct WalkVideoPlan: Sendable {
    static let width = 1080
    static let height = 1920
    static let fps = 30

    struct ZoomStop: Sendable, Equatable {
        /// Web Mercator zoom level (where world width is `256 * 2^zoom` pixels).
        let zoom: Double
        /// Geographic centre of the snapshot.
        let center: Coordinate
        /// Latitude span covering the full 1920 px tall frame at `zoom`.
        let latSpan: Double
        /// Longitude span covering the full 1080 px wide frame at `zoom`.
        let lonSpan: Double
    }

    struct TimedReveal: Sendable {
        let reveal: WalkRecap.Reveal
        let time: Double
        let combo: Int
    }

    struct TimedSecret: Sendable {
        let secret: WalkRecap.Secret
        let start: Double
        let end: Double
    }

    struct CameraState: Sendable {
        let zoom: Double
        /// Centre of the walk in normalized Web Mercator [0, 1].
        let focusX: Double
        let focusY: Double
        /// Screen pixel coordinates where `(focusX, focusY)` lands.
        let screenFocusX: Double
        let screenFocusY: Double

        var worldPixels: Double { 256.0 * pow(2.0, zoom) }

        func screenPoint(mercatorX: Double, mercatorY: Double) -> (x: Double, y: Double) {
            let wp = worldPixels
            let dx = WalkVideoPlan.shortestMercatorDeltaX(mercatorX, from: focusX)
            return (
                dx * wp + screenFocusX,
                (mercatorY - focusY) * wp + screenFocusY
            )
        }

        func screenPoint(for coordinate: Coordinate) -> (x: Double, y: Double) {
            screenPoint(mercatorX: WalkVideoPlan.mercatorX(coordinate.lon), mercatorY: WalkVideoPlan.mercatorY(coordinate.lat))
        }
    }

    enum AudioCueKind: Sendable, Equatable {
        case introChime
        case cloudWhoosh(duration: Double)
        case tilePop(combo: Int)
        case secretChime
        case fanfare
        case tick
    }

    struct AudioCue: Sendable, Equatable {
        let time: Double
        let kind: AudioCueKind
    }

    struct PrivacyMask: Sendable, Equatable {
        let center: Coordinate
        let radiusMeters: Double
    }

    static let homeTrimMeters = 150.0
    static let minRouteMetersForTrim = 350.0

    /// Primary global place label, e.g. "Geographe, Western Australia".
    let placeTitle: String
    /// Short place name for the progress bar, e.g. "Geographe", or nil if outside saved places.
    let shortPlaceName: String?
    /// E.g. "Morning walk", "Evening walk".
    let timeOfDayLabel: String
    let headline: String

    let route: [Coordinate]
    /// Circular privacy zones around trimmed start/finish points, empty unless `hideStartAndFinish` is on.
    let privacyMasks: [PrivacyMask]
    let walkCenter: Coordinate
    let walkMercatorX: Double
    let walkMercatorY: Double

    let zStart: Double
    let zWalk: Double
    let zFinale: Double
    let zoomStops: [ZoomStop]

    /// Timeline landmarks in seconds.
    let introPartStart: Double
    let zoomStart: Double
    let walkStart: Double
    let walkEnd: Double
    let totalDuration: Double

    let timedReveals: [TimedReveal]
    let timedSecrets: [TimedSecret]
    let audioCues: [AudioCue]

    var totalFrames: Int { max(1, Int((totalDuration * Double(Self.fps)).rounded())) }

    /// Formats a globally readable place label from a suburb/town name and its geocoder detail string.
    /// Examples:
    /// - ("Geographe", "Western Australia, Australia") -> "Geographe, Western Australia"
    /// - ("Geographe", "City of Busselton, Western Australia, Australia") -> "Geographe, Western Australia"
    /// - ("Shibuya", "Tokyo, Japan") -> "Shibuya, Tokyo"
    /// - ("Marina Bay", "Singapore") -> "Marina Bay, Singapore"
    static func formatGlobalPlace(name: String, detail: String) -> String {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawParts = detail
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            // Drop pure postcodes / numbers.
            .filter { part in !part.allSatisfy { $0.isNumber || $0 == " " || $0 == "-" } }

        guard !trimmedName.isEmpty else {
            return rawParts.prefix(2).joined(separator: ", ")
        }

        // Remove any leading part identical to the place name itself.
        let parts = rawParts.filter { $0.caseInsensitiveCompare(trimmedName) != .orderedSame }
        guard !parts.isEmpty else { return trimmedName }

        // Prefer the state / province / region (second-to-last part when country is at the end),
        // e.g. ["City of Busselton", "Western Australia", "Australia"] -> "Western Australia".
        let region: String
        if parts.count >= 2 {
            region = parts[parts.count - 2]
        } else {
            region = parts[0]
        }
        return "\(trimmedName), \(region)"
    }

    static func timeOfDayLabel(for date: Date, calendar: Calendar = .current) -> String {
        let hour = calendar.component(.hour, from: date)
        switch hour {
        case 5..<11: return "Morning walk"
        case 11..<14: return "Midday walk"
        case 14..<17: return "Afternoon walk"
        case 17..<21: return "Evening walk"
        default: return "Night walk"
        }
    }

    static func headline(for recap: WalkRecap) -> String {
        if recap.newTiles == 0 { return "Walk done. Every step counts." }
        if recap.isBest { return "Your best walk yet. That's a lot of sky cleared." }
        if !recap.secrets.isEmpty { return "And you turned up \(recap.secrets.count == 1 ? "a secret" : "some secrets") on the way." }
        if recap.newTiles >= 30 { return "What a haul. A big chunk of cloud gone." }
        return "Nice one. A few more clouds gone."
    }

    // MARK: Web Mercator helpers

    static func mercatorX(_ lon: Double) -> Double {
        (lon + 180.0) / 360.0
    }

    static func mercatorY(_ lat: Double) -> Double {
        let clamped = max(-85.05112878, min(85.05112878, lat))
        let rad = clamped * .pi / 180.0
        return (1.0 - log(tan(rad) + 1.0 / cos(rad)) / .pi) / 2.0
    }

    static func lon(fromMercatorX x: Double) -> Double {
        x * 360.0 - 180.0
    }

    static func lat(fromMercatorY y: Double) -> Double {
        let n = .pi * (1.0 - 2.0 * y)
        return atan(sinh(n)) * 180.0 / .pi
    }

    /// Shortest signed delta from `originX` to `x` on the periodic [0, 1) Mercator circle,
    /// so walks crossing ±180° longitude stay contiguous instead of spanning the whole world.
    static func shortestMercatorDeltaX(_ x: Double, from originX: Double) -> Double {
        var d = x - originX
        while d > 0.5 { d -= 1.0 }
        while d < -0.5 { d += 1.0 }
        return d
    }

    static func wrapMercatorX(_ x: Double) -> Double {
        let r = x.truncatingRemainder(dividingBy: 1.0)
        return r < 0 ? r + 1.0 : r
    }

    /// Trims `trimMeters` (capped at 22% of total walk length) off both start and end of `route`
    /// so shared videos keep the walker's home address private. Walks shorter than `minRouteMetersForTrim`
    /// are left untouched so short strolls still have a route to show.
    static func trimEndpoints(
        _ route: [Coordinate],
        trimMeters: Double = homeTrimMeters
    ) -> (route: [Coordinate], startFraction: Double, endFraction: Double, masks: [PrivacyMask]) {
        guard route.count >= 2, trimMeters > 0 else { return (route, 0.0, 1.0, []) }
        var cum = [Double](repeating: 0, count: route.count)
        for i in 1..<route.count {
            cum[i] = cum[i - 1] + route[i - 1].distance(to: route[i])
        }
        guard let total = cum.last, total >= minRouteMetersForTrim else {
            return (route, 0.0, 1.0, [])
        }
        let cut = min(trimMeters, total * 0.22)
        let startDist = cut
        let endDist = total - cut
        guard endDist > startDist + 10.0 else { return (route, 0.0, 1.0, []) }

        func point(at dist: Double) -> Coordinate {
            for i in 1..<cum.count {
                if cum[i] >= dist {
                    let seg = cum[i] - cum[i - 1]
                    let f = seg > 0 ? (dist - cum[i - 1]) / seg : 0.0
                    return route[i - 1].lerp(to: route[i], f)
                }
            }
            return route.last!
        }

        var trimmed: [Coordinate] = [point(at: startDist)]
        for i in 1..<(route.count - 1) where cum[i] > startDist && cum[i] < endDist {
            trimmed.append(route[i])
        }
        trimmed.append(point(at: endDist))
        let masks = [
            PrivacyMask(center: route.first!, radiusMeters: cut),
            PrivacyMask(center: route.last!, radiusMeters: cut),
        ]
        return (trimmed, startDist / total, endDist / total, masks)
    }

    func isMasked(_ coordinate: Coordinate, paddingMeters: Double = 0) -> Bool {
        privacyMasks.contains { coordinate.distance(to: $0.center) < ($0.radiusMeters + paddingMeters) }
    }

    /// Builds a complete video plan for `recap`.
    /// `fallbackPlaceLabel` is used when the walk didn't touch a saved place (e.g. from CLGeocoder).
    static func make(
        recap: WalkRecap,
        fallbackPlaceLabel: String? = nil,
        hideStartAndFinish: Bool = false,
        calendar: Calendar = .current
    ) -> WalkVideoPlan {
        let rawRoute = recap.route.isEmpty ? recap.walk.points.map(\.coordinate) : recap.route
        let trimmedResult = hideStartAndFinish
            ? trimEndpoints(rawRoute)
            : (route: rawRoute, startFraction: 0.0, endFraction: 1.0, masks: [PrivacyMask]())
        let route = trimmedResult.route
        let startFrac = trimmedResult.startFraction
        let endFrac = trimmedResult.endFraction
        let privacyMasks = trimmedResult.masks
        func remap(_ at: Double) -> Double {
            guard endFrac > startFrac else { return at }
            return clamp((at - startFrac) / (endFrac - startFrac), 0.0, 1.0)
        }
        func inPrivacyZone(_ c: Coordinate) -> Bool {
            privacyMasks.contains { c.distance(to: $0.center) < $0.radiusMeters }
        }
        let primaryPlace = recap.places.first
        let placeCity = primaryPlace.flatMap { p in recap.after.first { $0.id == p.id } }

        let placeTitle: String
        if let place = primaryPlace {
            let detail = !place.detail.isEmpty ? place.detail : (placeCity?.detail ?? "")
            placeTitle = formatGlobalPlace(name: place.name, detail: detail)
        } else if let fallback = fallbackPlaceLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !fallback.isEmpty {
            placeTitle = fallback
        } else {
            placeTitle = "Walkies"
        }

        let timeLabel = timeOfDayLabel(for: recap.walk.startedAt, calendar: calendar)

        // Compute route Mercator bounds, unwrapping around the first point so antimeridian walks stay tight.
        let refX = route.first.map { mercatorX($0.lon) } ?? 0.5
        var minDX = Double.infinity, maxDX = -Double.infinity
        var minY = Double.infinity, maxY = -Double.infinity
        for p in route {
            let dx = shortestMercatorDeltaX(mercatorX(p.lon), from: refX)
            let y = mercatorY(p.lat)
            minDX = min(minDX, dx); maxDX = max(maxDX, dx)
            minY = min(minY, y); maxY = max(maxY, y)
        }
        if !minDX.isFinite {
            minDX = 0.0; maxDX = 0.0; minY = 0.5; maxY = 0.5
        }
        let midX = wrapMercatorX(refX + (minDX + maxDX) / 2.0)
        let midY = (minY + maxY) / 2.0
        let center = Coordinate(lat: lat(fromMercatorY: midY), lon: lon(fromMercatorX: midX))

        // Fit route nicely into the portrait 1080x1920 canvas with generous breathing room.
        // At least 450 m across so short strolls don't zoom into blurry rooftops.
        let cosLat = max(0.15, cos(center.lat * .pi / 180.0))
        let minNormSpan = 450.0 / (40_075_017.0 * cosLat)
        let spanX = max(maxDX - minDX, minNormSpan)
        let spanY = max(maxY - minY, minNormSpan)

        // During walk: fit inside 74% width (800px) and 44% height (845px).
        let targetW = Double(width) * 0.74
        let targetH = Double(height) * 0.44
        let worldPx = min(targetW / spanX, targetH / spanY)
        let zWalk = max(11.5, min(17.2, log2(max(worldPx / 256.0, 1.0))))

        // During finale: fit route cleanly inside the middle window between top brand banner and bottom stats card.
        let finaleW = Double(width) * 0.78
        let finaleH = Double(height) * 0.36
        let finaleWorldPx = min(finaleW / spanX, finaleH / spanY)
        let zFinale = min(zWalk - 0.22, max(11.0, min(16.9, log2(max(finaleWorldPx / 256.0, 1.0)))))

        // Country / state altitude start (~2,500–3,500 km wide).
        let zStart = min(5.6, zWalk - 4.0)

        // Build 5 evenly spaced Mercator zoom stops (country/state -> region -> metro -> suburb -> street).
        let stepCount = 4
        var stops: [ZoomStop] = []
        for i in 0...stepCount {
            let f = Double(i) / Double(stepCount)
            let z = zStart + (zWalk - zStart) * f
            stops.append(zoomStop(center: center, zoom: z))
        }

        // Timeline layout (snappy for Instagram/TikTok Stories: typically 10.5–14s).
        let introPartStart = 1.00
        let zoomStart = 1.20
        let walkStart = 3.50
        let drawDuration = min(5.8, max(3.6, recap.walk.duration / 600.0 * 1.4))

        // Cap mid-walk secret pop pauses to 3 so a giant walk stays punchy.
        // Omit secrets sitting inside a trimmed home-privacy zone.
        let videoSecrets = Array(recap.secrets.filter { !inPrivacyZone($0.coordinate) }.prefix(3))
        let secretPauseDuration = 1.45

        // Map route progress [0..1] -> video timestamp (accounting for secret pauses).
        func time(forProgress p: Double) -> Double {
            let clamped = max(0.0, min(1.0, p))
            var pausesBefore = 0.0
            for secret in videoSecrets where remap(secret.at) < clamped {
                pausesBefore += secretPauseDuration
            }
            return walkStart + clamped * drawDuration + pausesBefore
        }

        var timedSecrets: [TimedSecret] = []
        var accumulatedPause = 0.0
        for secret in videoSecrets {
            let start = walkStart + remap(secret.at) * drawDuration + accumulatedPause
            let end = start + secretPauseDuration
            timedSecrets.append(TimedSecret(secret: secret, start: start, end: end))
            accumulatedPause += secretPauseDuration
        }

        let walkEnd = walkStart + drawDuration + accumulatedPause
        let finaleHold = 3.50
        let totalDuration = walkEnd + finaleHold

        // Schedule reveals + combo index for climbing pentatonic pops (skipping masked endpoints
        // plus the ~75 m clearing-eraser radius so nearby holes don't punch into the privacy zone).
        var timedReveals: [TimedReveal] = []
        var combo = 0
        var lastPop = -10.0
        for rev in recap.reveals where !privacyMasks.contains(where: { rev.coordinate.distance(to: $0.center) < $0.radiusMeters + 75.0 }) {
            let t = time(forProgress: remap(rev.at))
            combo = (t - lastPop) < 0.6 ? combo + 1 : 0
            lastPop = t
            timedReveals.append(TimedReveal(reveal: rev, time: t, combo: combo))
        }

        // Build complete audio cue schedule.
        var cues: [AudioCue] = [
            AudioCue(time: 0.12, kind: .introChime),
            AudioCue(time: introPartStart - 0.05, kind: .cloudWhoosh(duration: walkStart - introPartStart)),
        ]
        for tr in timedReveals {
            cues.append(AudioCue(time: tr.time, kind: .tilePop(combo: tr.combo)))
        }
        for ts in timedSecrets {
            cues.append(AudioCue(time: ts.start, kind: .secretChime))
        }
        cues.append(AudioCue(time: walkEnd + 0.18, kind: .fanfare))
        if recap.newTiles > 0 {
            let ticks = min(6, recap.newTiles)
            for i in 0..<ticks {
                cues.append(AudioCue(time: walkEnd + 0.35 + Double(i) * 0.065, kind: .tick))
            }
        }

        return WalkVideoPlan(
            placeTitle: placeTitle,
            shortPlaceName: primaryPlace?.name,
            timeOfDayLabel: timeLabel,
            headline: headline(for: recap),
            route: route,
            privacyMasks: privacyMasks,
            walkCenter: center,
            walkMercatorX: midX,
            walkMercatorY: midY,
            zStart: zStart,
            zWalk: zWalk,
            zFinale: zFinale,
            zoomStops: stops,
            introPartStart: introPartStart,
            zoomStart: zoomStart,
            walkStart: walkStart,
            walkEnd: walkEnd,
            totalDuration: totalDuration,
            timedReveals: timedReveals,
            timedSecrets: timedSecrets,
            audioCues: cues
        )
    }

    static func zoomStop(center: Coordinate, zoom: Double) -> ZoomStop {
        let wp = 256.0 * pow(2.0, zoom)
        let cy = mercatorY(center.lat)
        // Add 10% margin so snapshots comfortably fill the 1080x1920 frame during cross-fades.
        let halfW = (Double(width) * 0.55) / wp
        let halfH = (Double(height) * 0.55) / wp
        let lonSpan = max(0.0005, min(300.0, halfW * 2.0 * 360.0))
        let north = lat(fromMercatorY: max(0.001, cy - halfH))
        let south = lat(fromMercatorY: min(0.999, cy + halfH))
        return ZoomStop(
            zoom: zoom,
            center: center,
            latSpan: max(0.0005, min(140.0, north - south)),
            lonSpan: lonSpan
        )
    }

    // MARK: Frame evaluation

    func routeProgress(at t: Double) -> Double {
        if t <= walkStart { return 0.0 }
        if t >= walkEnd { return 1.0 }
        let drawDuration = max(0.001, walkEnd - walkStart - Double(timedSecrets.count) * 1.45)
        var elapsedDrawing = t - walkStart
        for ts in timedSecrets {
            if t < ts.start {
                break
            } else if t <= ts.end {
                elapsedDrawing -= (t - ts.start)
                break
            } else {
                elapsedDrawing -= (ts.end - ts.start)
            }
        }
        return max(0.0, min(1.0, elapsedDrawing / drawDuration))
    }

    func activeSecret(at t: Double) -> TimedSecret? {
        timedSecrets.first { t >= $0.start && t <= $0.end + 0.25 }
    }

    func camera(at t: Double, widestMapZoom: Double? = nil) -> CameraState {
        let zoomP = Self.easeInOutCubic((t - zoomStart) / max(0.001, walkStart - zoomStart))
        let walkGrow = Self.clamp((t - walkStart) / max(0.001, walkEnd - walkStart), 0.0, 1.0)
        let fin = Self.easeInOutCubic((t - walkEnd) / 0.85)

        // Start at the widest map that loaded, even when only the street view arrived.
        let start = widestMapZoom ?? zStart
        var z = start + (zWalk - start) * zoomP
        z += 0.08 * walkGrow
        z = z + (zFinale - z) * fin

        let screenY = (960.0 + (1030.0 - 960.0) * zoomP) + (660.0 - 1030.0) * fin
        return CameraState(
            zoom: z,
            focusX: walkMercatorX,
            focusY: walkMercatorY,
            screenFocusX: Double(Self.width) * 0.5,
            screenFocusY: screenY
        )
    }

    static func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
        max(lo, min(hi, v))
    }

    static func easeOutCubic(_ x: Double) -> Double {
        let c = clamp(x, 0.0, 1.0)
        return 1.0 - pow(1.0 - c, 3.0)
    }

    static func easeInOutCubic(_ x: Double) -> Double {
        let c = clamp(x, 0.0, 1.0)
        return c < 0.5 ? 4.0 * c * c * c : 1.0 - pow(-2.0 * c + 2.0, 3.0) / 2.0
    }

    static func springOut(_ x: Double) -> Double {
        let c = clamp(x, 0.0, 1.0)
        if c == 0.0 || c == 1.0 { return c }
        return 1.0 + pow(2.0, -9.0 * c) * sin((c * 10.0 - 0.75) * (2.0 * .pi / 3.0)) * 0.42
    }
}
