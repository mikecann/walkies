package com.mikecann.walkies.location

import com.mikecann.walkies.grid.Coordinate
import com.mikecann.walkies.model.TrackPoint
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.cos

private class FakeGps : Gps {
    override var mode = GpsMode.Off
}

private class FakeGeofence : Geofence {
    val placed = ArrayList<Coordinate>()
    var removed = 0
    override fun place(center: Coordinate, radius: Double) {
        placed.add(center)
    }
    override fun remove() {
        removed++
    }
}

private val home = Coordinate(-33.65, 115.35)

/** [metres] east of home. */
private fun east(metres: Double) = Coordinate(home.lat, home.lon + metres / (111_320.0 * cos(Math.toRadians(home.lat))))

class StationaryFenceTest {
    @Test
    fun theFirstGoodFixPlacesItWhenYoureNotOnAWalk() {
        val fence = StationaryFence()
        assertEquals(home, fence.add(home, 0.0, 10.0, stationary = false, walking = false))
        assertEquals(home, fence.center)
    }

    @Test
    fun vagueFixesAreIgnored() {
        val fence = StationaryFence()
        assertNull(fence.add(home, 0.0, 80.0, stationary = true, walking = false))
        assertNull(fence.add(home, 0.0, -1.0, stationary = true, walking = false))
        assertNull(fence.center)
    }

    @Test
    fun onAWalkItWaitsUntilYouStayPut() {
        val fence = StationaryFence()
        assertNull(fence.add(home, 0.0, 10.0, stationary = false, walking = true))
        assertNull(fence.add(east(10.0), 60.0, 10.0, stationary = false, walking = true))
        assertEquals(east(20.0), fence.add(east(20.0), 120.0, 10.0, stationary = false, walking = true))
        assertTrue(fence.settled(120.0))
    }

    @Test
    fun movingOnStartsTheClockAgain() {
        val fence = StationaryFence()
        fence.add(home, 0.0, 10.0, stationary = false, walking = true)
        assertNull(fence.add(east(200.0), 130.0, 10.0, stationary = false, walking = true))
        assertFalse(fence.settled(130.0))
        assertTrue(fence.settled(250.0))
    }

    @Test
    fun beingStillPlacesItStraightAway() {
        val fence = StationaryFence(home)
        assertEquals(east(500.0), fence.add(east(500.0), 0.0, 10.0, stationary = true, walking = false))
    }

    @Test
    fun itStaysPutWhileAWalkIsOpen() {
        val fence = StationaryFence(home)
        assertNull(fence.add(east(500.0), 0.0, 10.0, stationary = true, walking = true))
        assertNull(fence.add(east(500.0), StationaryFence.SETTLE_TIME, 10.0, stationary = false, walking = true))
        assertEquals(home, fence.center)
    }

    @Test
    fun itDoesntMoveForWobbleAroundTheSameSpot() {
        val fence = StationaryFence(home)
        assertNull(fence.add(east(20.0), 0.0, 10.0, stationary = true, walking = false))
        assertEquals(home, fence.center)
    }

    @Test
    fun resetForgetsIt() {
        val fence = StationaryFence(home)
        fence.add(home, 0.0, 10.0, stationary = false, walking = false)
        fence.reset()
        assertNull(fence.center)
        assertFalse(fence.settled(1000.0))
    }
}

class ActivityMotionTest {
    @Test
    fun nothingsKnownAtFirst() {
        val motion = ActivityMotion()
        assertFalse(motion.known)
        assertFalse(motion.onWheels)
        assertFalse(motion.still)
    }

    /** Switching always on off stops the chip, so nothing it said before still holds. */
    @Test
    fun whatTheChipLastSaidIsForgottenWhenItStops() {
        val motion = ActivityMotion()
        motion.transition(MotionActivity.InVehicle, entered = true)
        motion.transition(MotionActivity.Still, entered = true)
        assertTrue(motion.known && motion.onWheels && motion.still)
        motion.reset()
        assertFalse(motion.known)
        assertFalse(motion.onWheels)
        assertFalse(motion.still)
    }

