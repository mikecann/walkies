package com.mikecann.walkies.sync

import com.mikecann.walkies.AppModel
import com.mikecann.walkies.FakeLocation
import com.mikecann.walkies.FakeSettings
import com.mikecann.walkies.convex.ConvexClient
import com.mikecann.walkies.grid.Coordinate
import com.mikecann.walkies.grid.Hex
import com.mikecann.walkies.grid.HexGrid
import com.mikecann.walkies.grid.Vec2
import com.mikecann.walkies.model.Codec
import com.mikecann.walkies.model.Ledger
import com.mikecann.walkies.model.SwiftDate
import com.mikecann.walkies.model.TrackPoint
import com.mikecann.walkies.model.Walk
import com.mikecann.walkies.model.uuidString
import com.mikecann.walkies.place.Boundary
import com.mikecann.walkies.place.City
import com.mikecann.walkies.place.GeoPolygon
import com.mikecann.walkies.place.PlaceResult
import com.mikecann.walkies.repoRoot
import com.mikecann.walkies.store.Store
import com.mikecann.walkies.tempStore
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.withContext
import kotlinx.coroutines.yield
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.util.concurrent.TimeUnit
import kotlin.coroutines.CoroutineContext

/**
 * Sync must never lose places or walks: not from a file that won't load, a bad
 * download, a sign-out mid-sync or someone else signing in on the same phone.
 * SyncSafetyTests.swift, plus the shape of what goes up.
 */
class SyncSafetyTest {
    private fun city(name: String = "Test place"): City {
        val base = HexGrid.hex(containing = Coordinate(12.345, 45.678))
        val ring = listOf(Vec2(-1000.0, -1000.0), Vec2(1000.0, -1000.0), Vec2(1000.0, 1000.0), Vec2(-1000.0, 1000.0))
            .map { HexGrid.projection.unproject(HexGrid.centre(base) + it) }
        return City(
            name = name, detail = "Tests",
            boundary = Boundary(listOf(GeoPolygon(ring, emptyList()))),
            tiles = (0 until 20).mapTo(LinkedHashSet()) { Hex(base.q + it, base.r) },
            visited = setOf(base), roads = emptyList(),
        )
    }

    private fun walk(n: Int, city: City): Walk {
        val date = SwiftDate.now().plus(-(n + 1) * 86400.0)
        val centre = HexGrid.centre(HexGrid.hex(containing = city.boundary.centre))
        val points = listOf(0.0, 15.0, 30.0).mapIndexed { i, x ->
            val c = HexGrid.projection.unproject(centre + Vec2(x, 0.0))
            TrackPoint(c.lat, c.lon, date.epochSeconds + i * 20, 5.0, speed = 1.0)
        }
        return Walk(startedAt = date, endedAt = date.plus(600.0), points = points, distance = 300.0, newTiles = 1)
    }

    private fun model(store: Store) = AppModel(store, FakeSettings(), FakeLocation())

    private fun client(server: FakeServer) = ConvexClient(server.backend, "token", server)

    private fun CoroutineScope.engine(
        model: AppModel,
        store: Store,
        server: FakeServer,
        signedIn: () -> Boolean = { true },
        userId: () -> String? = { null },
    ) = SyncEngine(model, store, signedIn, userId, makeClient = { client(server) }, scope = this)

    @Test
    fun corruptCitiesFileNeverDeletesFromTheAccount() = runBlocking {
        val (store, root) = tempStore()
        val place = city()
        store.save(listOf(place))
        val server = FakeServer()
        val model = model(store)
        val engine = engine(model, store, server)
        engine.sync()
        assertEquals(SyncEngine.Status.Idle, engine.status)
        assertEquals(1, server.places.size)

        store.flush()
        File(root, "cities.json").writeText("not json")
        val relaunched = model(store)
        assertTrue(relaunched.cities.isEmpty())
        assertTrue(root.list()!!.any { it.startsWith("cities.corrupt-") })
        val again = engine(relaunched, store, server)
        again.sync()
        assertEquals(SyncEngine.Status.Idle, again.status)
        assertFalse("sync:deletePlace" in server.paths)
        assertEquals(1, server.places.size)
        // Pull brings it back.
        assertEquals(listOf(place.id), relaunched.cities.map { it.id })
        assertEquals(listOf(place.id), store.loadCities().map { it.id })
    }

