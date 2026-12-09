package com.mikecann.walkies.sync

import com.mikecann.walkies.AppModel
import com.mikecann.walkies.FakeLocation
import com.mikecann.walkies.FakeSettings
import com.mikecann.walkies.convex.Backend
import com.mikecann.walkies.convex.ConvexClient
import com.mikecann.walkies.convex.Http
import com.mikecann.walkies.grid.Coordinate
import com.mikecann.walkies.grid.HexGrid
import com.mikecann.walkies.grid.Vec2
import com.mikecann.walkies.model.Codec
import com.mikecann.walkies.model.Ledger
import com.mikecann.walkies.model.SwiftDate
import com.mikecann.walkies.model.TrackPoint
import com.mikecann.walkies.model.uuidString
import com.mikecann.walkies.place.Boundary
import com.mikecann.walkies.place.City
import com.mikecann.walkies.place.CityBuilder
import com.mikecann.walkies.place.GeoPolygon
import com.mikecann.walkies.place.PlaceResult
import com.mikecann.walkies.store.Store
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import org.junit.Assert.fail
import org.junit.Test
import org.junit.runner.RunWith
import org.junit.runners.Parameterized
import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.ContinuationInterceptor
import kotlin.coroutines.CoroutineContext

/**
 * Random runs of three phones on one account: two signed in from the start and one
 * that starts on an account of its own and signs in partway (RandomSyncTests.swift).
 * Walks are recorded, step counts come in late, places are added and deleted, syncs
 * fail or the app is killed mid-sync, phones relaunch, sign out, sign back in and
 * reinstall. Whatever order that happens in, three things must hold:
 *
 * - Sign out never says everything's saved while something isn't in the account.
 * - No walk is ever lost, and the account ends up with each walk's step count.
 * - Once every phone syncs, they all have the whole account.
 *
 * Android has no guest accounts, so the third phone's "guest" is an account of its own
 * (guest-c), and signing in from it is what Android has: sign out, which the app only
 * lets through once nothing's waiting, then sign in as alice. Nothing claims guest-c's
 * account, so its walks stay there.
 *
 * And a fourth, as deleting is the one thing that isn't adding: a place deleted on
 * purpose stays deleted, from the account and all its phones.
 *
 * Each seed is one run. A failing one prints its seed and every step, and replays
 * exactly with WALKIES_SYNC_SEED=<seed>. WALKIES_SYNC_SEEDS=<count> runs more seeds, from
 * WALKIES_SYNC_FIRST_SEED (1 unless set; CI sets a new one each run).
 */
@RunWith(Parameterized::class)
class RandomSyncTest(private val seed: Long) {
    companion object {
        @JvmStatic
        @Parameterized.Parameters(name = "seed {0}")
        fun seeds(): List<Long> {
            System.getenv("WALKIES_SYNC_SEED")?.toLongOrNull()?.let { return listOf(it) }
            val count = System.getenv("WALKIES_SYNC_SEEDS")?.toIntOrNull() ?: 25
            // CI starts somewhere new each run, so the seeds tried add up over time.
            val first = System.getenv("WALKIES_SYNC_FIRST_SEED")?.toLongOrNull() ?: 1
            return (0 until maxOf(count, 1)).map { first + it }
        }
    }

    @Test(timeout = 120_000)
    fun noWalkIsLostWhateverOrderThingsHappenIn() = runBlocking {
        val run = SyncRun(seed, this)
        try {
            run.play(steps = 60)
            if (System.getenv("WALKIES_SYNC_LOG") != null) println("Seed $seed:\n" + run.log.joinToString("\n"))
        } catch (failure: SyncRun.Broken) {
            fail("Seed $seed broke a rule at step ${failure.step}: ${failure.rule}\n" +
                "Replay with WALKIES_SYNC_SEED=$seed. What happened:\n" + run.log.joinToString("\n"))
        } finally {
            run.cleanUp()
        }
    }
}

// The run

class SyncRun(val seed: Long, private val main: CoroutineScope) {
    class Broken(val step: Int, val rule: String) : Exception(rule)

    private class KnownWalk(val endedAt: SwiftDate, val steps: Int?)

    private var random = SeededRandom(seed.toULong())
    private val mainContext: CoroutineContext = main.coroutineContext[ContinuationInterceptor]!!
    val clock = FakeClock()
    val server = AccountsServer(seed.toULong(), mainContext)
    val base: File = (System.getenv("WALKIES_TEST_ROOT")?.let(::File) ?: Files.createTempDirectory("WalkiesRandomSyncTest").toFile())
        .resolve("seed-$seed-${UUID.randomUUID()}")
    val log = ArrayList<String>()
    private var step = 0

    var phones: List<RandomPhone> = emptyList()
    /** Every finished walk any phone has had, with the latest end and step count seen. */
    private val knownWalks = LinkedHashMap<UUID, KnownWalk>()
    private var placesMade = 0
    /**
     * Places deleted on purpose, by account, with the phones they were deleted on and the
     * newest generation deleted (null: whatever the account had, for a place from before
     * the phone's first sign-in that the account hadn't numbered).
     */
    private val deletedPlaces = LinkedHashMap<Pair<String, UUID>, Deleted>()
    private class Deleted(val phones: MutableSet<String>, var generation: Int?)
    /** Places deleted at some point, so one can be added again. */
    private val deletedIndexes = HashSet<Int>()
    private val placeNames = HashMap<UUID, String>()