    @Test
    fun carsAndBikesAreOnWheels() {
        for (activity in listOf(MotionActivity.InVehicle, MotionActivity.OnBicycle)) {
            val motion = ActivityMotion()
            assertTrue(motion.transition(activity, entered = true))
            assertTrue(motion.onWheels)
            assertFalse(motion.still)
        }
    }

    @Test
    fun onFootClearsWheels() {
        for (activity in listOf(MotionActivity.Walking, MotionActivity.Running, MotionActivity.OnFoot)) {
            val motion = ActivityMotion()
            motion.transition(MotionActivity.InVehicle, entered = true)
            assertTrue(motion.transition(activity, entered = true))
            assertFalse(motion.onWheels)
        }
    }

    @Test
    fun sittingAtTheLightsIsStillDriving() {
        val motion = ActivityMotion()
        motion.transition(MotionActivity.InVehicle, entered = true)
        assertFalse(motion.transition(MotionActivity.Still, entered = true))
        assertTrue(motion.still)
        assertTrue(motion.onWheels)
        assertTrue(motion.transition(MotionActivity.Still, entered = false))
        assertFalse(motion.still)
        assertTrue(motion.onWheels)
    }

    @Test
    fun leavingAnythingButStillChangesNothing() {
        val motion = ActivityMotion()
        motion.transition(MotionActivity.InVehicle, entered = true)
        assertFalse(motion.transition(MotionActivity.InVehicle, entered = false))
        assertTrue(motion.onWheels)
        assertFalse(motion.transition(MotionActivity.Walking, entered = false))
    }
}

class AlwaysOnTrackingTest {
    private var now = 1_000_000.0
    private val gps = FakeGps()
    private val geofence = FakeGeofence()
    private val motion = ActivityMotion()

    private fun tracking(center: Coordinate? = null) = AlwaysOnTracking(gps, geofence, motion, { now }, center)

    private fun fix(at: Coordinate, accuracy: Double = 10.0) = TrackPoint(at.lat, at.lon, now, accuracy)

    @Test
    fun offWhenAlwaysOnIsOffAndTheAppsClosed() {
        val t = tracking()
        t.update(alwaysOn = false, onScreen = false, walk = WalkState.None)
        assertEquals(GpsMode.Off, gps.mode)
    }

    @Test
    fun highWhileOnScreenOrOnAWalkYouStarted() {
        val t = tracking()
        t.update(alwaysOn = false, onScreen = true, walk = WalkState.None)
        assertEquals(GpsMode.High, gps.mode)
        t.update(alwaysOn = false, onScreen = false, walk = WalkState.Manual)
        assertEquals(GpsMode.High, gps.mode)
    }

    @Test
    fun alwaysOnStartsHighAndPlacesTheFenceAtTheFirstFix() {
        val t = tracking()
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        assertEquals(GpsMode.High, gps.mode)
        t.fix(fix(home))
        assertEquals(listOf(home), geofence.placed)
        assertEquals(home, t.fenceCenter)
    }

    @Test
    fun settlingWithoutTheMotionChipTurnsTheGpsDown() {
        val t = tracking()
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.fix(fix(home))
        now += 60
        t.tick()
        assertEquals(GpsMode.High, gps.mode)
        now += 61
        t.tick()
        assertEquals(GpsMode.Low, gps.mode)
    }

    @Test
    fun settlingWithTheMotionChipTurnsTheGpsOff() {
        val t = tracking()
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.motionChanged(MotionActivity.Walking, entered = true)
        t.fix(fix(home))
        now += StationaryFence.SETTLE_TIME + AlwaysOnTracking.WAKE_TIME
        t.tick()
        assertEquals(GpsMode.Off, gps.mode)
    }

    @Test
    fun beingStillTurnsItOffAndMovingTurnsItBackOn() {
        val t = tracking()
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.motionChanged(MotionActivity.Still, entered = true)
        assertEquals(GpsMode.Off, gps.mode)
        t.motionChanged(MotionActivity.Walking, entered = true)
        assertEquals(GpsMode.High, gps.mode)
    }