    @Test
    fun stepsTheOtherPhoneGotLaterFillInWithoutDownloadingTheWalkAgain() = runBlocking {
        val (store, _) = tempStore()
        val place = city()
        store.save(listOf(place))
        val walk = walk(0, place)
        store.save(walk)
        val server = FakeServer()
        server.seed(walk)
        val model = model(store)
        val engine = engine(model, store, server)
        engine.sync()
        assertEquals(null, model.walks.single().steps)
        // The phone that recorded it got its count later, and sent it up again.
        server.walkSteps[walk.id.uuidString] = 4321.0
        engine.sync()
        assertEquals(4321, model.walks.single().steps)
        assertEquals(4321, store.loadWalks().single().steps)
        assertFalse("sync:walkUrls" in server.paths)
        assertTrue(server.paths.count { it == "sync:saveWalk" } <= 1)
    }

    @Test
    fun aWalkGoesUpWithItsStepsOnItsRow() = runBlocking {
        val (store, _) = tempStore()
        val place = city()
        store.save(listOf(place))
        val walk = walk(0, place).copy(steps = 987)
        store.save(walk)
        val server = FakeServer()
        val model = model(store)
        engine(model, store, server).sync()
        assertEquals(987.0, server.walkSteps[walk.id.uuidString])
    }

    @Test
    fun aWalkCreditedWhileItsGoingUpIsSentAgain() = runBlocking {
        val (store, _) = tempStore()
        val place = city()
        store.save(listOf(place))
        val walk = walk(0, place)
        store.save(walk)
        val server = FakeServer()
        val model = model(store)
        val engine = engine(model, store, server)
        // A place adds itself and credits the walk just as the older copy is going up.
        server.answers["sync:saveWalk"] = {
            server.answers.remove("sync:saveWalk")
            model.walksChanged?.invoke(listOf(walk.id))
            JsonNull
        }
        engine.sync()
        assertFalse(walk.id in store.loadSyncState().uploadedWalks)
        engine.sync()
        assertEquals(2, server.paths.count { it == "sync:saveWalk" })
        assertTrue(walk.id in store.loadSyncState().uploadedWalks)
    }

    @Test
    fun deletedPlacesArePushedOnceAndNotPulledBack() = runBlocking {
        val (store, _) = tempStore()
        val keep = city("Keep")
        val gone = city("Gone")
        store.save(listOf(keep, gone))
        val server = FakeServer()
        val model = model(store)
        val engine = engine(model, store, server)
        engine.sync()
        assertEquals(2, server.places.size)

        model.deleteCity(gone.id)
        assertEquals(setOf(gone.id), store.loadSyncState().deletedPlaces)
        assertEquals(1, engine.waiting)
        // Survives a relaunch before there's signal.
        val relaunched = engine(model, store, server)
        relaunched.sync()
        assertEquals(SyncEngine.Status.Idle, relaunched.status)
        assertEquals(listOf(gone.id.uuidString), server.deleted)
        assertEquals(listOf(keep.id.uuidString), server.places.keys.sorted())
        assertTrue(store.loadSyncState().deletedPlaces.isNullOrEmpty())
        assertEquals(listOf(keep.id), model.cities.map { it.id })
        relaunched.sync()
        assertEquals(1, server.deleted.size)
        assertEquals(0, relaunched.waiting)
    }

    @Test
    fun aPlaceDeletedHereIsNotPulledBackBeforeTheDeleteIsSent() = runBlocking {
        val (store, _) = tempStore()
        val gone = city("Gone")
        store.save(listOf(gone))
        val server = FakeServer()
        val model = model(store)
        val engine = engine(model, store, server)
        engine.sync()
        model.deleteCity(gone.id)
        // The delete doesn't get through, but nothing may bring the place back meanwhile.
        server.failures["sync:deletePlace"] = """{"status":"error","errorMessage":"Server Error"}"""
        engine.sync()
        assertEquals(SyncEngine.Status.Failed("Server Error"), engine.status)
        assertTrue(model.cities.isEmpty())
        assertEquals(setOf(gone.id), store.loadSyncState().deletedPlaces)
    }