    suspend fun cleanUp() {
        for (phone in phones) phone.kill()
        // Calls left hanging by killed apps fail now, so their syncs can finish (cancelled) before the folder goes.
        server.releaseHungCalls()
        withTimeoutOrNull(10_000) { for (phone in phones) phone.joinDeadSyncs() }
        base.deleteRecursively()
    }

    suspend fun play(steps: Int) {
        phones = listOf(
            RandomPhone("A", File(base, "A"), user = "alice", isGuest = false, mainContext),
            RandomPhone("B", File(base, "B"), user = "alice", isGuest = false, mainContext),
            RandomPhone("C", File(base, "C"), user = "guest-c", isGuest = true, mainContext),
        )
        for (phone in phones) phone.launch(clock, server)

        for (n in 1..steps) {
            step = n
            clock.advance(3600.0)
            takeAStep()
            checkNothingSaysSavedThatIsnt()
            noteWalks()
        }
        settle()
    }

    // Steps

    private suspend fun takeAStep() {
        val phone = phones[random.below(phones.size)]
        when (random.below(100)) {
            in 0 until 22 -> recordWalk(phone)
            in 22 until 30 -> addPlace(phone)
            in 30 until 34 -> deletePlace(phone)
            in 34 until 46 -> deliverSteps(phone)
            in 46 until 70 -> sync(phone)
            in 70 until 80 -> killMidSync(phone)
            in 80 until 85 -> relaunch(phone)
            in 85 until 90 -> signOutIfSaved(phone)
            in 90 until 93 -> signIn(phone)
            in 93 until 96 -> reinstall(phone)
            else -> guestSignsIn(phone)
        }
    }

    private suspend fun recordWalk(phone: RandomPhone) {
        // Signed out, Android shows only the sign-in screen: there's no starting a walk.
        val model = phone.model ?: return
        if (phone.user == null || model.activeWalk != null) return
        // Through one of the places, or somewhere new.
        val x = if (model.cities.isEmpty() || random.below(4) == 0) {
            random.below(8) * 2000.0 + random.below(1500)
        } else {
            placeX(model.cities[random.below(model.cities.size)]) - 700 + random.below(800)
        }
        val y = random.below(1200) - 600.0
        model.startWalk()
        if (model.activeWalk == null) return
        val fixes = 6 + random.below(10)
        for (i in 0 until fixes) {
            clock.advance(30.0)
            model.record(location(x + i * 40, y, clock.now))
        }
        model.endWalk()
        model.waitForHistory()
        say("${phone.name} walked $fixes fixes at x ${x.toInt()}")
    }

    private fun addPlace(phone: RandomPhone) {
        val model = phone.model ?: return
        val user = phone.user ?: return
        // Sometimes the same suburb again after it was deleted, on any phone.
        val again = deletedIndexes.filter { index -> model.cities.none { it.osmId == 9000L + index } }.sorted()
        val index: Int
        if (again.isNotEmpty() && (placesMade >= 6 || random.below(3) == 0)) {
            index = again[random.below(again.size)]
        } else {
            if (placesMade >= 6) return
            placesMade++
            index = placesMade
        }
        val city = CityBuilder.build(RandomPlaces.place(index), emptyList(), model.walks)
        // Added again since it was deleted, so the delete no longer covers it.
        deletedPlaces.remove(user to city.id)
        model.add(city, selecting = false, builtFrom = model.walks)
        say("${phone.name} added place $index${if (index in deletedIndexes) " again" else ""}")
    }

    private fun deletePlace(phone: RandomPhone) {
        val model = phone.model ?: return
        if (phone.user == null || model.cities.isEmpty()) return
        val city = model.cities[random.below(model.cities.size)]
        city.osmId?.let { deletedIndexes.add((it - 9000).toInt()) }
        val state = phone.store?.loadSyncState()
        // As SyncEngine.deleted works it out.
        val after = state?.addedPlaces?.get(city.id)
        val generation = when {
            state?.addedAnyway?.contains(city.id) == true -> null
            after != null -> after + 1
            else -> state?.placeGenerations?.get(city.id)
        }
        val deleted = deletedPlaces.getOrPut(phone.user!! to city.id) { Deleted(HashSet(), generation) }
        deleted.phones.add(phone.name)
        val old = deleted.generation
        deleted.generation = if (old != null && generation != null) maxOf(old, generation) else null
        model.deleteCity(city.id)
        placeNames[city.id] = city.name
        say("${phone.name} deleted ${city.name}")
    }

    private fun deliverSteps(phone: RandomPhone) {
        val reply = phone.steps.deliverOne(random) ?: return
        say("${phone.name} step count came in: ${reply.count ?: "none"}")
    }

