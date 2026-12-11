package com.mikecann.walkies.model

import com.mikecann.walkies.grid.Coordinate
import java.util.Calendar
import java.util.Date
import kotlin.math.PI
import kotlin.math.atan
import kotlin.math.cos
import kotlin.math.ln
import kotlin.math.log2
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlin.math.sinh
import kotlin.math.tan

/**
 * Pure, deterministic choreography for a shareable 9:16 Walkies story video (WalkVideoPlan.swift):
 * global place naming, intro cloud curtain, country-to-street zoom pyramid, route & tile reveal
 * schedule, secret pops, finale framing, and audio cues.
 */
data class WalkVideoPlan(
    val placeTitle: String,
    val shortPlaceName: String?,
    val timeOfDayLabel: String,
    val headline: String,
    val route: List<Coordinate>,
    val walkCenter: Coordinate,
    val walkMercatorX: Double,
    val walkMercatorY: Double,
    val zStart: Double,
    val zWalk: Double,
    val zFinale: Double,
    val zoomStops: List<ZoomStop>,
    val introPartStart: Double,
    val zoomStart: Double,
    val walkStart: Double,
    val walkEnd: Double,
    val totalDuration: Double,
    val timedReveals: List<TimedReveal>,
    val timedSecrets: List<TimedSecret>,
    val audioCues: List<AudioCue>,
) {
    data class ZoomStop(
        val zoom: Double,
        val center: Coordinate,
        val latSpan: Double,
        val lonSpan: Double,
    )

    data class TimedReveal(
        val reveal: WalkRecap.Reveal,
        val time: Double,
        val combo: Int,
    )

    data class TimedSecret(
        val secret: WalkRecap.Secret,
        val start: Double,
        val end: Double,
    )

    data class CameraState(
        val zoom: Double,
        val focusX: Double,
        val focusY: Double,
        val screenFocusX: Double,
        val screenFocusY: Double,
    ) {
        val worldPixels: Double get() = 256.0 * 2.0.pow(zoom)

        fun screenX(mercatorX: Double): Double = shortestMercatorDeltaX(mercatorX, focusX) * worldPixels + screenFocusX
        fun screenY(mercatorY: Double): Double = (mercatorY - focusY) * worldPixels + screenFocusY
        fun screenX(coord: Coordinate): Double = screenX(mercatorX(coord.lon))
        fun screenY(coord: Coordinate): Double = screenY(mercatorY(coord.lat))
    }

    sealed interface AudioCueKind {
        data object IntroChime : AudioCueKind
        data class CloudWhoosh(val duration: Double) : AudioCueKind
        data class TilePop(val combo: Int) : AudioCueKind
        data object SecretChime : AudioCueKind
        data object Fanfare : AudioCueKind
        data object Tick : AudioCueKind
    }

    data class AudioCue(val time: Double, val kind: AudioCueKind)

    val totalFrames: Int get() = max(1, (totalDuration * FPS).roundToInt())

    fun routeProgress(t: Double): Double {
        if (t <= walkStart) return 0.0
        if (t >= walkEnd) return 1.0
        val drawDuration = max(0.001, walkEnd - walkStart - timedSecrets.size * SECRET_PAUSE)
        var elapsedDrawing = t - walkStart
        for (ts in timedSecrets) {
            if (t < ts.start) {
                break
            } else if (t <= ts.end) {
                elapsedDrawing -= (t - ts.start)
                break
            } else {
                elapsedDrawing -= (ts.end - ts.start)
            }
        }
        return clamp(elapsedDrawing / drawDuration, 0.0, 1.0)
    }

    fun activeSecret(t: Double): TimedSecret? =
        timedSecrets.firstOrNull { t >= it.start && t <= it.end + 0.25 }

    fun camera(t: Double): CameraState {
        val zoomP = easeInOutCubic((t - zoomStart) / max(0.001, walkStart - zoomStart))
        val walkGrow = clamp((t - walkStart) / max(0.001, walkEnd - walkStart), 0.0, 1.0)
        val fin = easeInOutCubic((t - walkEnd) / 0.85)

        var z = zStart + (zWalk - zStart) * zoomP
        z += 0.08 * walkGrow
        z += (zFinale - z) * fin

        val screenY = (960.0 + (1030.0 - 960.0) * zoomP) + (660.0 - 1030.0) * fin
        return CameraState(
            zoom = z,
            focusX = walkMercatorX,
            focusY = walkMercatorY,
            screenFocusX = WIDTH * 0.5,
            screenFocusY = screenY,
        )
    }

    companion object {
        const val WIDTH = 1080
        const val HEIGHT = 1920
        const val FPS = 30
        private const val SECRET_PAUSE = 1.45

        fun formatGlobalPlace(name: String, detail: String): String {
            val trimmedName = name.trim()
            val rawParts = detail
                .split(",")
                .map { it.trim() }
                .filter { it.isNotEmpty() }
                .filter { part -> !part.all { it.isDigit() || it == ' ' || it == '-' } }

            if (trimmedName.isEmpty()) {
                return rawParts.take(2).joinToString(", ")
            }
            val parts = rawParts.filter { !it.equals(trimmedName, ignoreCase = true) }
            if (parts.isEmpty()) return trimmedName
            val region = if (parts.size >= 2) parts[parts.size - 2] else parts[0]
            return "$trimmedName, $region"
        }

        fun timeOfDayLabel(date: SwiftDate, calendar: Calendar = Calendar.getInstance()): String {
            val local = (calendar.clone() as Calendar).apply {
                time = Date((date.epochSeconds * 1000.0).toLong())
            }
            return when (local.get(Calendar.HOUR_OF_DAY)) {
                in 5..10 -> "Morning walk"
                in 11..13 -> "Midday walk"
                in 14..16 -> "Afternoon walk"
                in 17..20 -> "Evening walk"
                else -> "Night walk"
            }
        }

        fun headline(recap: WalkRecap): String = when {
            recap.newTiles == 0 -> "Walk done. Every step counts."
            recap.isBest -> "Your best walk yet. That's a lot of sky cleared."
            recap.secrets.isNotEmpty() -> "And you turned up ${if (recap.secrets.size == 1) "a secret" else "some secrets"} on the way."
            recap.newTiles >= 30 -> "What a haul. A big chunk of cloud gone."
            else -> "Nice one. A few more clouds gone."
        }

        fun mercatorX(lon: Double): Double = (lon + 180.0) / 360.0

        fun mercatorY(lat: Double): Double {
            val clamped = clamp(lat, -85.05112878, 85.05112878)
            val rad = clamped * PI / 180.0
            return (1.0 - ln(tan(rad) + 1.0 / cos(rad)) / PI) / 2.0
        }

        fun lonFromMercatorX(x: Double): Double = x * 360.0 - 180.0

        fun latFromMercatorY(y: Double): Double {
            val n = PI * (1.0 - 2.0 * y)
            return atan(sinh(n)) * 180.0 / PI
        }

        fun shortestMercatorDeltaX(x: Double, originX: Double): Double {
            var d = x - originX
            while (d > 0.5) d -= 1.0
            while (d < -0.5) d += 1.0
            return d
        }

        fun wrapMercatorX(x: Double): Double {
            val r = x % 1.0
            return if (r < 0.0) r + 1.0 else r
        }

        fun make(
            recap: WalkRecap,
            fallbackPlaceLabel: String? = null,
            calendar: Calendar = Calendar.getInstance(),
        ): WalkVideoPlan {
            val route = recap.route.ifEmpty { recap.walk.points.map { it.coordinate } }
            val primaryPlace = recap.places.firstOrNull()
            val placeCity = primaryPlace?.let { p -> recap.after.firstOrNull { it.id == p.id } }

            val placeTitle = when {
                primaryPlace != null -> {
                    val detail = primaryPlace.detail.ifEmpty { placeCity?.detail.orEmpty() }
                    formatGlobalPlace(primaryPlace.name, detail)
                }
                !fallbackPlaceLabel.isNullOrBlank() -> fallbackPlaceLabel.trim()
                else -> "Walkies"
            }

            val timeLabel = timeOfDayLabel(recap.walk.startedAt, calendar)

            val refX = route.firstOrNull()?.let { mercatorX(it.lon) } ?: 0.5
            var minDX = Double.POSITIVE_INFINITY
            var maxDX = Double.NEGATIVE_INFINITY
            var minY = Double.POSITIVE_INFINITY
            var maxY = Double.NEGATIVE_INFINITY
            for (p in route) {
                val dx = shortestMercatorDeltaX(mercatorX(p.lon), refX)
                val y = mercatorY(p.lat)
                minDX = min(minDX, dx); maxDX = max(maxDX, dx)
                minY = min(minY, y); maxY = max(maxY, y)
            }
            if (!minDX.isFinite()) {
                minDX = 0.0; maxDX = 0.0; minY = 0.5; maxY = 0.5
            }
            val midX = wrapMercatorX(refX + (minDX + maxDX) / 2.0)
            val midY = (minY + maxY) / 2.0
            val center = Coordinate(latFromMercatorY(midY), lonFromMercatorX(midX))

            val cosLat = max(0.15, cos(center.lat * PI / 180.0))
            val minNormSpan = 450.0 / (40_075_017.0 * cosLat)
            val spanX = max(maxDX - minDX, minNormSpan)
            val spanY = max(maxY - minY, minNormSpan)

            val targetW = WIDTH * 0.74
            val targetH = HEIGHT * 0.44
            val worldPx = min(targetW / spanX, targetH / spanY)
            val zWalk = clamp(log2(max(worldPx / 256.0, 1.0)), 11.5, 17.2)

            val finaleW = WIDTH * 0.78
            val finaleH = HEIGHT * 0.36
            val finaleWorldPx = min(finaleW / spanX, finaleH / spanY)
            val zFinale = min(zWalk - 0.22, clamp(log2(max(finaleWorldPx / 256.0, 1.0)), 11.0, 16.9))

            val zStart = min(5.6, zWalk - 4.0)
            val stepCount = max(3, kotlin.math.ceil((zWalk - zStart) / 2.0).toInt())
            val stops = (0..stepCount).map { i ->
                val f = i.toDouble() / stepCount
                zoomStop(center, zStart + (zWalk - zStart) * f)
            }

            val introPartStart = 1.00
            val zoomStart = 1.20
            val walkStart = 3.50
            val drawDuration = clamp(recap.walk.duration() / 600.0 * 1.4, 3.6, 5.8)

            val videoSecrets = recap.secrets.take(3)
            fun timeForProgress(p: Double): Double {
                val c = clamp(p, 0.0, 1.0)
                var pausesBefore = 0.0
                for (secret in videoSecrets) {
                    if (secret.at < c) pausesBefore += SECRET_PAUSE
                }
                return walkStart + c * drawDuration + pausesBefore
            }

            val timedSecrets = ArrayList<TimedSecret>()
            var accPause = 0.0
            for (secret in videoSecrets) {
                val start = walkStart + clamp(secret.at, 0.0, 1.0) * drawDuration + accPause
                val end = start + SECRET_PAUSE
                timedSecrets.add(TimedSecret(secret, start, end))
                accPause += SECRET_PAUSE
            }

            val walkEnd = walkStart + drawDuration + accPause
            val totalDuration = walkEnd + 3.50

            val timedReveals = ArrayList<TimedReveal>()
            var combo = 0
            var lastPop = -10.0
            for (rev in recap.reveals) {
                val t = timeForProgress(rev.at)
                combo = if (t - lastPop < 0.6) combo + 1 else 0
                lastPop = t
                timedReveals.add(TimedReveal(rev, t, combo))
            }

            val cues = ArrayList<AudioCue>()
            cues.add(AudioCue(0.12, AudioCueKind.IntroChime))
            cues.add(AudioCue(introPartStart - 0.05, AudioCueKind.CloudWhoosh(walkStart - introPartStart)))
            for (tr in timedReveals) cues.add(AudioCue(tr.time, AudioCueKind.TilePop(tr.combo)))
            for (ts in timedSecrets) cues.add(AudioCue(ts.start, AudioCueKind.SecretChime))
            cues.add(AudioCue(walkEnd + 0.18, AudioCueKind.Fanfare))
            if (recap.newTiles > 0) {
                val ticks = min(6, recap.newTiles)
                for (i in 0 until ticks) {
                    cues.add(AudioCue(walkEnd + 0.35 + i * 0.065, AudioCueKind.Tick))
                }
            }

            return WalkVideoPlan(
                placeTitle = placeTitle,
                shortPlaceName = primaryPlace?.name,
                timeOfDayLabel = timeLabel,
                headline = headline(recap),
                route = route,
                walkCenter = center,
                walkMercatorX = midX,
                walkMercatorY = midY,
                zStart = zStart,
                zWalk = zWalk,
                zFinale = zFinale,
                zoomStops = stops,
                introPartStart = introPartStart,
                zoomStart = zoomStart,
                walkStart = walkStart,
                walkEnd = walkEnd,
                totalDuration = totalDuration,
                timedReveals = timedReveals,
                timedSecrets = timedSecrets,
                audioCues = cues,
            )
        }

        fun zoomStop(center: Coordinate, zoom: Double): ZoomStop {
            val wp = 256.0 * 2.0.pow(zoom)
            val cx = mercatorX(center.lon)
            val cy = mercatorY(center.lat)
            val halfW = (WIDTH * 0.55) / wp
            val halfH = (HEIGHT * 0.55) / wp
            val lonSpan = clamp(halfW * 2.0 * 360.0, 0.0005, 300.0)
            val north = latFromMercatorY(max(0.001, cy - halfH))
            val south = latFromMercatorY(min(0.999, cy + halfH))
            return ZoomStop(
                zoom = zoom,
                center = center,
                latSpan = clamp(north - south, 0.0005, 140.0),
                lonSpan = lonSpan,
            )
        }

        fun clamp(v: Double, lo: Double, hi: Double): Double = max(lo, min(hi, v))
        fun easeOutCubic(x: Double): Double = 1.0 - (1.0 - clamp(x, 0.0, 1.0)).pow(3.0)
        fun easeInOutCubic(x: Double): Double {
            val c = clamp(x, 0.0, 1.0)
            return if (c < 0.5) 4.0 * c * c * c else 1.0 - (-2.0 * c + 2.0).pow(3.0) / 2.0
        }
        fun springOut(x: Double): Double {
            val c = clamp(x, 0.0, 1.0)
            if (c == 0.0 || c == 1.0) return c
            return 1.0 + 2.0.pow(-9.0 * c) * sin((c * 10.0 - 0.75) * (2.0 * PI / 3.0)) * 0.42
        }
    }
}