    @Test
    fun aPlaceDeletedOnAnotherPhoneGoesFromThisOneUnlessItWasAddedAgain() = runBlocking {
        val server = FakeServer()
        val gone = city("Gone").copy(id = City.idForOsm(4242))
        val (storeA, _) = tempStore()
        storeA.save(listOf(gone))
        val modelA = model(storeA)
        val engineA = engine(modelA, storeA, server)
        engineA.sync()
        modelA.deleteCity(gone.id)
        engineA.sync()
        assertEquals(listOf(gone.id.uuidString), server.deletedPlaces.keys.toList())

        // B still has its copy from before, walked since, so it's waiting to go up.
        val (storeB, _) = tempStore()
        storeB.save(listOf(gone.copy(updatedAt = SwiftDate.now().plus(60.0))))
        val modelB = model(storeB)
        val engineB = engine(modelB, storeB, server)
        engineB.sync()
        assertEquals(SyncEngine.Status.Idle, engineB.status)
        assertTrue("B kept a place deleted on A", modelB.cities.isEmpty())
        assertTrue("B's old copy went back up", gone.id.uuidString !in server.places)
        assertEquals(0, engineB.waiting)
        // The account already knows: B doesn't send a delete of its own.
        assertEquals(1, server.paths.count { it == "sync:deletePlace" })
        assertTrue(storeB.loadSyncState().deletedPlaces.isNullOrEmpty())
        assertTrue(gone.id !in storeB.loadSyncState().uploadedPlaces)
        // And it doesn't add itself again on B next time you walk there.
        assertTrue(modelB.autoPlaces.declinedPlaces.any { it.name == "Gone" })
        // A phone that never had it doesn't add it by itself either.
        val (fresh, _) = tempStore()
        val modelFresh = model(fresh)
        engine(modelFresh, fresh, server).sync()
        assertTrue(modelFresh.cities.isEmpty())
        assertTrue(
            "A fresh phone would add a place deleted in the account",
            modelFresh.autoPlaces.isDeclined(PlaceResult(1, "Gone", "", "suburb", gone.boundary, 0.0, osmId = 4242)),
        )

        // Added again on B later: a new generation of the same suburb, which A picks up.
        modelB.add(gone.copy(updatedAt = null), selecting = false)
        engineB.sync()
        engineA.sync()
        assertEquals(listOf(gone.id), modelA.cities.map { it.id })
        assertEquals(listOf(gone.id), modelB.cities.map { it.id })
        assertEquals(1, server.placeGeneration[gone.id.uuidString])
        // The deletion stays, so a phone's copy from before it still can't replace the new one.
        assertEquals(mapOf(gone.id.uuidString to 0), server.deletedPlaces.toMap())
        val live = server.places.getValue(gone.id.uuidString)
        val (storeC, _) = tempStore()
        val stale = SwiftDate.now().plus(600.0)
        storeC.save(listOf(gone.copy(updatedAt = stale)))
        val modelC = model(storeC)
        engine(modelC, storeC, server).sync()
        assertEquals("C's old copy replaced the new one", live, server.places.getValue(gone.id.uuidString))
        // C's copy never heard which generation it is, so it could be from before the delete:
        // it's dropped and the live one comes down.
        assertEquals(listOf(gone.id), modelC.cities.map { it.id })
        assertTrue("C kept its stale copy", modelC.cities.single().lastChanged < stale)
    }

    @Test
    fun aSnapshotWithoutDeletedPlacesStillSyncs() = runBlocking {
        // A server from before deletes reached other phones leaves the field out.
        val (store, _) = tempStore()
        val place = city()
        val server = FakeServer()
        server.seed(place)
        server.answers["sync:snapshot"] = { _ ->
            buildJsonObject {
                put("places", buildJsonArray {
                    add(buildJsonObject {
                        put("clientId", place.id.uuidString)
                        put("updatedAt", place.lastChanged.ms)
                        put("url", "https://files.walkies.test/${place.id.uuidString}")
                    })
                })
                put("walks", JsonArray(emptyList()))
                put("secrets", JsonArray(emptyList()))
                put("progress", JsonNull)
            }
        }
        val model = model(store)
        val engine = engine(model, store, server)
        engine.sync()
        assertEquals(SyncEngine.Status.Idle, engine.status)
        assertEquals(listOf(place.id), model.cities.map { it.id })
    }