    private suspend fun sync(phone: RandomPhone) {
        val engine = phone.engine ?: return
        val faults = if (random.below(3) == 0) 0.2 else 0.0
        server.setFaultRate(faults)
        // Half the time something happens on the phone while the sync's part way.
        if (random.below(2) == 0) {
            server.interleave(phone.name, afterCalls = 1 + random.below(10)) { somethingHappens(phone) }
        }
        engine.sync()
        // A sign-out started mid-sync waits for the sync it stopped.
        phone.finishSigningOut()
        server.setFaultRate(0.0)
        server.interleave(null, afterCalls = 0, action = null)
        say("${phone.name} synced (faults $faults): ${engine.status}")
    }

    /** One thing on the phone while its sync waits for the server. Runs on the main thread, as the app would. */
    private suspend fun somethingHappens(phone: RandomPhone) {
        say("${phone.name} mid-sync:")
        when (random.below(5)) {
            0 -> recordWalk(phone)
            1 -> addPlace(phone)
            2 -> deletePlace(phone)
            3 -> guestSignsIn(phone, midSync = true)
            else -> deliverSteps(phone)
        }
    }

    /**
     * The app's killed while a sync is part way: one request never comes back, maybe
     * after the server's done it, and the phone launches again from what's on disk.
     */
    private suspend fun killMidSync(phone: RandomPhone) {
        val engine = phone.engine ?: return
        if (phone.user == null) return
        val after = 1 + random.below(14)
        val isApplied = random.below(2) == 0
        server.hang(phone.name, afterCalls = after, isApplied = isApplied)
        val isFinished = AtomicBoolean(false)
        val syncing = phone.startSync { engine.sync(); isFinished.set(true) }
        while (!isFinished.get() && !server.isHung(phone.name)) delay(1)
        server.hang(null, afterCalls = 0, isApplied = false)
        if (isFinished.get()) {
            syncing.join()
            say("${phone.name} synced before it could be killed: ${engine.status}")
            return
        }
        // What it had written to disk stays; what it was waiting on never arrives.
        phone.store?.flush()
        phone.kill()
        phone.launch(clock, server)
        say("${phone.name} killed after $after calls (${if (isApplied) "done" else "not done"} on the server), relaunched")
    }

    private fun relaunch(phone: RandomPhone) {
        phone.store?.flush()
        phone.kill()
        phone.launch(clock, server)
        say("${phone.name} relaunched")
    }

    /**
     * Sign out wipes the phone, so the app warns while anything's waiting; this only
     * goes ahead when it says everything's saved.
     */
    private suspend fun signOutIfSaved(phone: RandomPhone) {
        val engine = phone.engine ?: return
        if (phone.user == null || phone.isGuest || engine.waiting != 0 || engine.status != SyncEngine.Status.Idle ||
            phone.model?.activeWalk != null) return
        engine.wipe()
        phone.user = null
        say("${phone.name} signed out")
    }

    private fun signIn(phone: RandomPhone) {
        if (phone.user != null) return
        phone.user = "alice"
        phone.isGuest = false
        phone.engine?.schedule()
        say("${phone.name} signed in")
    }

    /**
     * The app's deleted and installed again: everything on the phone is gone, the
     * session too (Android keeps it in the Keystore, which goes with the app), so the
     * same account signs in again. Only once everything's gone up: a reinstall loses
     * anything that hadn't. The iPhone does this only for its guest, whose session
     * survives in the Keychain; Android has no guest, so any phone does.
     */
    private fun reinstall(phone: RandomPhone) {
        val engine = phone.engine ?: return
        val user = phone.user ?: return
        if (engine.waiting != 0 || engine.status != SyncEngine.Status.Idle || phone.model?.activeWalk != null) return
        phone.store?.flush()
        phone.kill()
        phone.root.deleteRecursively()
        phone.launch(clock, server)
        phone.user = user
        phone.engine?.schedule()
        say("${phone.name} reinstalled, signed in again as $user")
    }

    /**
     * The third phone moves to alice's account. The iPhone claims its guest account;
     * Android has no claim, so it's one of the two ways another account gets onto an
     * Android phone, only once nothing's waiting (sign out warns otherwise, and the
     * second way drops anything that hadn't gone up, as SyncEngine.claimLocalData says):
     *
     * - Sign out, then sign in as alice. Mid-sync, the sign-out stops the sync in
     *   flight, and alice is signed in once it has.
     * - The session runs out and alice signs in over the top: the next sync, a couple of
     *   seconds later on the phone and straight away here, finds the phone's data is
     *   guest-c's and starts again from alice's account.
     */
    private suspend fun guestSignsIn(phone: RandomPhone, midSync: Boolean = false) {
        val engine = phone.engine ?: return
        val guest = phone.user ?: return
        if (!phone.isGuest || engine.waiting != 0 || phone.model?.activeWalk != null) return
        phone.isGuest = false
        if (midSync) {
            // Not waited for here: the sync it stops is waiting for this to finish.
            phone.signingOut = main.launch(start = CoroutineStart.UNDISPATCHED) {
                engine.wipe()
                phone.user = "alice"
                engine.schedule()
                say("${phone.name} signed out of $guest and in as alice")
            }
        } else if (random.below(2) == 0) {
            engine.wipe()
            phone.user = "alice"
            engine.schedule()
            say("${phone.name} signed out of $guest and in as alice")
        } else {
            phone.user = "alice"
            engine.sync()
            say("${phone.name}'s $guest session ran out, alice signed in: ${engine.status}")
        }
    }

    // Rules