    @Test
    fun leavingTheFenceWakesItEvenIfTheChipStillSaysStill() {
        val t = tracking(home)
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.motionChanged(MotionActivity.Still, entered = true)
        assertEquals(GpsMode.Off, gps.mode)
        t.leftFence()
        assertEquals(GpsMode.High, gps.mode)
        // Stays up long enough to find out where you're going.
        now += AlwaysOnTracking.WAKE_TIME - 1
        t.tick()
        assertEquals(GpsMode.High, gps.mode)
        now += 2
        t.tick()
        assertEquals(GpsMode.Off, gps.mode)
    }

    @Test
    fun aFixOutsideTheFenceWakesItToo() {
        val t = tracking(home)
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.fix(fix(home))
        now += StationaryFence.SETTLE_TIME
        t.tick()
        assertEquals(GpsMode.Low, gps.mode)
        t.fix(fix(east(300.0), accuracy = 100.0))
        assertEquals(GpsMode.High, gps.mode)
    }

    private fun walking(at: Coordinate, speed: Double = 1.3) = TrackPoint(at.lat, at.lon, now, 5.0, speed = speed)

    /** Dad's walks on 2 Nov 2026 started 230 and 470 m out, on a light watch until then. */
    @Test
    fun walkingOutFromHomeCountsAsLeavingWithinAFewSteps() {
        val t = tracking(home)
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.motionChanged(MotionActivity.Still, entered = true)
        t.motionChanged(MotionActivity.Walking, entered = true)
        assertEquals(GpsMode.High, gps.mode)
        for (m in listOf(10.0, 25.0, 40.0, 60.0)) {
            now += 12
            t.fix(walking(east(m)))
        }
        // Well past the probe, still up: it counted as leaving.
        now += AlwaysOnTracking.PROBE_TIME
        t.fix(walking(east(90.0)))
        assertEquals(GpsMode.High, gps.mode)
    }

    /** Dad on 3 Nov 2026: 30 m from where the probe started had him leaving all over the garden. */
    @Test
    fun walkingRoundTheGardenIsNotLeaving() {
        val t = tracking(home)
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.motionChanged(MotionActivity.Still, entered = true)
        t.motionChanged(MotionActivity.Walking, entered = true)
        for (m in listOf(-40.0, -20.0, 0.0, 20.0, 40.0)) {
            now += 12
            t.fix(walking(east(m)))
        }
        now += AlwaysOnTracking.PROBE_TIME
        t.tick()
        assertEquals(GpsMode.Low, gps.mode)
    }

    @Test
    fun aVagueFixJustPastFiftyMetresIsNotLeaving() {
        val t = tracking(home)
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.motionChanged(MotionActivity.Still, entered = true)
        t.motionChanged(MotionActivity.Walking, entered = true)
        now += 12
        // 60 m out, but give or take 15 m it could still be 45.
        t.fix(TrackPoint(east(60.0).lat, east(60.0).lon, now, 15.0, speed = 1.3))
        now += AlwaysOnTracking.PROBE_TIME
        t.tick()
        assertEquals(GpsMode.Low, gps.mode)
    }

    @Test
    fun oneProbeEveryFewMinutesHoweverMuchYouPotterAbout() {
        val t = tracking(home)
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.motionChanged(MotionActivity.Walking, entered = true)
        assertEquals(GpsMode.High, gps.mode)
        now += 20
        t.motionChanged(MotionActivity.Still, entered = true)
        now += 60
        t.motionChanged(MotionActivity.Walking, entered = true)
        assertEquals(GpsMode.Low, gps.mode)
        now += AlwaysOnTracking.PROBE_AGAIN
        t.motionChanged(MotionActivity.Still, entered = true)
        t.motionChanged(MotionActivity.Walking, entered = true)
        assertEquals(GpsMode.High, gps.mode)
    }

    @Test
    fun aWalkRoundTheKitchenOnlyCostsTheProbe() {
        val t = tracking(home)
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.motionChanged(MotionActivity.Still, entered = true)
        t.motionChanged(MotionActivity.Walking, entered = true)
        assertEquals(GpsMode.High, gps.mode)
        repeat(6) {
            now += 10
            t.fix(walking(east(3.0), speed = 0.3))
        }
        now += AlwaysOnTracking.PROBE_TIME
        t.tick()
        // Two minutes round the same spot: settled again, so the GPS goes right off.
        assertEquals(GpsMode.Off, gps.mode)
    }