    @Test
    fun oneBadDownloadDoesNotHoldBackTheRest() = runBlocking {
        val (store, _) = tempStore()
        val place = city()
        val walks = (0 until 3).map { walk(it, place) }
        val server = FakeServer()
        server.seed(place)
        for (walk in walks) server.seed(walk)
        server.fail(walks[0].id)
        server.garble(walks[1].id)
        val model = model(store)
        val engine = engine(model, store, server)
        engine.sync()
        assertTrue("Expected the failed download to show", engine.status is SyncEngine.Status.Failed)
        assertEquals(listOf(place.id), model.cities.map { it.id })
        assertEquals(listOf(walks[2].id), model.walks.map { it.id })
        assertEquals(setOf(walks[2].id), store.loadSyncState().uploadedWalks)

        // The failed one comes next time; the unreadable one is skipped without failing the sync.
        server.fail(null)
        engine.sync()
        assertEquals(SyncEngine.Status.Idle, engine.status)
        assertEquals(setOf(walks[0].id, walks[2].id), model.walks.map { it.id }.toSet())
        // Links are only asked for the walks this phone hasn't got.
        assertEquals("false", server.calls.last { it.path == "sync:snapshot" }.args["walkUrls"]!!.jsonPrimitive.content)
    }

    @Test
    fun placesOnlyAddThemselvesOnceEveryPlaceHasComeDown() = runBlocking {
        val (store, _) = tempStore()
        val place = city()
        val server = FakeServer()
        server.seed(place)
        server.fail(place.id)
        val model = model(store)
        val engine = engine(model, store, server)
        engine.sync()
        // The place didn't download, so one adding itself could be a second copy of it.
        assertFalse(model.accountPulled)
        server.fail(null)
        engine.sync()
        assertEquals(listOf(place.id), model.cities.map { it.id })
        assertTrue(model.accountPulled)

        // One that won't read on this version keeps them waiting too.
        val (otherStore, _) = tempStore()
        val other = FakeServer()
        other.seed(place)
        other.garble(place.id)
        val fresh = model(otherStore)
        val otherEngine = engine(fresh, otherStore, other)
        otherEngine.sync()
        assertEquals(SyncEngine.Status.Idle, otherEngine.status)
        assertTrue(fresh.cities.isEmpty())
        assertFalse(fresh.accountPulled)
    }

    @Test
    fun signingOutDuringAPullLeavesNothingBehind() = runBlocking {
        val (store, _) = tempStore()
        val place = city()
        val server = FakeServer()
        server.seed(place)
        for (n in 0 until 3) server.seed(walk(n, place))
        server.pauseDownloads()
        val model = model(store)
        var signedIn = true
        val engine = engine(model, store, server, signedIn = { signedIn })
        val syncing = launch { engine.sync() }
        withContext(Dispatchers.IO) { assertTrue(server.downloadStarted.await(10, TimeUnit.SECONDS)) }
        val wiping = launch { engine.wipe() }
        yield()
        server.resumeDownloads()
        wiping.join()
        signedIn = false
        syncing.join()
        delay(50)
        assertTrue(model.cities.isEmpty())
        assertTrue(model.walks.isEmpty())
        assertTrue(store.loadCities().isEmpty())
        assertTrue(store.loadWalks().isEmpty())
        assertTrue(store.loadSyncState().uploadedPlaces.isEmpty())
        assertEquals(SyncEngine.Status.Idle, engine.status)
    }