    /**
     * Whenever a phone that's signed in and not syncing says nothing's waiting, its walks
     * and places are all in the account. Otherwise Sign out wipes something for good.
     */
    private fun checkNothingSaysSavedThatIsnt() {
        for (phone in phones) checkSaved(phone)
    }

    private fun checkSaved(phone: RandomPhone) {
        val engine = phone.engine ?: return
        val model = phone.model ?: return
        val user = phone.user ?: return
        if (engine.status == SyncEngine.Status.Syncing || engine.waiting != 0 || model.activeWalk != null) return
        val account = server.account(user)
        for (walk in model.walks) {
            val endedAt = walk.endedAt ?: continue
            val row = account.walks[walk.id.uuidString]
                ?: throw Broken(step, "${phone.name} says nothing's waiting, but walk ${walk.id} isn't in $user's account")
            if (row.endedAt < endedAt.ms) {
                throw Broken(step, "${phone.name} says nothing's waiting, but $user's account has an older copy of walk ${walk.id}")
            }
            val steps = walk.steps
            if (steps != null && row.steps?.toInt() != steps) {
                throw Broken(step, "${phone.name} says nothing's waiting, but $user's account doesn't have walk ${walk.id}'s $steps steps")
            }
        }
        val state = phone.store?.loadSyncState()
        for (city in model.committedCities) {
            // A generation deleted on purpose on another phone: nothing's lost, and the next pull
            // drops it here too, even when the account has a newer generation added since.
            val dead = account.deletedPlaces[city.id.uuidString]
            if (dead != null && state?.addedPlaces?.containsKey(city.id) != true &&
                state?.addedAnyway?.contains(city.id) != true && (state?.placeGenerations?.get(city.id) ?: 0) <= dead
            ) continue
            val row = account.places[city.id.uuidString]
                ?: throw Broken(step, "${phone.name} says nothing's waiting, but place ${city.name} isn't in $user's account")
            if (row.updatedAt < city.lastChanged.ms) {
                throw Broken(step, "${phone.name} says nothing's waiting, but $user's account has an older copy of place ${city.name}")
            }
        }
    }

    /** Every finished walk any phone has had, so a walk that's lost later shows up at the end. */
    private fun noteWalks() {
        for (phone in phones) {
            for (walk in phone.model?.walks.orEmpty()) {
                val endedAt = walk.endedAt ?: continue
                noteWalk(walk.id, endedAt, walk.steps)
            }
        }
        for ((_, account) in server.allAccounts()) {
            for ((id, row) in account.walks) {
                val uuid = runCatching { UUID.fromString(id) }.getOrNull() ?: continue
                noteWalk(uuid, SwiftDate.epoch(row.endedAt / 1000), row.steps?.toInt())
            }
        }
    }

    private fun noteWalk(id: UUID, endedAt: SwiftDate, steps: Int?) {
        val known = knownWalks[id]
        knownWalks[id] = KnownWalk(maxOf(endedAt, known?.endedAt ?: endedAt), steps ?: known?.steps)
    }

    /**
     * Everyone's back, signed in as alice with no faults, and every step count has come
     * in. A few rounds of syncing later, the account and every phone have everything.
     */
    private suspend fun settle() {
        step++
        say("Settling")
        for (phone in phones) {
            // Android's way from another account to alice's is sign out, which needs
            // everything up first: the guest's step counts come in and it syncs.
            if (phone.isGuest && phone.user != null) bringGuestUp(phone)
            phone.user = "alice"
            phone.isGuest = false
        }
        // A phone that pulls a walk credits its places with it, which goes up next time,
        // so it takes a few rounds for every phone to have nothing left to send. A round
        // where none had anything isn't enough on its own: one that synced early in it
        // hasn't pulled what the later ones sent, so the account must have stood still too.
        for (round in 1..8) {
            val before = server.account("alice")
            for (phone in phones) while (phone.steps.deliverOne(random) != null) Unit
            for (phone in phones) {
                phone.model?.waitForHistory()
                phone.engine?.sync()
            }
            say("Round $round: " + phones.joinToString { "${it.name} ${it.engine?.waiting} waiting (${it.describeWaiting()})" })
            val isStill = server.account("alice").let { it.walks == before.walks && it.places == before.places }
            if (isStill && phones.all { it.engine?.waiting == 0 && it.engine?.status == SyncEngine.Status.Idle }) break
        }
        // One more round, so every phone has pulled the last thing anyone sent.
        for (phone in phones) phone.engine?.sync()
        noteWalks()
        val account = server.account("alice")
        val accounts = server.allAccounts()
        for ((id, known) in knownWalks) {
            val row = account.walks[id.uuidString]
            if (row == null) {
                // The guest's own account is kept, walks and all: nothing on Android moves them.
                val kept = accounts.entries.firstOrNull { it.key != "alice" && id.uuidString in it.value.walks }
                if (kept != null) {
                    say("walk $id stayed in ${kept.key}'s account")
                    continue
                }
                throw Broken(step, "walk $id was lost: it's in nobody's account")
            }
            if (row.endedAt < known.endedAt.ms) throw Broken(step, "the account has a cut-short copy of walk $id")
            val steps = known.steps
            if (steps != null && row.steps?.toInt() != steps) throw Broken(step, "the account lost walk $id's $steps steps")
        }
        for (phone in phones) {
            val model = phone.model ?: continue
            val engine = phone.engine ?: continue
            if (engine.status != SyncEngine.Status.Idle) throw Broken(step, "${phone.name} didn't finish syncing: ${engine.status}")
            val walks = model.walks.filter { it.endedAt != null }.map { it.id.uuidString }.toSet()
            if (walks != account.walks.keys) {
                throw Broken(step, "${phone.name} has ${walks.size} walks, the account ${account.walks.size}")
            }
            for (walk in model.walks) {
                val steps = account.walks[walk.id.uuidString]?.steps ?: continue
                if (walk.steps != steps.toInt()) throw Broken(step, "${phone.name} never got walk ${walk.id}'s steps")
            }
            val places = model.cities.map { it.id.uuidString }.toSet()
            if (places != account.places.keys) {
                throw Broken(step, "${phone.name} has places ${places.sorted()}, the account ${account.places.keys.sorted()}")
            }
            if (engine.waiting != 0) throw Broken(step, "${phone.name} still has ${engine.waiting} waiting: ${phone.describeWaiting()}")
        }
        // Only the generation each phone had: one added again since on another phone stays.
        for ((key, deleted) in deletedPlaces) {
            val (user, id) = key
            val name = placeNames[id]
            val deleters = deleted.phones
            val row = server.account(user).places[id.uuidString]
            if (row != null) {
                if (deleted.generation?.let { row.generation <= it } != false) {
                    throw Broken(step, "$name, deleted on ${deleters.sorted()}, came back: it's in $user's account")
                }
                // A newer generation, which the phones rightly have.
                continue
            }
            val holder = phones.firstOrNull { it.user == user && it.model?.cities?.any { city -> city.id == id } == true }
            if (holder != null) throw Broken(step, "$name, deleted on ${deleters.sorted()}, came back on ${holder.name}")
        }
    }