    @Test
    fun stoppingEndsTheProbe() {
        val t = tracking(home)
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.motionChanged(MotionActivity.Walking, entered = true)
        assertEquals(GpsMode.High, gps.mode)
        now += 10
        t.motionChanged(MotionActivity.Still, entered = true)
        assertEquals(GpsMode.Off, gps.mode)
    }

    @Test
    fun potteringAboutInsideTheFenceKeepsALightWatch() {
        val t = tracking(home)
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.motionChanged(MotionActivity.Still, entered = true)
        assertEquals(GpsMode.Off, gps.mode)
        // Picking the phone up, then walking round the house with a pending walk.
        t.motionChanged(MotionActivity.Still, entered = false)
        assertEquals(GpsMode.Low, gps.mode)
        t.motionChanged(MotionActivity.Walking, entered = true)
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.Pending)
        // A short look with the GPS first, then the light watch.
        assertEquals(GpsMode.High, gps.mode)
        now += AlwaysOnTracking.PROBE_TIME + 1
        t.fix(fix(east(40.0)))
        assertEquals(GpsMode.Low, gps.mode)
        // A vague Wi-Fi fix that could still be inside doesn't count as leaving.
        t.fix(fix(east(160.0), accuracy = 80.0))
        assertEquals(GpsMode.Low, gps.mode)
        // One that's plainly outside does.
        t.fix(fix(east(130.0), accuracy = 15.0))
        assertEquals(GpsMode.High, gps.mode)
    }

    @Test
    fun leavingTheFenceOnFootGoesHighUntilYouSettleSomewhereNew() {
        val t = tracking(home)
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.motionChanged(MotionActivity.Walking, entered = true)
        t.leftFence()
        assertEquals(GpsMode.High, gps.mode)
        // Still walking after the wake runs out: outside the fence, so it stays up.
        now += AlwaysOnTracking.WAKE_TIME + 1
        t.fix(fix(east(400.0)))
        assertEquals(GpsMode.High, gps.mode)
        // Settled at the shops: a new fence there, and a light watch again.
        val shops = east(400.0)
        now += StationaryFence.SETTLE_TIME
        t.fix(fix(shops))
        assertEquals(shops, t.fenceCenter)
        assertEquals(GpsMode.Off, gps.mode)
        t.motionChanged(MotionActivity.Walking, entered = true)
        now += AlwaysOnTracking.PROBE_TIME + 1
        t.tick()
        assertEquals(GpsMode.Low, gps.mode)
    }

    @Test
    fun comingHomeAfterAWalkGoesBackToALightWatch() {
        val t = tracking(home)
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.motionChanged(MotionActivity.Walking, entered = true)
        t.leftFence()
        now += AlwaysOnTracking.WAKE_TIME + 1
        t.fix(fix(east(500.0)))
        assertEquals(GpsMode.High, gps.mode)
        // Back home, within a few metres of where the fence already is, for a couple of minutes.
        t.fix(fix(east(10.0)))
        now += StationaryFence.SETTLE_TIME
        t.fix(fix(east(12.0)))
        assertEquals(home, t.fenceCenter)
        assertEquals(GpsMode.Off, gps.mode)
        t.motionChanged(MotionActivity.Walking, entered = true)
        now += AlwaysOnTracking.PROBE_TIME + 1
        t.tick()
        assertEquals(GpsMode.Low, gps.mode)
    }

    @Test
    fun drivingAwayFromTheFenceKeepsALightWatch() {
        val t = tracking(home)
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.motionChanged(MotionActivity.InVehicle, entered = true)
        // 20 minutes at 50 km/h, a fix every 30 s, every one of them outside the fence.
        for (i in 1..40) {
            now += 30
            t.fix(fix(east(i * 420.0)))
            t.tick()
            assertEquals(GpsMode.Low, gps.mode)
        }
        // Getting out and walking brings it straight back.
        t.motionChanged(MotionActivity.Walking, entered = true)
        assertEquals(GpsMode.High, gps.mode)
    }

    @Test
    fun drivingKeepsALightWatch() {
        val t = tracking()
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.motionChanged(MotionActivity.InVehicle, entered = true)
        now += AlwaysOnTracking.WAKE_TIME
        t.tick()
        assertEquals(GpsMode.Low, gps.mode)
        t.motionChanged(MotionActivity.Walking, entered = true)
        assertEquals(GpsMode.High, gps.mode)
    }

    @Test
    fun aPendingWalkStaysHighUnlessYoureStill() {
        val t = tracking()
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.Pending)
        assertEquals(GpsMode.High, gps.mode)
        t.motionChanged(MotionActivity.Still, entered = true)
        assertEquals(GpsMode.Off, gps.mode)
        // Confirming it does not keep GPS on while stationary.
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.Automatic)
        assertEquals(GpsMode.Off, gps.mode)
    }

    @Test
    fun aStillTransitionDoesNotCutAWakeShort() {
        val t = tracking(home)
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.leftFence()
        assertEquals(GpsMode.High, gps.mode)
        now += 5
        t.motionChanged(MotionActivity.Still, entered = true)
        assertEquals(GpsMode.High, gps.mode)
        now += AlwaysOnTracking.WAKE_TIME
        t.tick()
        assertEquals(GpsMode.Off, gps.mode)
    }

    /** Dad's Pixel, 1 Nov 2026: the chip still said still, so GPS went off and the fence followed him. */
    @Test
    fun aStillTheChipHasntCaughtUpOnDoesNotStopAWalkLeavingHome() {
        val t = tracking(home)
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.motionChanged(MotionActivity.Still, entered = true)
        t.leftFence()
        for (i in 1..60) {
            now += 5
            t.fix(TrackPoint(east(100.0 + i * 6.5).lat, east(100.0 + i * 6.5).lon, now, 8.0, speed = 1.3))
        }
        // Well past the wake: still up, and the fence is still at home.
        assertEquals(GpsMode.High, gps.mode)
        assertTrue(geofence.placed.isEmpty())
    }

    @Test
    fun aStillGpsFixDoesNotOverruleTheChip() {
        val t = tracking(home)
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.motionChanged(MotionActivity.Still, entered = true)
        t.leftFence()
        now += AlwaysOnTracking.WAKE_TIME + 1
        t.fix(TrackPoint(east(150.0).lat, east(150.0).lon, now, 8.0, speed = 0.2))
        assertEquals(GpsMode.Off, gps.mode)
    }

    @Test
    fun theWalkingFixThatClearedStillCanStillSettleYou() {
        // Settled somewhere else before, so only the tick can settle you here.
        val t = tracking(east(1000.0))
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.motionChanged(MotionActivity.Still, entered = true)
        // Delivered a few seconds after it was taken, then nothing more: you've stopped.
        val taken = now
        now += 4
        t.fix(TrackPoint(home.lat, home.lon, taken, 8.0, speed = 1.3))
        repeat(4) {
            now += 60
            t.tick()
        }
        assertEquals(listOf(home), geofence.placed)
    }

    /** Two minutes into a walk with no fixes yet, the minute tick settled you back on the last one, at home. */
    @Test
    fun theTickDoesNotSettleYouOnAFixFromBeforeYouSetOff() {
        val t = tracking(home)
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.motionChanged(MotionActivity.Still, entered = true)
        t.fix(fix(home))
        now += StationaryFence.SETTLE_TIME + 1
        t.fix(fix(home))
        assertEquals(GpsMode.Off, gps.mode)
        now += 60
        t.motionChanged(MotionActivity.Walking, entered = true)
        assertEquals(GpsMode.High, gps.mode)
        repeat(4) {
            now += 60
            t.tick()
        }
        assertEquals(GpsMode.Low, gps.mode)
    }

    @Test
    fun anAutomaticWalkRestsAndResumesInsideTheSameFence() {
        val t = tracking(home)
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.Automatic)
        t.motionChanged(MotionActivity.Walking, entered = true)
        assertEquals(GpsMode.High, gps.mode)
        t.motionChanged(MotionActivity.Still, entered = true)
        t.fix(fix(home))
        assertEquals(GpsMode.Off, gps.mode)
        now += 30
        // The model still owns the same walk during its ten-minute pause gap.
        t.motionChanged(MotionActivity.Walking, entered = true)
        assertEquals(GpsMode.High, gps.mode)
        t.fix(fix(east(10.0)))
        assertEquals(GpsMode.High, gps.mode)
    }

    @Test
    fun aManualWalkKeepsAccuracyWhenStillOrDriving() {
        val t = tracking(home)
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.Manual)
        t.motionChanged(MotionActivity.Still, entered = true)
        assertEquals(GpsMode.High, gps.mode)
        t.motionChanged(MotionActivity.InVehicle, entered = true)
        assertEquals(GpsMode.High, gps.mode)
    }

    @Test
    fun anAutomaticWalkTurnsDownInACar() {
        val t = tracking()
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.Automatic)
        t.motionChanged(MotionActivity.InVehicle, entered = true)
        assertEquals(GpsMode.Low, gps.mode)
    }

    @Test
    fun aSettledAutomaticWalkWithoutMotionKeepsALightWatch() {
        val t = tracking()
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.Automatic)
        t.fix(fix(home))
        now += AlwaysOnTracking.WAKE_TIME + StationaryFence.SETTLE_TIME
        t.fix(fix(home))
        assertEquals(GpsMode.Low, gps.mode)
        t.fix(fix(east(40.0)))
        assertEquals(GpsMode.High, gps.mode)
    }

    @Test
    fun theFenceMovesWhenYouSettleSomewhereNew() {
        val t = tracking()
        var saved: Coordinate? = null
        t.onFenceMoved = { saved = it }
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.fix(fix(home))
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.Automatic)
        val park = east(1000.0)
        now += 600
        t.fix(fix(park))
        assertEquals(1, geofence.placed.size)
        now += StationaryFence.SETTLE_TIME
        t.tick()
        // Not while the walk's still open: a pause on a walk isn't settling.
        assertEquals(1, geofence.placed.size)
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.tick()
        assertEquals(listOf(home, park), geofence.placed)
        assertEquals(park, saved)
    }

    /** Dad, 2 Nov 2026: a pause 280 m out moved the fence onto him, and the rest of the walk ran on a light watch. */
    @Test
    fun aPauseOnAWalkDoesNotMoveTheFenceOntoYou() {
        val t = tracking(home)
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.Pending)
        t.motionChanged(MotionActivity.Walking, entered = true)
        t.fix(fix(east(300.0)))
        assertEquals(GpsMode.High, gps.mode)
        now += AlwaysOnTracking.WAKE_TIME + 10
        t.motionChanged(MotionActivity.Still, entered = true)
        t.fix(fix(east(300.0)))
        now += 30
        t.motionChanged(MotionActivity.Walking, entered = true)
        t.fix(fix(east(320.0)))
        assertTrue(geofence.placed.isEmpty())
        assertEquals(GpsMode.High, gps.mode)
    }

    @Test
    fun cachedFixesDontPlaceIt() {
        val t = tracking()
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.fix(TrackPoint(home.lat, home.lon, now - 60, 10.0))
        assertTrue(geofence.placed.isEmpty())
    }

    @Test
    fun turningAlwaysOnOffRemovesTheFence() {
        val t = tracking(home)
        var saved: Coordinate? = home
        t.onFenceMoved = { saved = it }
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.update(alwaysOn = false, onScreen = false, walk = WalkState.None)
        assertEquals(1, geofence.removed)
        assertNull(t.fenceCenter)
        assertNull(saved)
        assertEquals(GpsMode.Off, gps.mode)
    }

    @Test
    fun theFenceGoesBackAfterARestart() {
        val t = tracking(home)
        t.restoreFence()
        assertTrue(geofence.placed.isEmpty())
        t.update(alwaysOn = true, onScreen = false, walk = WalkState.None)
        t.restoreFence()
        assertEquals(listOf(home), geofence.placed)
        assertNotNull(t.fenceCenter)
    }
}