    @Test(timeout = 20000)
    fun signingOutBeforeLaunchHasWorkedOutHistoryDoesntLeaveSyncWaitingForIt() = runBlocking {
        val (store, _) = tempStore()
        val place = city()
        store.save(listOf(place))
        store.save(walk(0, place))
        // The launch's history backfill never gets to run.
        val held = ArrayDeque<Runnable>()
        val dispatcher = object : CoroutineDispatcher() {
            override fun dispatch(context: CoroutineContext, block: Runnable) { held.add(block) }
        }
        val model = AppModel(store, FakeSettings(), FakeLocation(), historyScope = CoroutineScope(dispatcher))
        assertFalse(model.historyReady)
        val server = FakeServer()
        val engine = engine(model, store, server)
        engine.wipe()
        // Whoever signs in next has a place in their account to bring down.
        val theirs = city("Theirs")
        server.seed(theirs)
        val finished = withTimeoutOrNull(5000) { engine.sync(); true } ?: false
        assertTrue("sync waited for ever on history the sign-out threw away", finished)
        assertEquals(listOf(theirs.id), model.cities.map { it.id })
    }

    @Test
    fun aWalkThatChangesWhileAnEarlierOneGoesUpIsSentAsItIsNow() = runBlocking {
        val (store, _) = tempStore()
        val place = city()
        store.save(listOf(place))
        val older = walk(1, place)
        val newer = walk(0, place).copy(stepsPending = true)
        store.save(older)
        store.save(newer)
        var reply: ((Int?) -> Unit)? = null
        val model = AppModel(store, FakeSettings(), FakeLocation(), stepQuery = { _, _, done -> reply = done })
        assertTrue("the newer walk's steps are asked for at launch", reply != null)
        val server = FakeServer()
        val engine = engine(model, store, server)
        // The phone answers for the newer walk while the older one is going up.
        server.answers["sync:saveWalk"] = {
            server.answers.remove("sync:saveWalk")
            reply!!(4321)
            JsonNull
        }
        engine.sync()
        engine.sync()
        assertEquals("a walk that changed while an earlier one went up was sent as its older copy", 4321.0, server.walkSteps[newer.id.uuidString])
    }

    @Test
    fun aPlaceDeletedWhileItsNewerCopyDownloadsStaysDeleted() = runBlocking {
        val (store, _) = tempStore()
        val place = city()
        store.save(listOf(place))
        val server = FakeServer()
        val model = model(store)
        val engine = engine(model, store, server)
        engine.sync()
        assertEquals(1, server.places.size)
        // Another phone walked there since, so the account's copy is newer and comes down.
        server.seed(place.copy(visited = place.visited + place.tiles.last(), updatedAt = place.lastChanged.plus(3600.0)))
        server.pauseDownloads()
        val syncing = launch { engine.sync() }
        withContext(Dispatchers.IO) { assertTrue(server.downloadStarted.await(10, TimeUnit.SECONDS)) }
        model.deleteCity(place.id)
        server.resumeDownloads()
        syncing.join()
        assertTrue("a place deleted while its newer copy was downloading came back", model.cities.none { it.id == place.id })
        engine.sync()
        assertFalse("a place deleted while its newer copy was downloading went back up", place.id.uuidString in server.places)
        assertTrue(model.cities.isEmpty())
        assertTrue(store.loadCities().isEmpty())
    }

    /**
     * A phone that adds a suburb before it's heard the account has it can't bring it back
     * when another phone deletes that copy meanwhile: it joins the generation it knew of.
     */
    @Test
    fun aPlaceAddedBeforeHearingOfItStaysDeletedWhenDeletedElsewhere() = runBlocking {
        val server = FakeServer()
        val place = city()
        val (storeB, _) = tempStore()
        storeB.save(listOf(place))
        val modelB = model(storeB)
        val engineB = engine(modelB, storeB, server)
        engineB.sync()

        // A adds the same suburb without having synced, then B deletes it.
        val (storeA, _) = tempStore()
        val modelA = model(storeA)
        val engineA = engine(modelA, storeA, server)
        modelA.add(place.copy(updatedAt = null), selecting = false)
        modelB.deleteCity(place.id)
        engineB.sync()
        engineA.sync()
        assertEquals(SyncEngine.Status.Idle, engineA.status)
        assertTrue("A's copy brought back a place deleted on B", server.places.isEmpty())
        assertTrue(modelA.cities.isEmpty())
        assertEquals(0, engineA.waiting)

        // Added again on A now it knows: that one's new.
        modelA.add(place.copy(updatedAt = null), selecting = false)
        engineA.sync()
        assertEquals(listOf(place.id.uuidString), server.places.keys.toList())
        assertEquals(1, server.placeGeneration[place.id.uuidString])
    }