    /** Gets everything on the guest's phone into its account, then signs out of it. */
    private suspend fun bringGuestUp(phone: RandomPhone) {
        val engine = phone.engine ?: return
        repeat(8) {
            while (phone.steps.deliverOne(random) != null) Unit
            phone.model?.waitForHistory()
            engine.sync()
            if (engine.waiting == 0 && engine.status == SyncEngine.Status.Idle) {
                engine.wipe()
                say("${phone.name} signed out of ${phone.user} and in as alice")
                return
            }
        }
        throw Broken(step, "${phone.name} never got everything into ${phone.user}'s account: ${phone.describeWaiting()}")
    }

    // Helpers

    private fun say(line: String) {
        log.add("$step. $line")
    }

    private fun placeX(city: City): Double =
        HexGrid.projection.project(city.boundary.centre).x - HexGrid.projection.project(RandomPlaces.origin).x

    private fun location(x: Double, y: Double, atSeconds: Double): TrackPoint {
        val c = RandomPlaces.spot(x, y)
        return TrackPoint(c.lat, c.lon, atSeconds, 5.0, speed = 1.3)
    }
}

// Phones

/** One phone: its folder stays across relaunches, the app on it is made again each launch. */
class RandomPhone(
    val name: String,
    val root: File,
    var user: String?,
    var isGuest: Boolean,
    private val mainContext: CoroutineContext,
) {
    var store: Store? = null
        private set
    var model: AppModel? = null
        private set
    var engine: SyncEngine? = null
        private set
    var steps = HeldSteps()
        private set
    /** Step queries from apps that were killed, left unanswered for good. */
    private val unanswered = ArrayList<HeldSteps>()
    private var alive = AtomicBoolean(false)
    /** Where this launch's syncs run when the run doesn't wait for them; cancelled when it's killed. */
    private var appScope = CoroutineScope(mainContext + Job())
    /** Syncs from killed launches, stuck on a call that never comes back. */
    private val deadSyncs = ArrayList<Job>()
    /** A sign-out started mid-sync, which finishes once that sync has stopped. */
    var signingOut: Job? = null

    fun launch(clock: FakeClock, server: AccountsServer) {
        val alive = AtomicBoolean(true)
        this.alive = alive
        appScope = CoroutineScope(mainContext + Job())
        val steps = HeldSteps()
        this.steps = steps
        val store = Store(root)
        val model = AppModel(store, FakeSettings(), FakeLocation(), clock = { clock.now }, stepQuery = steps::count)
        model.lookUpSuburb = { throw IOException("Not connected to the internet") }
        model.buildPlace = { place, walks -> CityBuilder.build(place, emptyList(), walks) }
        val engine = SyncEngine(
            model, store,
            isSignedIn = { alive.get() && user != null },
            userId = { if (alive.get()) user else null },
            makeClient = { makeClient(alive, server) },
            // Scheduled syncs never run on their own: the run decides when phones sync.
            scope = CoroutineScope(NeverDispatcher),
        )
        model.requestSync = { engine.schedule() }
        this.store = store
        this.model = model
        this.engine = engine
    }

    /**
     * Like Account.client(): a client for whoever's signed in now, whose calls stop
     * getting a token once someone else is (or nobody, or the app's been killed).
     */
    private fun makeClient(alive: AtomicBoolean, server: AccountsServer): ConvexClient? {
        if (!alive.get()) return null
        val user = user ?: return null
        val token = "$user#$name"
        return ConvexClient(server.backend, token, server) { if (alive.get() && this.user == user) token else null }
    }

    fun startSync(sync: suspend () -> Unit): Job = appScope.launch { sync() }

    suspend fun finishSigningOut() {
        signingOut?.join()
        signingOut = null
    }

    suspend fun joinDeadSyncs() {
        for (job in deadSyncs) job.join()
    }

    /** What the sync state says hasn't gone up, for a failure's message. */
    fun describeWaiting(): String {
        val store = store ?: return ""
        val model = model ?: return ""
        val state = store.loadSyncState()
        val waiting = ArrayList<String>()
        for (walk in model.walks) {
            if (walk.endedAt == null || walk.id in state.uploadedWalks) continue
            waiting.add("walk ${walk.id} (steps ${walk.steps ?: "nil"}, pending ${walk.stepsPending == true})")
        }
        for (city in model.cities) {
            val sent = state.uploadedPlaces[city.id]
            if ((sent ?: SwiftDate.distantPast) < city.lastChanged) {
                waiting.add("place ${city.name} changed ${city.lastChanged.ms}, sent ${sent?.ms ?: "never"}")
            }
        }
        for (id in state.deletedPlaces.orEmpty()) waiting.add("delete of $id")
        for (key in model.foundStickers.keys) if (key !in state.uploadedSecrets) waiting.add("secret $key")
        if (SyncEngine.progressJSON(model.ledger) != state.uploadedProgress) waiting.add("progress")
        return waiting.joinToString(", ")
    }

    /** The app stops: nothing it had in flight can reach the account or the disk again. */
    fun kill() {
        alive.set(false)
        appScope.coroutineContext[Job]?.children?.forEach { deadSyncs.add(it) }
        appScope.cancel()
        unanswered.add(steps)
        model = null
        engine = null
        store = null
    }
}

