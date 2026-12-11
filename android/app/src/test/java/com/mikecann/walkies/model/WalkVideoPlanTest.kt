package com.mikecann.walkies.model

import com.mikecann.walkies.grid.Coordinate
import com.mikecann.walkies.grid.Hex
import com.mikecann.walkies.lore.LoreEntry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.UUID
import kotlin.math.abs

class WalkVideoPlanTest {
    @Test
    fun globalPlaceFormattingWorksAcrossCountriesAndRegions() {
        assertEquals("Geographe, Western Australia", WalkVideoPlan.formatGlobalPlace("Geographe", "Western Australia, Australia"))
        assertEquals("Geographe, Western Australia", WalkVideoPlan.formatGlobalPlace("Geographe", "City of Busselton, Western Australia, Australia"))
        assertEquals("Geographe, Western Australia", WalkVideoPlan.formatGlobalPlace("Geographe", "Geographe, Western Australia, 6280, Australia"))
        assertEquals("Shibuya, Tokyo", WalkVideoPlan.formatGlobalPlace("Shibuya", "Tokyo, Japan"))
        assertEquals("Mission District, California", WalkVideoPlan.formatGlobalPlace("Mission District", "San Francisco, California, United States"))
        assertEquals("Marina Bay, Singapore", WalkVideoPlan.formatGlobalPlace("Marina Bay", "Singapore"))
        assertEquals("Fremantle", WalkVideoPlan.formatGlobalPlace("Fremantle", ""))
        assertEquals("Perth, Western Australia", WalkVideoPlan.formatGlobalPlace("", "Perth, Western Australia, Australia"))
    }

    @Test
    fun timelineZoomPyramidSecretPauseAndAudioAreConsistent() {
        val startSec = 1_765_400_000.0
        val pts = listOf(
            TrackPoint(-33.6350, 115.3905, startSec, 5.0, 1.3),
            TrackPoint(-33.6335, 115.3940, startSec + 600, 5.0, 1.3),
            TrackPoint(-33.6310, 115.3960, startSec + 1200, 5.0, 1.3),
            TrackPoint(-33.6295, 115.3920, startSec + 1800, 5.0, 1.3),
        )
        val walk = Walk(
            startedAt = SwiftDate.epoch(startSec),
            endedAt = SwiftDate.epoch(startSec + 1800),
            points = pts,
            newTiles = 3,
            steps = 2400,
        )
        val cityId = UUID.randomUUID()
        val entry = LoreEntry(
            id = "kwilena-means-dolphin",
            title = "Kwilena Means Dolphin",
            body = "Story",
            category = "first-nations",
            place = LoreEntry.Place("Kwilena Park", -33.6322, 115.3961),
            suburb = "Geographe",
        )
        val reveals = listOf(
            WalkRecap.Reveal(cityId, Hex(1, 1), Coordinate(-33.6345, 115.3915), 0.15),
            WalkRecap.Reveal(cityId, Hex(2, 1), Coordinate(-33.6330, 115.3945), 0.45),
            WalkRecap.Reveal(cityId, Hex(3, 1), Coordinate(-33.6300, 115.3935), 0.85),
        )
        val recap = WalkRecap(
            walk = walk,
            route = pts.map { it.coordinate },
            routeTimes = listOf(0.0, 600.0, 1200.0, 1800.0),
            reveals = reveals,
            secrets = listOf(WalkRecap.Secret(entry, Coordinate(-33.6322, 115.3961), 0.60)),
            places = listOf(WalkRecap.Place(cityId, "Geographe", 0.31, 0.34, 3, 148, "City of Busselton, Western Australia, Australia")),
            prediction = null,
            isBest = false,
            before = emptyList(),
            after = emptyList(),
        )

        val plan = WalkVideoPlan.make(recap)
        assertEquals("Geographe, Western Australia", plan.placeTitle)
        assertTrue(plan.zoomStops.size >= 4)
        assertTrue(plan.zoomStops.first().zoom <= 6.0)
        assertEquals(plan.zWalk, plan.zoomStops.last().zoom, 1e-6)
        for (i in 1 until plan.zoomStops.size) {
            assertTrue(plan.zoomStops[i].zoom > plan.zoomStops[i - 1].zoom)
        }

        val camCountry = plan.camera(plan.zoomStart)
        val camWalk = plan.camera(plan.walkStart)
        val camFinale = plan.camera(plan.totalDuration)
        assertTrue(camCountry.zoom < 6.5)
        assertTrue(camWalk.zoom > 13.0)
        assertTrue(camFinale.zoom < camWalk.zoom)
        assertTrue(camFinale.screenFocusY < camWalk.screenFocusY)

        assertEquals(1, plan.timedSecrets.size)
        val sec = plan.timedSecrets[0]
        val pStart = plan.routeProgress(sec.start + 0.05)
        val pMid = plan.routeProgress((sec.start + sec.end) / 2.0)
        val pEnd = plan.routeProgress(sec.end - 0.05)
        assertTrue(abs(pStart - pMid) < 0.001)
        assertTrue(abs(pMid - pEnd) < 0.001)
        assertEquals(1.0, plan.routeProgress(plan.walkEnd), 1e-6)

        val pcm = WalkVideoAudio.synthesize(plan)
        val expectedSamples = kotlin.math.round(plan.totalDuration * WalkVideoAudio.SAMPLE_RATE).toInt() * 2
        assertEquals(expectedSamples, pcm.size)
        assertTrue(pcm.any { abs(it.toInt()) > 1000 })
    }