    /**
     * Deleting, adding and deleting a place again offline is still the one delete of the
     * copy this phone had: it can't take the same suburb added again on another phone.
     */
    @Test
    fun deletingTwiceOfflineOnlyTakesTheCopyThisPhoneHad() = runBlocking {
        val server = FakeServer()
        val place = city()
        val (storeA, _) = tempStore()
        storeA.save(listOf(place))
        val modelA = model(storeA)
        val engineA = engine(modelA, storeA, server)
        engineA.sync()
        val (storeB, _) = tempStore()
        val modelB = model(storeB)
        val engineB = engine(modelB, storeB, server)
        engineB.sync()

        // B deletes it and adds it again.
        val copy = place.copy(updatedAt = null)
        modelB.deleteCity(place.id)
        engineB.sync()
        modelB.add(copy, selecting = false)
        engineB.sync()
        assertEquals(listOf(place.id.uuidString), server.places.keys.toList())

        // A, offline all along, deletes it, adds it and deletes it again.
        modelA.deleteCity(place.id)
        modelA.add(copy, selecting = false)
        modelA.deleteCity(place.id)
        engineA.sync()
        assertEquals("A's deletes took B's re-add", listOf(place.id.uuidString), server.places.keys.toList())
        assertEquals(listOf(place.id), modelA.cities.map { it.id })
    }

    /**
     * The app stopping after a delete was queued but before the places file was saved
     * without it brings the place back on this phone. It's still deleted, not added again.
     */
    @Test
    fun aDeleteCutShortByTheAppStoppingStaysADelete() = runBlocking {
        val server = FakeServer()
        val place = city()
        val (store, _) = tempStore()
        store.save(listOf(place))
        val model = model(store)
        engine(model, store, server).sync()
        assertEquals(1, server.places.size)
        // As the delete leaves it if the app stops at once: queued, but the place still saved.
        store.saveSyncState(store.loadSyncState().copy(deletedPlaces = setOf(place.id), deletedPlaceGenerations = mapOf(place.id to 0)))

        val relaunched = model(store)
        assertEquals(listOf(place.id), relaunched.cities.map { it.id })
        val engine = engine(relaunched, store, server)
        engine.sync()
        assertTrue("a delete cut short went up as a re-add", server.places.isEmpty())
        assertTrue(relaunched.cities.isEmpty())
        assertEquals(0, engine.waiting)
    }

    /**
     * Places added and deleted on a phone before it ever signed in were only ever on that
     * phone: signing in doesn't delete the account's copy of the same suburb.
     */
    @Test
    fun aDeleteFromBeforeSigningInLeavesTheAccountAlone() = runBlocking {
        val server = FakeServer()
        val place = city()
        val (storeA, _) = tempStore()
        storeA.save(listOf(place))
        val modelA = model(storeA)
        engine(modelA, storeA, server, userId = { "alice" }).sync()

        // A new phone, not signed in yet: the same suburb added and deleted there.
        val (storeB, _) = tempStore()
        val modelB = model(storeB)
        var signedIn = false
        val engineB = engine(modelB, storeB, server, signedIn = { signedIn }, userId = { if (signedIn) "alice" else null })
        modelB.add(place.copy(updatedAt = null), selecting = false)
        modelB.deleteCity(place.id)
        signedIn = true
        engineB.sync()
        assertEquals(listOf(place.id.uuidString), server.places.keys.toList())
        assertEquals(listOf(place.id), modelB.cities.map { it.id })
    }