/** Never runs what it's given, so scheduled syncs wait for ever. */
private object NeverDispatcher : CoroutineDispatcher() {
    override fun dispatch(context: CoroutineContext, block: Runnable) = Unit
}

/** Step counts the phone asked for, held until the run says one comes in. */
class HeldSteps {
    class Reply(val count: Int?)

    private val waiting = ArrayList<(Int?) -> Unit>()

    fun count(start: SwiftDate, end: SwiftDate, done: (Int?) -> Unit) {
        waiting.add(done)
    }

    /** The count for one waiting walk, or null when none is waiting. */
    fun deliverOne(random: SeededRandom): Reply? {
        if (waiting.isEmpty()) return null
        val reply = waiting.removeAt(random.below(waiting.size))
        val count = if (random.below(8) == 0) null else 200 + random.below(5000)
        reply(count)
        return Reply(count)
    }
}

class FakeClock {
    /** Seconds since 1970. */
    var now = 1_800_000_000.0
        private set

    fun advance(seconds: Double) {
        now += seconds
    }
}

/** SplitMix64, as the iPhone's test uses, so a seed's choices don't depend on the JVM. */
class SeededRandom(seed: ULong) {
    // Started from the seed mixed, not seed times the step: then seed n + 1 was seed n
    // one number along, and 25 seeds played much the same run 25 times.
    private var state = seed

    init {
        state = next()
    }

    fun next(): ULong {
        state += 0x9E3779B97F4A7C15uL
        var z = state
        z = (z xor (z shr 30)) * 0xBF58476D1CE4E5B9uL
        z = (z xor (z shr 27)) * 0x94D049BB133111EBuL
        return z xor (z shr 31)
    }

    fun below(n: Int): Int = (next() % maxOf(n, 1).toULong()).toInt()
}

/** Square suburbs 2 km across, side by side going east. */
object RandomPlaces {
    val origin = Coordinate(-31.95, 115.86)

    fun spot(x: Double, y: Double = 0.0): Coordinate =
        HexGrid.projection.unproject(HexGrid.projection.project(origin) + Vec2(x, y))

    fun place(index: Int): PlaceResult {
        val half = 900.0
        val centre = HexGrid.projection.project(origin) + Vec2(index * 2000.0, 0.0)
        val ring = listOf(Vec2(-half, -half), Vec2(half, -half), Vec2(half, half), Vec2(-half, half), Vec2(-half, -half))
            .map { HexGrid.projection.unproject(centre + it) }
        return PlaceResult(id = 9000L + index, name = "Place $index", detail = "Tests", kind = "suburb",
            boundary = Boundary(listOf(GeoPolygon(ring, emptyList()))), area = 4 * half * half, osmId = 9000L + index)
    }
}

// The server

/**
 * The account side of sync, with the real server's rules (convex/sync.ts): each account
 * is separate, a walk's copy that ends earlier is ignored and one without steps keeps the
 * row's, a place keeps its newest copy, and a place deleted on purpose ignores copies
 * created before the delete. It can fail requests at random and leave one
 * hanging, as if the app was killed. Called on IO threads, so everything's under [lock].
 */
