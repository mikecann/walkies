package com.mikecann.walkies.sync

import com.mikecann.walkies.AppModel
import com.mikecann.walkies.convex.ConvexClient
import com.mikecann.walkies.convex.ConvexException
import com.mikecann.walkies.grid.HexGrid
import com.mikecann.walkies.model.Codec
import com.mikecann.walkies.model.Ledger
import com.mikecann.walkies.model.SwiftDate
import com.mikecann.walkies.model.SyncState
import com.mikecann.walkies.model.Walk
import com.mikecann.walkies.model.uuidString
import com.mikecann.walkies.place.City
import com.mikecann.walkies.place.OSMException
import com.mikecann.walkies.store.Store
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonObjectBuilder
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.put
import java.io.IOException
import java.net.SocketTimeoutException
import java.util.UUID
import java.util.logging.Logger

/** When the last sync finished, kept between launches (UserDefaults' lastSynced on the iPhone). */
interface SyncPrefs {
    /** Seconds since 1970. */
    var lastSynced: Double?

    class Memory(override var lastSynced: Double? = null) : SyncPrefs
}

/**
 * Keeps this phone and the account in step (SyncEngine in Sync.swift). The phone is
 * the source of truth and works offline; this pushes up anything new and pulls down
 * anything missing whenever there's a connection. Everything only ever grows, so
 * there's nothing to reconcile beyond adding, apart from places you delete, which are
 * written down when you delete them. A sync that fails halfway just carries on next time.
 *
 * Lives on the main thread, with the network on IO. Team sync isn't here yet: teams
 * aren't on Android.
 */