    /**
     * Places made on a phone before it signed in go up to the account, even when that
     * account deleted the same suburb: they hold outings nothing else does (aGuestKeepsAPlaceTheirAccountDeletedEarlier on the iPhone).
     */
    @Test
    fun placesFromBeforeSigningInSurviveTheAccountDeletingThemEarlier() = runBlocking {
        val server = FakeServer()
        val place = city()
        val (storeNew, _) = tempStore()
        storeNew.save(listOf(place))

        // Alice had the same suburb on her own phone, and deleted it.
        val (storeA, _) = tempStore()
        storeA.save(listOf(place))
        val modelA = model(storeA)
        val engineA = engine(modelA, storeA, server, userId = { "alice" })
        engineA.sync()
        modelA.deleteCity(place.id)
        engineA.sync()
        assertTrue(server.places.isEmpty())

        // The phone that added it before that delete signs in as Alice for the first time.
        val modelNew = model(storeNew)
        engine(modelNew, storeNew, server, userId = { "alice" }).sync()
        assertEquals(listOf(place.id), modelNew.cities.map { it.id })
        assertEquals(listOf(place.id.uuidString), server.places.keys.toList())
        engineA.sync()
        assertEquals(listOf(place.id), modelA.cities.map { it.id })
    }

    @Test
    fun someoneElseSigningInStartsFromTheirOwnAccount() = runBlocking {
        val (store, _) = tempStore()
        val place = city()
        store.save(listOf(place))
        store.save(walk(0, place))
        val server = FakeServer()

        // Data from before owners were recorded belongs to whoever syncs it first.
        val model = model(store)
        val alice = engine(model, store, server, userId = { "alice" })
        alice.sync()
        assertEquals("alice", store.loadOwner())
        assertEquals(1, model.cities.size)

        val relaunched = model(store)
        val bobServer = FakeServer()
        val bob = engine(relaunched, store, bobServer, userId = { "bob" })
        bob.sync()
        assertEquals(SyncEngine.Status.Idle, bob.status)
        assertTrue(relaunched.cities.isEmpty())
        assertTrue(relaunched.walks.isEmpty())
        assertTrue(store.loadCities().isEmpty())
        assertTrue(store.loadWalks().isEmpty())
        assertEquals("bob", store.loadOwner())
        assertFalse("sync:savePlace" in bobServer.paths)
        assertFalse("sync:saveWalk" in bobServer.paths)
    }

    @Test
    fun pushedBlobsAndArgumentsAreTheIPhonesShape() = runBlocking {
        val (store, _) = tempStore()
        val place = city()
        val saved = walk(0, place)
        store.save(listOf(place))
        store.save(saved)
        val server = FakeServer()
        val model = model(store)
        val engine = engine(model, store, server)
        engine.sync()
        assertEquals(SyncEngine.Status.Idle, engine.status)

        val saves = server.calls.filter { it.path.startsWith("sync:save") || it.path == "sync:deletePlace" }
        assertEquals(listOf("sync:savePlace", "sync:saveWalk", "sync:saveProgress"), saves.map { it.path })
        for (call in saves) assertEquals(2, call.args["gridVersion"]!!.jsonPrimitive.int)
        assertTrue(server.calls.all { it.token == "token" })

        val walkCall = saves[1]
        assertEquals(saved.id.uuidString, walkCall.args["clientId"]!!.jsonPrimitive.content)
        assertEquals(saved.startedAt.ms, walkCall.args["startedAt"]!!.jsonPrimitive.content.toDouble(), 0.0)
        assertEquals(saved.endedAt!!.ms, walkCall.args["endedAt"]!!.jsonPrimitive.content.toDouble(), 0.0)
        // The blob is exactly what the store writes, which the iPhone reads (see FixtureTest).
        val blob = server.files.getValue(walkCall.args["file"]!!.jsonPrimitive.content).decodeToString()
        assertEquals(Codec.walk(model.walks.single()).toString(), blob)
        assertEquals(model.walks.single(), Codec.walk(Codec.parse(blob)))

        val placeCall = saves[0]
        val cityBlob = server.files.getValue(placeCall.args["file"]!!.jsonPrimitive.content).decodeToString()
        assertEquals(model.cities.single(), Codec.city(Codec.parse(cityBlob)))
        assertEquals(model.cities.single().lastChanged.ms, placeCall.args["updatedAt"]!!.jsonPrimitive.content.toDouble(), 0.0)

        assertEquals(SyncEngine.progressJSON(Ledger()), saves[2].args["ledger"]!!.jsonPrimitive.content)
        // Nothing goes up twice.
        val before = server.calls.size
        engine.sync()
        assertEquals(listOf("sync:snapshot"), server.calls.drop(before).map { it.path })
        assertEquals(0, engine.waiting)
    }