class AccountsServer(seed: ULong, private val mainContext: CoroutineContext) : Http {
    data class WalkRow(val endedAt: Double, val steps: Double?, val file: String)
    data class PlaceRow(val generation: Int, val updatedAt: Double, val file: String)
    class Account(
        val walks: LinkedHashMap<String, WalkRow> = LinkedHashMap(),
        val places: LinkedHashMap<String, PlaceRow> = LinkedHashMap(),
        val secrets: LinkedHashMap<String, Double> = LinkedHashMap(),
        var ledger: Ledger? = null,
        /** The newest generation of each place deleted on purpose, as in the deletedPlaces table. */
        val deletedPlaces: LinkedHashMap<String, Int> = LinkedHashMap(),
    ) {
        fun copy() = Account(LinkedHashMap(walks), LinkedHashMap(places), LinkedHashMap(secrets), ledger, LinkedHashMap(deletedPlaces))
    }

    val backend = Backend("https://sync.walkies.test", "https://site.walkies.test")
    private val lock = Object()
    private val accounts = LinkedHashMap<String, Account>()
    private val files = HashMap<String, ByteArray>()
    private val random = SeededRandom(seed xor 0x5EEDuL)
    private var faultRate = 0.0
    private var hangPhone: String? = null
    private var hangAfter = 0
    private var hangApplied = false
    private val hung = HashSet<String>()
    /** Released when the run ends, so calls left hanging by killed apps finish. */
    private val runEnded = CountDownLatch(1)
    private var interleavePhone: String? = null
    private var interleaveAfter = 0
    private var interleaved: (suspend () -> Unit)? = null

    fun account(user: String): Account = synchronized(lock) { accounts[user]?.copy() ?: Account() }
    fun allAccounts(): Map<String, Account> = synchronized(lock) { accounts.mapValues { it.value.copy() } }
    fun setFaultRate(rate: Double) = synchronized(lock) { faultRate = rate }
    fun isHung(phone: String): Boolean = synchronized(lock) { phone in hung }

    fun hang(phone: String?, afterCalls: Int, isApplied: Boolean) = synchronized(lock) {
        hangPhone = phone
        hangAfter = afterCalls
        hangApplied = isApplied
        hung.clear()
    }

    /** Runs [action] once, on the main thread, while the phone's [afterCalls]th call waits for an answer. */
    fun interleave(phone: String?, afterCalls: Int, action: (suspend () -> Unit)?) = synchronized(lock) {
        interleavePhone = phone
        interleaveAfter = afterCalls
        interleaved = if (phone == null) null else action
    }

    fun releaseHungCalls() = runEnded.countDown()

    private fun interleaveIfDue(phone: String?) {
        val action = synchronized(lock) {
            if (phone == null || phone != interleavePhone) return
            val action = interleaved ?: return
            interleaveAfter--
            if (interleaveAfter > 0) return
            interleaved = null
            interleavePhone = null
            action
        }
        // The main thread's free: its sync is waiting on this call.
        runBlocking(mainContext) { action() }
    }

    /** Leaves the request hanging for good once the killed phone has made enough calls. */
    private fun hangIfKilled(phone: String?, isApplied: Boolean) {
        synchronized(lock) {
            if (phone == null || phone != hangPhone || hangApplied != isApplied) return
            hangAfter--
            if (hangAfter > 0) return
            hangPhone = null
            hung.add(phone)
        }
        runEnded.await()
        throw IOException("The app was killed")
    }

    private fun shouldFail(): Boolean = faultRate > 0 && random.below(1000) / 1000.0 < faultRate

    override fun send(url: String, body: ByteArray?, headers: Map<String, String>, timeoutSeconds: Int): Http.Response {
        // Downloads and uploads carry the phone in their links, so something can happen
        // mid-download, and the app can be killed there, as on any call.
        if (url.startsWith(FILES) || url.startsWith(UPLOAD)) {
            val (phone, file) = url.substringAfter(".test/").split('/', limit = 2)
            interleaveIfDue(phone)
            hangIfKilled(phone, isApplied = false)
            val response = synchronized(lock) {
                if (url.startsWith(FILES)) {
                    if (shouldFail()) return Http.Response(500, ByteArray(0))
                    Http.Response(200, files[file] ?: return Http.Response(404, ByteArray(0)))
                } else {
                    if (shouldFail()) return Http.Response(503, ByteArray(0))
                    val id = UUID.randomUUID().uuidString
                    files[id] = body!!
                    Http.Response(200, "{\"storageId\":\"$id\"}".toByteArray())
                }
            }
            hangIfKilled(phone, isApplied = true)
            return response
        }
        val call = Json.parseToJsonElement(body!!.decodeToString()).jsonObject
        val path = call.getValue("path").jsonPrimitive.content
        val args = call["args"]?.jsonObject ?: JsonObject(emptyMap())
        val auth = headers["Authorization"]?.removePrefix("Bearer ")
        val user = auth?.substringBefore('#') ?: return error("Not signed in")
        val phone = auth.substringAfter('#', "").ifEmpty { null }
        interleaveIfDue(phone)
        hangIfKilled(phone, isApplied = false)
        val value = synchronized(lock) {
            if (shouldFail()) return Http.Response(503, ByteArray(0))
            apply(accounts.getOrPut(user) { Account() }, path, args, phone)
        }
        hangIfKilled(phone, isApplied = true)
        return Http.Response(200, buildJsonObject {
            put("status", "success")
            put("value", value)
        }.toString().toByteArray())
    }