    @Test
    fun antimeridianWalkStaysCenteredAndCalendarIsNotMutated() {
        val startSec = 1_765_400_000.0
        val pts = listOf(
            TrackPoint(-16.800, 179.996, startSec, 5.0, 1.3),
            TrackPoint(-16.801, -179.996, startSec + 600, 5.0, 1.3),
        )
        val walk = Walk(startedAt = SwiftDate.epoch(startSec), endedAt = SwiftDate.epoch(startSec + 600), points = pts)
        val recap = WalkRecap(
            walk = walk, route = pts.map { it.coordinate }, routeTimes = listOf(0.0, 600.0),
            reveals = emptyList(), secrets = emptyList(), places = emptyList(),
            prediction = null, isBest = false, before = emptyList(), after = emptyList(),
        )
        val sharedCal = java.util.Calendar.getInstance().apply { timeInMillis = 123_456_789L }
        val plan = WalkVideoPlan.make(recap, fallbackPlaceLabel = "Taveuni, Fiji", calendar = sharedCal)
        assertEquals(123_456_789L, sharedCal.timeInMillis)
        assertTrue(abs(plan.walkCenter.lon) > 179.9)
        assertTrue(plan.zWalk > 14.5)
        val cam = plan.camera(plan.walkStart)
        val x0 = cam.screenX(pts[0].coordinate)
        val x1 = cam.screenX(pts[1].coordinate)
        assertTrue(x0 > 0 && x0 < WalkVideoPlan.WIDTH)
        assertTrue(x1 > 0 && x1 < WalkVideoPlan.WIDTH)
    }

    @Test
    fun hideStartAndFinishTrimsEndpointsAndMasksNearbyReveals() {
        val startSec = 1_765_400_000.0
        val pts = (0..12).map { i ->
            TrackPoint(-33.6350 + i * 0.0009, 115.3940, startSec + i * 60, 5.0, 1.4)
        }
        val walk = Walk(startedAt = SwiftDate.epoch(startSec), endedAt = SwiftDate.epoch(startSec + 720), points = pts, newTiles = 3)
        val cityId = UUID.randomUUID()
        val reveals = listOf(
            WalkRecap.Reveal(cityId, Hex(0, 0), pts[0].coordinate, 0.02),
            WalkRecap.Reveal(cityId, Hex(0, 1), pts[6].coordinate, 0.50),
            WalkRecap.Reveal(cityId, Hex(0, 2), pts[12].coordinate, 0.98),
        )
        val recap = WalkRecap(
            walk = walk, route = pts.map { it.coordinate }, routeTimes = (0..12).map { it * 60.0 },
            reveals = reveals, secrets = emptyList(), places = emptyList(),
            prediction = null, isBest = false, before = emptyList(), after = emptyList(),
        )

        val full = WalkVideoPlan.make(recap, hideStartAndFinish = false)
        val hidden = WalkVideoPlan.make(recap, hideStartAndFinish = true)
        assertTrue(full.privacyMasks.isEmpty())
        assertEquals(2, hidden.privacyMasks.size)
        assertTrue(hidden.route.first().distance(pts.first().coordinate) > 130.0)
        assertTrue(hidden.route.last().distance(pts.last().coordinate) > 130.0)
        assertEquals(1, hidden.timedReveals.size)
        assertEquals(Hex(0, 1), hidden.timedReveals[0].reveal.hex)

        // Short walks (< 350 m) are left untouched.
        val tinyPts = listOf(
            TrackPoint(-33.6350, 115.3940, startSec, 5.0, 1.3),
            TrackPoint(-33.6340, 115.3940, startSec + 80, 5.0, 1.3),
        )
        val tinyWalk = Walk(startedAt = SwiftDate.epoch(startSec), endedAt = SwiftDate.epoch(startSec + 80), points = tinyPts)
        val tinyRecap = WalkRecap(
            walk = tinyWalk, route = tinyPts.map { it.coordinate }, routeTimes = listOf(0.0, 80.0),
            reveals = emptyList(), secrets = emptyList(), places = emptyList(),
            prediction = null, isBest = false, before = emptyList(), after = emptyList(),
        )
        val tinyPlan = WalkVideoPlan.make(tinyRecap, hideStartAndFinish = true)
        assertTrue(tinyPlan.privacyMasks.isEmpty())
        assertEquals(2, tinyPlan.route.size)
    }
}