    @Test
    fun offlineKeepsEverythingAndSaysSo() = runBlocking {
        val (store, _) = tempStore()
        store.save(listOf(city()))
        val server = FakeServer()
        server.offline = true
        val model = model(store)
        val engine = engine(model, store, server)
        engine.sync()
        assertEquals(SyncEngine.Status.Failed("Offline"), engine.status)
        assertEquals(1, model.cities.size)
        // The place and the empty ledger.
        assertEquals(2, engine.waiting)
        assertNull(engine.lastSynced)
    }

    @Test
    fun theLedgerIsComparedInTheIPhonesSortedKeyForm() {
        val ledger = Codec.ledger(Codec.parse(File(repoRoot(), "shared/fixtures/ios/progress.json").readText()))
        val expected = """{"claims":[{"choice":"shells.50","level":2},{"choice":"spyglasses.2","level":3}],""" +
            """"equipped":{"celebration":"celebration.confetti","clouds":"clouds.classic","cover":"cover.red","marker":"marker.paw","trail":"trail.teal","updatedAt":1790000200.75},""" +
            """"offers":[{"choices":["shells.50","marker.paw","spyglasses.2"],"level":2},{"choices":["spyglasses.2"],"level":3}],""" +
            """"purchases":[{"at":1790000000.5,"cost":60,"id":"9C1F2E3D-0000-4000-8000-00000000000A","item":"spyglass"},{"at":1790000001,"cost":120,"id":"P-2","item":"marker.paw"}],""" +
            """"spyglasses":[{"at":1790000100.125,"centre":[-33.6391,115.3602],"id":"S-1","secretId":"geographe-jetty"}]}"""
        assertEquals(expected, SyncEngine.progressJSON(ledger))
        // Slashes are escaped, as JSONEncoder does without .withoutEscapingSlashes.
        assertEquals("""{"a\/b":"c\"d"}""", Codec.sortedKeys(buildJsonObject { put("a/b", "c\"d") }))
    }

    @Test
    fun pulledProgressAndSecretsMergeWithWhatsHere() = runBlocking {
        val (store, _) = tempStore()
        val server = FakeServer()
        val remote = Ledger(claims = listOf(Ledger.Claim(2, "shells.50")))
        server.answers["sync:snapshot"] = {
            buildJsonObject {
                put("places", JsonArray(emptyList()))
                put("walks", JsonArray(emptyList()))
                put("secrets", buildJsonArray {
                    add(buildJsonObject {
                        put("secretId", "geographe-jetty")
                        put("foundAt", JsonPrimitive(1_790_000_000_000.0))
                    })
                })
                put("progress", SyncEngine.progressJSON(remote))
            }
        }
        val model = model(store)
        val engine = engine(model, store, server)
        engine.sync()
        assertEquals(SyncEngine.Status.Idle, engine.status)
        assertEquals(remote.claims, model.ledger.claims)
        assertEquals(1_790_000_000.0, model.foundStickers.getValue("geographe-jetty").epochSeconds, 1e-3)
        assertEquals(remote, store.loadProgress())
        assertEquals(0, engine.waiting)
    }

    /**
     * A pull saves another phone's walks before replaying them into places, which takes a
     * while on a new phone. They're the account's own copies, so they're down as sent before
     * then: a pull cut short there (the app stopped, the sync cancelled) never sends this
     * phone's downloaded copy back over the account's.
     */
    @Test
    fun walksAPullSavesAreAlreadyDownAsSent() = runBlocking {
        val (store, _) = tempStore()
        val place = city()
        val other = walk(0, place)
        val server = FakeServer()
        server.seed(place)
        server.seed(other)
        val model = model(store)
        var sentWhenSaved: Boolean? = null
        model.listen {
            if (sentWhenSaved == null && store.loadWalks().any { it.id == other.id }) {
                sentWhenSaved = other.id in store.loadSyncState().uploadedWalks
            }
        }
        engine(model, store, server).sync()
        assertEquals(true, sentWhenSaved)
        assertFalse("sync:saveWalk" in server.paths)
    }
}