    private fun apply(account: Account, path: String, args: JsonObject, phone: String?): JsonElement {
        fun string(key: String) = args.getValue(key).jsonPrimitive.content
        fun number(key: String) = args.getValue(key).jsonPrimitive.doubleOrNull!!
        when (path) {
            "sync:generateUploadUrl" -> return JsonPrimitive("$UPLOAD$phone/upload")
            "sync:saveWalk" -> {
                val id = string("clientId")
                val existing = account.walks[id]
                // A walk's end never moves earlier, so this is an older copy.
                if (existing != null && number("endedAt") < existing.endedAt) return JsonNull
                // A patch: a copy sent without steps keeps the row's.
                val steps = args["steps"]?.jsonPrimitive?.doubleOrNull ?: existing?.steps
                account.walks[id] = WalkRow(number("endedAt"), steps, string("file"))
            }
            "sync:savePlace" -> {
                val id = string("clientId")
                val updatedAt = number("updatedAt")
                // As sync:savePlace: a new copy joins the live generation or starts the next one;
                // one of a deleted generation stays deleted.
                val dead = account.deletedPlaces[id] ?: -1
                val existing = account.places[id]
                val adopt = args["adopt"]?.jsonPrimitive?.booleanOrNull == true
                val first = args["after"]?.jsonPrimitive?.intOrNull?.let { it + 1 } ?: (dead + 1)
                val generation = if (adopt) maxOf(existing?.generation ?: 0, first) else args["generation"]?.jsonPrimitive?.intOrNull ?: 0
                if ((adopt && first <= dead) || generation <= dead || generation < (existing?.generation ?: 0)) return JsonNull
                val answer: JsonElement = if (adopt) JsonPrimitive(generation) else JsonNull
                if (existing != null && generation == existing.generation && updatedAt <= existing.updatedAt) return answer
                account.places[id] = PlaceRow(generation, updatedAt, string("file"))
                return answer
            }
            "sync:deletePlace" -> {
                val id = string("clientId")
                val generation = args["generation"]?.jsonPrimitive?.intOrNull
                    ?: account.places[id]?.generation ?: account.deletedPlaces[id] ?: 0
                account.deletedPlaces[id] = maxOf(account.deletedPlaces[id] ?: -1, generation)
                // A generation added since this phone deleted it stays.
                val row = account.places[id]
                if (row != null && row.generation <= generation) account.places.remove(id)
                return JsonPrimitive(generation)
            }
            "sync:saveSecrets" -> for (secret in args.getValue("secrets").jsonArray) {
                val id = secret.jsonObject.getValue("secretId").jsonPrimitive.content
                val foundAt = secret.jsonObject.getValue("foundAt").jsonPrimitive.doubleOrNull!!
                account.secrets[id] = minOf(foundAt, account.secrets[id] ?: foundAt)
            }
            "sync:saveProgress" -> {
                val incoming = Codec.ledger(Codec.parse(string("ledger")))
                account.ledger = account.ledger?.merged(incoming) ?: incoming
            }
            "sync:snapshot" -> {
                val withUrls = args["walkUrls"]?.jsonPrimitive?.booleanOrNull != false
                return buildJsonObject {
                    put("walks", buildJsonArray {
                        for ((id, walk) in account.walks) add(buildJsonObject {
                            put("clientId", id)
                            put("url", if (withUrls) JsonPrimitive("$FILES$phone/${walk.file}") else JsonNull)
                            walk.steps?.let { put("steps", it) }
                        })
                    })
                    put("places", buildJsonArray {
                        for ((id, place) in account.places) add(buildJsonObject {
                            put("clientId", id)
                            put("updatedAt", place.updatedAt)
                            put("url", "$FILES$phone/${place.file}")
                            put("generation", place.generation)
                        })
                    })
                    put("secrets", buildJsonArray {
                        for ((id, foundAt) in account.secrets) add(buildJsonObject {
                            put("secretId", id)
                            put("foundAt", foundAt)
                        })
                    })
                    put("progress", account.ledger?.let { JsonPrimitive(SyncEngine.progressJSON(it)) } ?: JsonNull)
                    put("deletedPlaces", buildJsonArray {
                        for ((id, generation) in account.deletedPlaces) add(buildJsonObject {
                            put("clientId", id)
                            put("generation", generation)
                        })
                    })
                }
            }
            "sync:walkUrls" -> return buildJsonArray {
                for (id in args.getValue("clientIds").jsonArray.map { it.jsonPrimitive.content }.distinct()) {
                    val walk = account.walks[id] ?: continue
                    add(buildJsonObject {
                        put("clientId", id)
                        put("url", "$FILES$phone/${walk.file}")
                    })
                }
            }
        }
        return JsonNull
    }

    private fun error(message: String) = Http.Response(200, buildJsonObject {
        put("status", "error")
        put("errorMessage", message)
    }.toString().toByteArray())

    private companion object {
        const val FILES = "https://files.walkies.test/"
        const val UPLOAD = "https://upload.walkies.test/"
    }
}