class SyncEngine(
    private val model: AppModel,
    private val store: Store,
    private val isSignedIn: () -> Boolean,
    private val userId: () -> String? = { null },
    private val makeClient: suspend () -> ConvexClient?,
    /** Where [schedule] runs its syncs (the main thread on the phone). */
    private val scope: CoroutineScope,
    private val prefs: SyncPrefs = SyncPrefs.Memory(),
    /** Seconds since 1970. */
    private val clock: () -> Double = { System.currentTimeMillis() / 1000.0 },
) {
    sealed interface Status {
        data object Idle : Status
        data object Syncing : Status
        data class Failed(val reason: String) : Status
    }

    var status: Status = Status.Idle
        private set(value) {
            if (field == value) return
            field = value
            changed()
        }

    /** Seconds since 1970. */
    var lastSynced: Double? = prefs.lastSynced
        private set(value) {
            field = value
            prefs.lastSynced = value
            changed()
        }

    /** Walks, places, secrets and deletions on this phone that the server hasn't got yet. */
    var waiting = 0
        private set(value) {
            if (field == value) return
            field = value
            changed()
        }

    private var state = store.loadSyncState()
    private var scheduled: Job? = null
    private var current: Job? = null
    private var running = false
    private var pending = false
    private var resetRevision = 0
    private val listeners = ArrayList<() -> Unit>()

    init {
        model.placesDeleted = ::deleted
        model.placesAdded = ::added
        model.walksChanged = ::changed
        countWaiting()
    }

    /** Calls [listener] when the status, the count waiting or the last sync changes. Returns a function that stops it. */
    fun listen(listener: () -> Unit): () -> Unit {
        listeners.add(listener)
        return { listeners.remove(listener) }
    }

    private fun changed() {
        for (listener in listeners.toList()) listener()
    }

    /** Syncs a moment from now. Several requests in a row become one sync. */
    fun schedule() {
        countWaiting()
        if (running) {
            pending = true
            return
        }
        scheduled?.cancel()
        scheduled = scope.launch {
            delay(2_000)
            sync()
        }
    }

    suspend fun sync() {
        if (!isSignedIn()) return
        if (running) {
            pending = true
            return
        }
        running = true
        coroutineScope {
            val job = launch { run() }
            current = job
            job.join()
        }
    }

    private suspend fun run() {
        val revision = resetRevision
        pending = false
        status = Status.Syncing
        try {
            claimLocalData()
            val client = makeClient()
            if (client == null) {
                status = if (isSignedIn()) Status.Failed("Offline") else Status.Idle
                return
            }
            try {
                model.waitForHistory()
                check(revision)
                push(client, revision)
                pull(client, revision)
                lastSynced = clock()
                status = Status.Idle
                // After the pull, so any place another phone already updated arrives first.
                model.refreshStreets()
                // A walk that's just gone up can start research for its place.
                model.refreshLore()
            } catch (e: CancellationException) {
                status = Status.Idle
            } catch (e: Exception) {
                log.warning("Sync failed: $e")
                status = Status.Failed(reason(e))
            }
        } finally {
            running = false
            current = null
            countWaiting()
            if (pending) {
                pending = false
                schedule()
            }
        }
    }

    /** Forgets what was sent, for signing out. */
    fun reset() {
        resetRevision++
        scheduled?.cancel()
        pending = false
        state = SyncState()
        lastSynced = null
        status = Status.Idle
        countWaiting()
    }

    /**
     * Stops any sync in flight, then clears this phone, for signing out. A sync
     * that was running can't put anything back afterwards.
     */
    suspend fun wipe() {
        reset()
        current?.let {
            it.cancel()
            it.join()
        }
        model.wipeLocalData()
        reset()
    }

    /** Places deleted on this phone, so the next push deletes them from the account too. */
    private fun deleted(ids: List<UUID>) {
        val generations = HashMap(state.deletedPlaceGenerations.orEmpty())
        var added = state.addedPlaces.orEmpty()
        var anyway = state.addedAnyway.orEmpty()
        for (id in ids) {
            deleteEdits[id] = (deleteEdits[id] ?: 0) + 1
            val after = added[id]
            val wasAnyway = id in anyway
            added = added - id
            anyway = anyway - id
            // Added again while an earlier delete waited to go up: the add never went up
            // (it waits for that delete), so that delete stands as it was.
            if (state.deletedPlaces?.contains(id) == true && (after != null || wasAnyway)) continue
            if (wasAnyway) {
                // Added whatever was deleted, and never numbered: whatever the account has.
                generations.remove(id)
            } else if (after != null) {
                // Added here and never numbered: the generation it would have joined, so a
                // delete that's sent again can't take one added after it on another phone.
                generations[id] = after + 1
            } else {
                // None for one this phone has never heard a generation for (from an older
                // version): whatever the account has.
                val known = state.placeGenerations?.get(id)
                if (known == null) generations.remove(id) else generations[id] = known
            }
        }
        state = state.copy(
            deletedPlaces = state.deletedPlaces.orEmpty() + ids,
            deletedPlaceGenerations = generations,
            addedPlaces = added,
            addedAnyway = anyway,
        )
        save()
        countWaiting()
    }

    /** Places added on this phone (by hand or by themselves), so they go up as new. */
    private fun added(ids: List<UUID>) {
        for (id in ids) markAdded(id)
        save()
    }

    private fun markAdded(id: UUID) {
        val known = state.deadGenerations?.get(id) ?: -1
        state = if (state.deletedPlaces?.contains(id) == true) {
            // Deleted here first, and that delete goes up before this does.
            val deleting = state.deletedPlaceGenerations?.get(id)
            if (deleting != null) {
                state.copy(addedPlaces = state.addedPlaces.orEmpty() + (id to maxOf(known, deleting)))
            } else {
                state.copy(addedAnyway = state.addedAnyway.orEmpty() + id)
            }
        } else {
            state.copy(addedPlaces = state.addedPlaces.orEmpty() + (id to known))
        }
    }

    private fun isAdded(id: UUID) = state.addedPlaces?.containsKey(id) == true || state.addedAnyway?.contains(id) == true

    /**
     * How many times each place has been deleted here since the app started, so a reply
     * that was on its way from before can't undo a newer delete.
     */
    private val deleteEdits = HashMap<UUID, Int>()

    /**
     * How many times each walk has changed since the app started, so an upload that was
     * already on its way with the older copy isn't taken as the latest.
     */
    private val walkEdits = HashMap<UUID, Int>()

    /**
     * Walks that changed after they went up (a place that added itself since counted
     * their tiles), so they go up again. Saving a walk replaces its copy in the account.
     */
    private fun changed(ids: List<UUID>) {
        for (id in ids) walkEdits[id] = (walkEdits[id] ?: 0) + 1
        state = state.copy(uploadedWalks = state.uploadedWalks - ids.toSet())
        save()
        countWaiting()
    }

    /**
     * This phone's data belongs to whoever it first synced for. Someone else signing in,
     * say after a session ran out, starts from their own account instead. Anything the
     * last account hadn't uploaded yet is lost here, but that's rare: their session
     * would have to end with things still waiting.
     */
    private fun claimLocalData() {
        val user = userId() ?: return
        val owner = store.loadOwner()
        if (owner == user) return
        if (owner != null) {
            model.wipeLocalData()
            state = SyncState()
            lastSynced = null
        } else if (state.uploadedPlaces.isEmpty() && state.uploadedWalks.isEmpty()) {
            // Places made before the first sign-in go up as added now, so a delete the
            // account had from before can't take them. Deletes made before then were of
            // places only on this phone, so they're not sent.
            val ids = model.cities.map { it.id }
            state = state.copy(
                addedAnyway = state.addedAnyway.orEmpty() + ids,
                addedPlaces = state.addedPlaces?.minus(ids.toSet()),
                deletedPlaces = null,
                deletedPlaceGenerations = null,
            )
            save()
        }
        store.saveOwner(user)
    }

    /** Throws when a sign-out or reset has happened since the sync started. */
    private suspend fun check(revision: Int) {
        if (!isSignedIn() || resetRevision != revision || !currentCoroutineContext().isActive) {
            throw CancellationException("Signed out or reset during sync")
        }
    }

    // Push

    private suspend fun push(client: ConvexClient, revision: Int) {
        // Only places deleted on purpose. A place that's just missing, say from a file
        // that wouldn't load, must never be deleted from the account.
        for (id in state.deletedPlaces.orEmpty().toList()) {
            val edits = deleteEdits[id]
            val generation = state.deletedPlaceGenerations?.get(id)
            // The account says which generation it deleted, so an add here after this knows.
            val reply = client.mutation("sync:deletePlace", args {
                put("clientId", id.uuidString)
                // Left out for a place added here that never went up, or deleted on an older
                // version: the server deletes whatever generation it has.
                generation?.let { put("generation", it) }
            })
            check(revision)
            // Deleted again while this one was on its way: that delete still goes up.
            if (deleteEdits[id] != edits) continue
            val known = (reply as? JsonPrimitive)?.takeIf { !it.isString }?.doubleOrNull?.toInt() ?: generation
            state = state.copy(
                deadGenerations = if (known == null) state.deadGenerations
                else state.deadGenerations.orEmpty() + (id to maxOf(known, state.deadGenerations?.get(id) ?: known)),
                deletedPlaces = state.deletedPlaces.orEmpty() - id,
                deletedPlaceGenerations = state.deletedPlaceGenerations?.minus(id),
                // A copy still here (the app stopped before the file was saved without it) is
                // the one deleted, so it's turned away and dropped, never sent as new.
                placeGenerations = if (known == null) state.placeGenerations?.minus(id) else state.placeGenerations.orEmpty() + (id to known),
                uploadedPlaces = state.uploadedPlaces - id,
            )
            save()
        }

        // Not the open walk's tiles: those go up once it closes.
        for (city in model.committedCities) {
            val changed = city.lastChanged
            val sent = state.uploadedPlaces[city.id]
            // One added here always goes up, so the account numbers it.
            if (sent != null && sent >= changed && !isAdded(city.id)) continue
            // Its delete hasn't gone up yet (deleted again while the last one was on its way).
            if (state.deletedPlaces?.contains(city.id) == true) continue
            // As this copy is now: a delete or re-add while it uploads doesn't change what it is.
            // A copy that's never heard its generation (from an older version, or made before
            // this phone first synced) goes up as added, after the deletes this phone knows:
            // the live generation if there's been none since, turned away if there has.
            val unknown = !isAdded(city.id) && state.placeGenerations?.get(city.id) == null
            val adopt = isAdded(city.id) || unknown
            val after = if (state.addedAnyway?.contains(city.id) == true) null
            else state.addedPlaces?.get(city.id) ?: if (unknown) state.deadGenerations?.get(city.id) ?: -1 else null
            val generation = state.placeGenerations?.get(city.id) ?: 0
            val edits = deleteEdits[city.id]
            val file = upload(Codec.city(city), client)
            check(revision)
            if (deleteEdits[city.id] != edits) continue
            val reply = client.mutation("sync:savePlace", args {
                put("clientId", city.id.uuidString)
                put("name", city.name)
                put("createdAt", Codec.number(city.createdAt.ms))
                put("updatedAt", Codec.number(changed.ms))
                put("file", file)
                if (adopt) {
                    put("adopt", true)
                    after?.let { put("after", it) }
                } else {
                    put("generation", generation)
                }
            })
            check(revision)
            // Deleted while it was going up: the delete's still to go, and a copy added
            // again since is still new.
            if (deleteEdits[city.id] != edits) continue
            if (adopt) {
                // Not numbered: deleted on another phone after this one last heard, so it's
                // that generation, and the pull drops it.
                val numbered = (reply as? JsonPrimitive)?.takeIf { !it.isString }?.doubleOrNull?.toInt()
                state = state.copy(
                    placeGenerations = state.placeGenerations.orEmpty() + (city.id to (numbered ?: ((after ?: -1) + 1))),
                    addedPlaces = state.addedPlaces?.minus(city.id),
                    addedAnyway = state.addedAnyway?.minus(city.id),
                )
            }
            state = state.copy(uploadedPlaces = state.uploadedPlaces + (city.id to changed))
            save()
        }

        for (id in model.walks.map { it.id }) {
            if (id in state.uploadedWalks) continue
            // The walk as it is now, read with its edit count, not from the list as it was before
            // the uploads above: one that changed meanwhile mustn't go up as its older copy and be
            // marked sent.
            val walk = model.walks.firstOrNull { it.id == id } ?: continue
            val endedAt = walk.endedAt ?: continue
            val edit = walkEdits[walk.id]
            val file = upload(Codec.walk(walk), client)
            check(revision)
            client.mutation("sync:saveWalk", args {
                put("clientId", walk.id.uuidString)
                put("startedAt", Codec.number(walk.startedAt.ms))
                put("endedAt", Codec.number(endedAt.ms))
                put("distance", Codec.number(walk.distance))
                put("newTiles", Codec.number(walk.newTiles.toDouble()))
                // Left out when there's no count yet (or with step counting off).
                walk.steps?.let { put("steps", Codec.number(it.toDouble())) }
                put("file", file)
            })
            check(revision)
            // Credited again while this copy was on its way up: the next push sends the new one.
            if (walkEdits[walk.id] != edit) continue
            state = state.copy(uploadedWalks = state.uploadedWalks + walk.id)
            save()
        }

        val secrets = model.foundStickers.filterKeys { it !in state.uploadedSecrets }
        if (secrets.isNotEmpty()) {
            client.mutation("sync:saveSecrets", args {
                put("secrets", JsonArray(secrets.map { (id, at) ->
                    buildJsonObject {
                        put("secretId", id)
                        put("foundAt", Codec.number(at.ms))
                    }
                }))
            })
            check(revision)
            state = state.copy(uploadedSecrets = state.uploadedSecrets + secrets.keys)
            save()
        }
        // A rejected ledger must never hold secret uploads behind it.
        val progress = progressJSON(model.ledger)
        if (state.uploadedProgress != progress) {
            client.mutation("sync:saveProgress", args { put("ledger", progress) })
            check(revision)
            state = state.copy(uploadedProgress = progress)
            save()
        }
    }

    private suspend fun upload(json: JsonElement, client: ConvexClient): String {
        val url = (client.mutation("sync:generateUploadUrl") as? JsonPrimitive)?.takeIf { it.isString }?.content
            ?: throw ConvexException.Server("Bad upload URL")
        val bytes = withContext(Dispatchers.Default) { json.toString().toByteArray() }
        return client.upload(bytes, url)
    }

    // Pull

    private class Batch {
        val cities = ArrayList<City>()
        /** The generation the account has each of those cities at. */
        val generations = HashMap<UUID, Int>()
        val walks = ArrayList<Walk>()
        val rebuiltWalks = HashSet<UUID>()
        val count get() = cities.size + walks.size
    }

    /** The first download that failed, which fails the sync once everything else is in. */
    private class Failure {
        var error: Exception? = null
    }

    /**
     * Downloads are applied a batch at a time, so one bad file can't hold back the
     * rest and a pull that's cut short keeps what it got. The first batch carries the
     * ledger, so ownership is merged before anything else.
     */
    private suspend fun pull(client: ConvexClient, revision: Int) {
        val snapshot = Snapshot.from(client.query("sync:snapshot", buildJsonObject { put("walkUrls", false) }))
        check(revision)
        dropPlacesDeletedElsewhere(snapshot)

        var progress = snapshot.progress?.let { Codec.ledger(Codec.parse(it)) }
        var secrets: Map<String, SwiftDate> = HashMap<String, SwiftDate>().also { found ->
            for ((id, at) in snapshot.secrets) {
                val date = SwiftDate.epoch(at / 1000)
                found[id] = found[id]?.let { minOf(it, date) } ?: date
            }
        }
        var batch = Batch()
        val failure = Failure()
        // A place in the account that isn't here after all: it didn't download, or it
        // won't read on this version.
        var placesMissing = false

        suspend fun flush() {
            apply(batch, progress, secrets, revision)
            batch = Batch()
            progress = null
            secrets = emptyMap()
        }

        for (place in snapshot.places) {
            val id = uuid(place.clientId) ?: continue
            val remoteChanged = SwiftDate.epoch(place.updatedAt / 1000)
            val local = model.cities.firstOrNull { it.id == id }
            if (local != null) {
                if (local.lastChanged >= remoteChanged) continue
            } else if (state.deletedPlaces?.contains(id) == true) {
                continue
            }
            val city = place.url?.let { fetch(it, client, revision, failure, Codec::city) }
            if (city == null) {
                placesMissing = true
                continue
            }
            if (city.gridVersion != HexGrid.VERSION) {
                if (failure.error == null) failure.error = ConvexException.Server("The server still has places from the old grid.")
                continue
            }
            batch.cities.add(city)
            batch.generations[city.id] = place.generation
            if (batch.count >= BATCH_SIZE) flush()
        }
        // Steps that came in on the phone that recorded a walk after this one downloaded it.
        // The walk itself isn't downloaded again: only its count is needed.
        model.fillInSteps(snapshot.walkSteps.mapNotNull { (id, steps) ->
            runCatching { UUID.fromString(id) }.getOrNull()?.let { it to steps.toInt() }
        }.toMap())
        // Links only for the walks this phone hasn't got, so a sync doesn't sign one per walk.
        val have = model.walks.mapTo(HashSet()) { it.id }
        val missing = snapshot.walks.filter { uuid(it)?.let { id -> id !in have } ?: false }
        val links = ArrayList<Snapshot.Remote>()
        for (chunk in missing.chunked(100)) {
            val found = client.query("sync:walkUrls", buildJsonObject { put("clientIds", JsonArray(chunk.map(::JsonPrimitive))) })
            links += (found as? JsonArray ?: throw ConvexException.Server("Bad walk links")).map(Snapshot::remote)
            check(revision)
        }
        for (remote in links) {
            val id = uuid(remote.clientId) ?: continue
            if (id in have) continue
            val url = remote.url ?: continue
            var walk = fetch(url, client, revision, failure, Codec::walk) ?: continue
            if (walk.gridVersion != HexGrid.VERSION) {
                walk = walk.resetGridCoverage()
                batch.rebuiltWalks.add(walk.id)
            }
            batch.walks.add(walk)
            if (batch.count >= BATCH_SIZE) flush()
        }
        flush()
        // Anything that didn't download is tried again next sync.
        failure.error?.let { throw it }
        // Places add themselves only once every place in the account is here, so one
        // can't be a second copy of a place that just didn't come down this time. One
        // that won't read keeps them waiting too, until a later sync can read it.
        if (placesMissing) return
        model.pulledAccount()
    }

    /**
     * Places deleted on another of the account's phones go from this one too, unless
     * this copy is the same suburb added again since. Then every place takes the
     * generation the account has it at.
     */
    private fun dropPlacesDeletedElsewhere(snapshot: Snapshot) {
        val dead = HashMap<UUID, Int>()
        for (d in snapshot.deletedPlaces) {
            val id = uuid(d.clientId) ?: continue
            dead[id] = maxOf(d.generation, dead[id] ?: d.generation)
        }
        val known = HashMap(state.deadGenerations.orEmpty())
        for ((id, generation) in dead) known[id] = maxOf(generation, known[id] ?: generation)
        state = state.copy(deadGenerations = known)
        val live = HashMap<UUID, Int>()
        for (p in snapshot.places) {
            val id = uuid(p.clientId) ?: continue
            live[id] = maxOf(p.generation, live[id] ?: p.generation)
        }
        val covered = model.cities.filter { city ->
            val tombstone = dead[city.id]
            if (isAdded(city.id) || tombstone == null) return@filter false
            // A copy from an older version never heard which generation it is: the live
            // one, if the place is still in the account.
            val generation = state.placeGenerations?.get(city.id) ?: return@filter city.id !in live
            generation <= tombstone
        }.map { it.id }
        val gone = model.dropCities(covered, deletedInAccount = dead.keys.toSet())
        if (gone.isNotEmpty()) {
            log.info("Dropped ${gone.size} places deleted on another phone")
            // Gone from the file before sync says so: the app stopping between the two must
            // never leave the old copy here labelled as what the account has now.
            store.flush()
        }
        val generations = HashMap(state.placeGenerations.orEmpty())
        for (id in gone) dead[id]?.let { generations[id] = it }
        // The ones here only: one that downloads takes its generation as it's applied, so
        // the app stopping first can't label this phone's old copy as the new one.
        val here = model.cities.mapTo(HashSet()) { it.id }
        for ((id, generation) in live) {
            if (id in here && !isAdded(id)) generations[id] = generation
        }
        state = state.copy(uploadedPlaces = state.uploadedPlaces - gone.toSet(), placeGenerations = generations)
        save()
    }

    private suspend fun apply(batch: Batch, progress: Ledger?, secrets: Map<String, SwiftDate>, revision: Int) {
        check(revision)
        // The account's own copies, so down as sent before addRemote saves them and spends
        // a while replaying them: a pull cut short there never sends this phone's copy
        // back over the account's.
        val pulled = batch.walks.map { it.id }.filter { it !in batch.rebuiltWalks }
        if (pulled.isNotEmpty()) {
            state = state.copy(uploadedWalks = state.uploadedWalks + pulled)
            save()
        }
        // Which generation each place is, before it shows: one deleted while its walks are
        // still being replayed deletes that one.
        if (batch.generations.isNotEmpty()) {
            val known = HashMap(state.placeGenerations.orEmpty())
            for ((id, generation) in batch.generations) {
                if (state.deletedPlaces?.contains(id) != true && !isAdded(id)) known[id] = generation
            }
            state = state.copy(placeGenerations = known)
            save()
        }
        // A place you delete while its newer copy is on its way down stays deleted.
        model.addRemote(batch.cities, batch.walks, progress, secrets, isDeleted = { state.deletedPlaces?.contains(it) == true })
        check(revision)
        var uploaded = state.uploadedPlaces
        for (city in batch.cities.filterNot { state.deletedPlaces?.contains(it.id) == true }) {
            val sent = uploaded[city.id]
            uploaded = uploaded + (city.id to if (sent != null && sent > city.lastChanged) sent else city.lastChanged)
        }
        state = state.copy(
            uploadedPlaces = uploaded,
            uploadedProgress = progress?.let(::progressJSON) ?: state.uploadedProgress,
            uploadedSecrets = state.uploadedSecrets + secrets.keys,
        )
        // A retained server walk can still contain old hexes. Replace its blob on
        // the next push, after addRemote has rebuilt coverage from the raw GPS.
        if (batch.rebuiltWalks.isNotEmpty()) pending = true
        save()
    }

    /**
     * Null when the file wouldn't download, which is tried again next sync, or wouldn't
     * read, which is skipped so it can't stop every pull after it.
     */
    private suspend fun <T> fetch(url: String, client: ConvexClient, revision: Int, failure: Failure, decode: (JsonElement) -> T): T? {
        val data = try {
            client.download(url)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            check(revision)
            if (failure.error == null) failure.error = e
            return null
        }
        check(revision)
        return try {
            withContext(Dispatchers.Default) { decode(Codec.parse(data.decodeToString())) }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            log.severe("Skipping ${url.substringAfterLast('/')} from the account, it won't read: $e")
            null
        }
    }

    private fun save() = store.saveSyncState(state)

    private fun countWaiting() {
        val deletes = state.deletedPlaces?.size ?: 0
        waiting = deletes +
            model.walks.count { it.endedAt != null && it.id !in state.uploadedWalks } +
            model.cities.count {
                (state.uploadedPlaces[it.id] ?: SwiftDate.distantPast) < it.lastChanged ||
                    state.addedPlaces?.containsKey(it.id) == true || state.addedAnyway?.contains(it.id) == true
            } +
            model.foundStickers.keys.count { it !in state.uploadedSecrets } +
            (if (progressJSON(model.ledger) == state.uploadedProgress) 0 else 1)
    }

    /** What the server sent back for `sync:snapshot`. Walks come without links (`walkUrls: false`). */
    private class Snapshot(
        val walks: List<String>,
        /** Step counts the account has on each walk's row, for walks this phone already has. */
        val walkSteps: Map<String, Double>,
        val places: List<Place>,
        val secrets: List<Pair<String, Double>>,
        val progress: String?,
        /** Left out by servers from before deletes reached other phones. */
        val deletedPlaces: List<Deletion>,
    ) {
        /** [generation]: 0 from servers from before generations. */
        class Place(val clientId: String, val updatedAt: Double, val url: String?, val generation: Int)
        class Deletion(val clientId: String, val generation: Int)
        class Remote(val clientId: String, val url: String?)

        companion object {
            fun from(e: JsonElement): Snapshot {
                val o = e as? JsonObject ?: throw ConvexException.Server("Bad snapshot")
                fun list(key: String) = o[key] as? JsonArray ?: throw ConvexException.Server("Bad snapshot")
                return Snapshot(
                    walks = list("walks").map { remote(it).clientId },
                    walkSteps = list("walks").mapNotNull {
                        val w = it as? JsonObject ?: return@mapNotNull null
                        val steps = (w["steps"] as? JsonPrimitive)?.doubleOrNull ?: return@mapNotNull null
                        string(w["clientId"]) to steps
                    }.toMap(),
                    places = list("places").map {
                        val p = it as? JsonObject ?: throw ConvexException.Server("Bad snapshot")
                        Place(
                            string(p["clientId"]), (p["updatedAt"] as? JsonPrimitive)?.doubleOrNull ?: throw ConvexException.Server("Bad snapshot"), optString(p["url"]),
                            (p["generation"] as? JsonPrimitive)?.doubleOrNull?.toInt() ?: 0,
                        )
                    },
                    secrets = list("secrets").map {
                        val s = it as? JsonObject ?: throw ConvexException.Server("Bad snapshot")
                        string(s["secretId"]) to ((s["foundAt"] as? JsonPrimitive)?.doubleOrNull ?: throw ConvexException.Server("Bad snapshot"))
                    },
                    progress = optString(o["progress"]),
                    deletedPlaces = (if (o["deletedPlaces"] == null || o["deletedPlaces"] is JsonNull) emptyList() else list("deletedPlaces")).map {
                        val d = it as? JsonObject ?: throw ConvexException.Server("Bad snapshot")
                        Deletion(string(d["clientId"]), (d["generation"] as? JsonPrimitive)?.doubleOrNull?.toInt() ?: throw ConvexException.Server("Bad snapshot"))
                    },
                )
            }

            fun remote(e: JsonElement): Remote {
                val o = e as? JsonObject ?: throw ConvexException.Server("Bad snapshot")
                return Remote(string(o["clientId"]), optString(o["url"]))
            }

            private fun string(e: JsonElement?) = (e as? JsonPrimitive)?.takeIf { it.isString }?.content ?: throw ConvexException.Server("Bad snapshot")
            private fun optString(e: JsonElement?) = if (e == null || e is JsonNull) null else string(e)
        }
    }

    companion object {
        private const val BATCH_SIZE = 25
        private val log: Logger = Logger.getLogger("walkies.sync")

        /** The ledger as the iPhone sends it: sorted keys, so both phones agree on when it's changed. */
        fun progressJSON(ledger: Ledger): String = Codec.sortedKeys(Codec.ledger(ledger))

        /** Every sync argument carries the grid version, so an old app can't write old hexes. */
        private fun args(build: JsonObjectBuilder.() -> Unit) = buildJsonObject {
            put("gridVersion", HexGrid.VERSION)
            build()
        }

        private fun uuid(s: String): UUID? = if (s.length != 36) null else runCatching { UUID.fromString(s) }.getOrNull()

        /** Short, for Settings' "Couldn't check (…)". */
        private fun reason(e: Exception): String = when (e) {
            is SocketTimeoutException -> "Timed out"
            is OSMException -> e.message ?: "OpenStreetMap is busy"
            is IOException -> "Offline"
            else -> e.message ?: "Something went wrong"
        }
    }
}
