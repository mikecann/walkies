package com.mikecann.walkies

import com.mikecann.walkies.convex.ConvexClient
import com.mikecann.walkies.grid.Coordinate
import com.mikecann.walkies.grid.Hex
import com.mikecann.walkies.grid.HexGrid
import com.mikecann.walkies.lore.LoreEntry
import com.mikecann.walkies.lore.LoreLibrary
import com.mikecann.walkies.lore.LorePrep
import com.mikecann.walkies.lore.ServerLore
import com.mikecann.walkies.lore.placeStickers
import com.mikecann.walkies.model.CoverageTracer
import com.mikecann.walkies.model.LegacyFinish
import com.mikecann.walkies.model.Ledger
import com.mikecann.walkies.model.Progression
import com.mikecann.walkies.model.SwiftDate
import com.mikecann.walkies.model.TrackPoint
import com.mikecann.walkies.model.Walk
import com.mikecann.walkies.model.WalkEndReason
import com.mikecann.walkies.model.WalkStage
import com.mikecann.walkies.model.WalkRecap
import com.mikecann.walkies.model.uuidString
import com.mikecann.walkies.place.AutoPlaces
import com.mikecann.walkies.place.Boundary
import com.mikecann.walkies.place.BoundaryShape
import com.mikecann.walkies.place.City
import com.mikecann.walkies.place.CityBuilder
import com.mikecann.walkies.place.Mist
import com.mikecann.walkies.place.NearbyPlaces
import com.mikecann.walkies.place.OSMClient
import com.mikecann.walkies.place.OSMWay
import com.mikecann.walkies.place.PlaceData
import com.mikecann.walkies.place.PlaceResult
import com.mikecann.walkies.place.WalkableRule
import com.mikecann.walkies.place.mergingLastWalked
import com.mikecann.walkies.place.noteWalked
import com.mikecann.walkies.store.Store
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import java.util.UUID
import java.util.logging.Logger
import kotlin.math.cos
import kotlin.math.max

/** What the model needs to know about location permission. LocationTracker on the phone, a fake in tests. */
interface LocationAccess {
    enum class Authorization { NotDetermined, Denied, Allowed }

    val authorization: Authorization
    fun requestPermission()
}

/**
 * What the motion chip thinks you're doing (MotionMonitor.swift): ActivityMotion on the
 * phone. Until it's heard anything, the GPS speed does the filtering.
 */
interface Motion {
    val onWheels: Boolean
    val still: Boolean

    object Unknown : Motion {
        override val onWheels = false
        override val still = false
    }
}

/** Settings kept between launches (UserDefaults on iOS, SharedPreferences here). */
interface Settings {
    var alwaysOn: Boolean
    var countSteps: Boolean
    /** Seconds; zero means the usual ten minutes. Overridable for testing on the emulator. */
    var autoWalkGap: Double
    var selectedCity: String?
    /** Whether the first-run setup (location, activity, notifications, battery, always on) is done. */
    var setupDone: Boolean
    /** Days until a walked tile mists over; zero means the usual 60. Overridable for testing on the emulator. */
    var mistDays: Double
}

/**
 * Places and walks, and turning GPS fixes into uncovered tiles: the walk side of
 * AppModel.swift. Lives on the main thread. Tells its listeners after anything changes,
 * so the UI can redraw and the notification can keep up.
 *
 * Also the places: adding them from search or the suburbs next door, deleting them,
 * and taking in what sync pulls down.
 *
 * Also the secrets: hiding them under each place's tiles, finding them as you walk
 * (a pop-up with the app open, a notification with it closed), and the recap the
 * end-of-walk celebration plays.
 *
 * Also progression (the progression part of AppModel.swift): shells, XP and quests
 * worked out from the walks, places and secrets, and the ledger of what's been bought,
 * claimed and equipped. Saved walks have their first-discovery tile counts worked out
 * once at launch ([historyScope], off the main thread on the phone, straight away in
 * tests), and kept up to date as walks end.
 *
 * There's no world-grid rebuild: Android never wrote the old grid.
 */
class AppModel(
    private val store: Store,
    private val settings: Settings,
    private val location: LocationAccess,
    private val motion: Motion = Motion.Unknown,
    /** Seconds since 1970. */
    private val clock: () -> Double = { System.currentTimeMillis() / 1000.0 },
    private val osm: OSMClient = OSMClient(),
    /** Where the launch history backfill runs. Null works it out before the constructor returns. */
    private val historyScope: CoroutineScope? = null,
    stepQuery: ((SwiftDate, SwiftDate, (Int?) -> Unit) -> Unit)? = null,
) {
    var countSteps: Boolean
        get() = settings.countSteps
        set(value) {
            if (value == settings.countSteps) return
            settings.countSteps = value
            stepSettingRevision++
            onChange()
        }
    /** Wired to the phone service. Tests may return a delayed count. */
    var querySteps: ((SwiftDate, SwiftDate, (Int?) -> Unit) -> Unit)? = stepQuery
    private var stepSettingRevision = 0
    /** Work waiting for the history, run as soon as it's ready. */
    private val afterHistory = ArrayList<() -> Unit>()
    /** Sealed walks whose places couldn't be written yet. */
    private val uncommitted = HashMap<UUID, Walk>()
    /** Closed walks whose steps have been asked for and haven't come back yet. */
    private val askingSteps = HashSet<UUID>()

    /**
     * Steps are asked for once a walk has closed, never before: by then it's saved and
     * the tracker is free for the next outing. They fill in when the phone answers (or
     * at the next launch, if the app stopped first), and the walk syncs again.
     */
    private fun askForSteps(id: UUID) {
        val query = querySteps ?: return
        if (!countSteps || id in askingSteps) return
        val walk = walks.firstOrNull { it.id == id } ?: return
        if (walk.stepsPending != true) return
        val end = walk.endedAt ?: return
        askingSteps.add(id)
        val generation = dataGeneration
        val setting = stepSettingRevision
        query(walk.startedAt, end) { count ->
            askingSteps.remove(id)
            if (generation != dataGeneration) return@query
            val i = walks.indexOfFirst { it.id == id }
            if (i < 0 || walks[i].stepsPending != true) return@query
            val filled = walks[i].copy(steps = count.takeIf { countSteps && setting == stepSettingRevision }, stepsPending = null)
            walks = walks.toMutableList().also { it[i] = filled }
            // Marked for upload before the file changes, so a crash between the two can
            // only upload it again, never leave the new count behind.
            walksChanged?.invoke(listOf(id))
            store.save(filled)
            // The celebration may be showing already: its count fills in.
            recap?.let { if (it.walk.id == id) recap = it.copy(walk = it.walk.copy(steps = filled.steps)) }
            historyRevision++
            requestSync?.invoke()
            onChange()
        }
    }

    private fun askForPendingSteps() {
        for (walk in walks.toList()) if (walk.stepsPending == true && walk.id !in askingSteps) askForSteps(walk.id)
    }

    private val listeners = ArrayList<() -> Unit>()

    /** Calls [listener] after anything changes. Returns a function that stops it. */
    fun listen(listener: () -> Unit): () -> Unit {
        listeners.add(listener)
        return { listeners.remove(listener) }
    }

    private fun onChange() {
        for (listener in listeners.toList()) listener()
    }

    var cities: List<City> = emptyList()
        private set
    var walks: List<Walk> = emptyList()
        private set
    var selectedCityId: UUID? = null
        private set
    /**
     * Bumps when the map should fly to the selected place: when you pick or add one,
     * not when it changes because you've walked into it.
     */
    var flyToSelected = 0
        private set
    /** Where you were at the last GPS fix. */
    var lastLocation: TrackPoint? = null
        private set
    /**
     * Set when the app opens, so the next fix selects the place you're in. Otherwise the
     * selection only follows you on a walk, so looking at another place sticks.
     */
    var placeYouOnNextFix = true
    var activeWalk: Walk? = null
        private set
    /** Accepted fixes from the current walk, for drawing the line on the map. */
    var activePath: List<Coordinate> = emptyList()
        private set
    /** Tiles uncovered on the current walk, per city, so the map can make a fuss of them. */
    var freshTiles: Map<UUID, Set<Hex>> = emptyMap()
        private set
    /** Bumps whenever any city's tiles change. */
    var tilesRevision = 0
        private set
    /** Bumps for every newly uncovered tile, to drive haptics. */
    var revealCount = 0
        private set
    /**
     * True while an always-on walk has started but you haven't gone far enough yet to
     * be sure it's a real one. Nothing gets uncovered until it's sure.
     */
    val autoWalkPending: Boolean get() = activeWalk?.stage == WalkStage.Tentative
    /** When each sticker was found, by lore id. */
    var foundStickers: Map<String, SwiftDate> = emptyMap()
        private set(value) {
            field = value
            secretsRevision++
        }
    /** Stickers just found, waiting to pop up. */
    var stickerQueue: List<LoreEntry> = emptyList()
        private set
    /**
     * Secrets that turned up under tiles you'd already walked, say from an update or
     * a newly added place. Too many to pop up one by one, so the map just says how many.
     */
    var secretsAlreadyWalked = 0
        private set
    /** Set when a walk ends (or one's rewatched from history), to play the celebration. */
    var recap: WalkRecap? = null
        private set
    private var recapRequest = 0

    /**
     * Secrets just found by walking over them, for the notification when the app's
     * closed. Set by the app, which knows whether the map's on screen.
     */
    var secretsFound: ((List<LoreEntry>) -> Unit)? = null

    private var tracer = CoverageTracer()
    private val shapes = HashMap<UUID, BoundaryShape>()
    private var lastSave = Double.NEGATIVE_INFINITY
    private var startWhenAllowed = false
    private var addedTiles: Map<UUID, Set<Hex>> = emptyMap()
    private var loading = false
    /** Bumps when the phone's data is wiped, so work that started before can't put anything back. */
    private var dataGeneration = 0
    /** Places whose last-walked dates (for the mist) haven't been worked out from the saved walks yet. */
    private val lastWalkedPending = HashSet<UUID>()
    private var fillingLastWalked = false

    /** The shop and level-reward ledger: what's been bought, claimed and equipped. */
    var ledger = Ledger()
        private set

    /**
     * What places that add themselves have looked up so far, saved in auto-places.json.
     * Up here with the rest of what [load] reads, so it's set before load runs.
     */
    var autoPlaces = AutoPlaces()
        private set

    /**
     * Exact coordinates outside saved outlines whose lookup already resolved to one of your
     * own places this session, so repeated mid-walk or idle scans don't starve discovery
     * without suppressing a different coordinate on the neighbor's side of a straddling hex.
     */
    private val askedYours = HashSet<Coordinate>()

    /**
     * What the server's said about your places that have no bundled secrets, saved in
     * server-lore.json (ServerLore, shared/lore-api.md). Up here for the same reason.
     */
    var serverLore = ServerLore()
        private set

    /** The saved walks' tile counts have been worked out, so rewards can be trusted. */
    var historyReady = false
        private set
    private var historyDone = CompletableDeferred<Unit>()
    private var batchingProgress = false
    private var historyRevision = 0
    private var placesRevision = 0
    private var secretsRevision = 0
    private var countingTilesByPlace: Map<UUID, Int> = emptyMap()
    var questTileCounts: Map<UUID, Map<UUID, Int>> = emptyMap()
        private set
    private var cachedProgression: Pair<String, Progression.State>? = null
    private var cachedHistoricalRewards: Pair<String, Progression.HistoricalRewards>? = null
    /** How many times past weeks and streaks have been worked out, for tests. */
    var progressionHistoryBuilds = 0
        private set

    /** Asks sync to push and pull shortly. Set by the app. */
    var requestSync: (() -> Unit)? = null
    /** Tells sync which places were deleted on purpose. Set by the sync engine. */
    var placesDeleted: ((List<UUID>) -> Unit)? = null
    /** Places added on this phone, by hand or by themselves, so sync sends them as new. Set by the sync engine. */
    var placesAdded: ((List<UUID>) -> Unit)? = null
    /** Tells sync which walks changed after they were saved, so they go up again. Set by the sync engine. */
    var walksChanged: ((List<UUID>) -> Unit)? = null
    /** A client for the server's street cache, from Account.client(), like sync. Tests leave it null. */
    var makePlaceClient: (suspend () -> ConvexClient?)? = null
    /** Where background place work runs (the main thread on the phone). Null in tests, which turns it off. */
    var services: CoroutineScope? = null

    /** Record walks by themselves, so there's no Start walk to press. */
    var alwaysOn = false
        set(value) {
            if (value == field) return
            field = value
            if (loading) return
            settings.alwaysOn = value
            if (value) turnOnAlwaysOn() else turnOffAlwaysOn()
            onChange()
        }

    /** In always-on mode, a walk ends after this long (seconds) without moving on foot. */
    val autoWalkGap: Double get() = settings.autoWalkGap.takeIf { it > 0 } ?: (10 * 60.0)

    /** How long until a walked tile mists over, in days (`--es mistDays 0.001` to see it today). */
    val mistDays: Double get() = settings.mistDays.takeIf { it > 0 } ?: Mist.DEFAULT_DAYS

    init {
        load()
    }

    private fun load() {
        loading = true
        cities = store.loadCities()
        autoPlaces = store.loadAutoPlaces() ?: AutoPlaces()
        if (autoPlaces.walksSince == null) {
            // Walks from before this version are left alone.
            autoPlaces = autoPlaces.copy(walksSince = now())
            store.saveAutoPlaces(autoPlaces)
        }
        ledger = store.loadProgress()
        alwaysOn = settings.alwaysOn
        loading = false

        val savedWalks = store.loadWalks()
        val saved = settings.selectedCity
        selectedCityId = cities.firstOrNull { it.id.uuidString == saved }?.id ?: cities.firstOrNull()?.id
        foundStickers = store.loadStickers()
        // Before placing stickers, so the server's secrets are still wanted.
        serverLore = store.loadServerLore() ?: ServerLore()
        LoreLibrary.useServer(serverLore, store.serverStickers)
        placeStickers()
        // Never trace saved routes while opening the app or handling a location fix,
        // apart from the one walk that's still recording.
        loadWalks(savedWalks)
        rebuildCountingTiles()
        prepareHistory()
        fillInLastWalked()
    }

    /**
     * Picks up where the app left off (docs/walk-lifecycle.md): closes what older versions
     * left open, finishes closing anything sealed, and carries on with the walk that was
     * recording if it's recent enough, or closes it.
     */
    private fun loadWalks(saved: List<Walk>) {
        val ids = saved.mapTo(HashSet()) { it.id }
        val all = saved.flatMap { if (it.isLegacyOpen) closeLegacy(it, ids) else listOf(it) }.sortedWith(Progression.walkedFirst)
        val open = all.filter { it.currentStage.isOpen }
        walks = all.filter { !it.currentStage.isOpen && it.short != true }
        for (walk in all) if (walk.stage == WalkStage.Sealed) commitAfterRelaunch(walk)
        // Only ever one, but a crash at the wrong moment could leave an older one too.
        for ((i, walk) in open.withIndex()) {
            val carryOn = i == open.lastIndex && canResume(walk)
            resume(walk)
            if (!carryOn) {
                val end = walk.points.lastOrNull()?.let { SwiftDate.epoch(it.time) } ?: walk.startedAt
                // If it can't be closed, keep it as the open walk rather than lose its tiles.
                if (!closeWalk(end, WalkEndReason.Recovered, byYou = !walk.isAutomatic)) break
            }
        }
        askForPendingSteps()
    }

    private fun canResume(walk: Walk): Boolean {
        if (!walk.currentStage.isOpen || walk.isLegacyOpen || !alwaysOn || !walk.isAutomatic) return false
        val last = walk.points.lastOrNull() ?: return false
        return clock() - last.time < autoWalkGap
    }

    /**
     * Carries on with a walk the app was recording when it stopped. Saved places don't
     * have its tiles (docs/walk-lifecycle.md), so they go back on the map from what it
     * saved, and its route is traced again for anything after that.
     */
    private fun resume(walk: Walk) {
        activeWalk = walk
        tracer = CoverageTracer()
        (walk.resumeAnchor ?: walk.points.lastOrNull()?.takeIf { walk.rideSeen != true })?.let { tracer.restart(from = it) }
        freshTiles = emptyMap()
        addedTiles = emptyMap()
        activePath = if (walk.stage == WalkStage.Tentative) emptyList() else walk.points.map { it.coordinate }
        if (walk.stage == WalkStage.Tentative) return
        val last = walk.points.lastOrNull() ?: return
        // What it had uncovered by its last save, then anything since.
        cities = cities.map { city ->
            val key = city.id.uuidString
            val hexes = walk.newTileHexesByPlace?.get(key)
            if (hexes.isNullOrEmpty()) return@map city
            val added = walk.addedTilesByPlace?.get(key).orEmpty()
            freshTiles = freshTiles + (city.id to hexes)
            addedTiles = addedTiles + (city.id to added)
            city.copy(visited = city.visited + hexes, tiles = city.tiles + added)
        }
        visit(CoverageTracer.samples(walk.points), last.time, quietly = true)
    }

    /**
     * The places as saved: without the open walk's new tiles, which only count once it
     * closes. That way saved places only ever hold finished walks, and a walk's credit is
     * worked out against everything before it and nothing after.
     */
    val committedCities: List<City>
        get() {
            if (activeWalk == null || freshTiles.isEmpty()) return cities
            return cities.map { city ->
                val fresh = freshTiles[city.id]
                if (fresh.isNullOrEmpty()) city
                else city.copy(visited = city.visited - fresh, tiles = city.tiles - addedTiles[city.id].orEmpty())
            }
        }

    private fun saveCities() = store.save(committedCities)

    /**
     * Ends the open walk now and closes it straight away (docs/walk-lifecycle.md): its
     * file, then its credit into saved places. Steps are asked for afterwards.
     * [byYou]: you pressed End walk, so it's kept however short.
     * [keepTracer]: the next outing starts from where the tracer is now.
     */
    private fun closeWalk(end: SwiftDate, reason: WalkEndReason, byYou: Boolean, keepTracer: Boolean = false): Boolean {
        val open = activeWalk ?: return false
        if (!open.currentStage.isOpen) return false
        val wasTentative = open.stage == WalkStage.Tentative
        var walk = open.copy(distance = CoverageTracer.distance(open.points))
        if (wasTentative && !byYou) {
            // Never far enough from the start to count, so it uncovered nothing.
            check(walk.currentStage.allows(WalkStage.Event.Dropped))
            store.delete(walk)
            clearOpenWalk(keepTracer)
            onChange()
            return true
        }
        if (wasTentative) {
            // Pressing End makes even a short outing intentional, including its tiles.
            // Confirmed first, so if the file can't be written it stays a walk that keeps them.
            visit(CoverageTracer.samples(walk.points), walk.points.lastOrNull()?.time ?: walk.startedAt.epochSeconds)
            walk = walk.moved(WalkStage.Event.Confirmed) ?: walk
            activeWalk = walk
        }
        // Measure again by today's rules, so GPS wobble at home doesn't get kept as a
        // walk. Tiles it uncovered still count.
        val kept = !walk.isAutomatic || byYou || walk.distance >= MINIMUM_AUTO_WALK
        walk = finishCoverage(walk.copy(
            endedAt = end, endReason = reason, rideSeen = null, resumeAnchor = null,
            short = if (kept) null else true,
            stepsPending = if (kept && countSteps && querySteps != null) true else null,
        ))
        walk = walk.moved(WalkStage.Event.Ended) ?: return false
        // If this can't be written, the walk stays open and closes on the next try.
        if (!store.saveWalkCheckpoint(walk)) return false
        val fresh = freshTiles
        clearOpenWalk(keepTracer)
        if (kept) {
            val history = walks
            val counts = questTileCounts
            walks = walks + walk
            questTileCounts = questTileCounts + (walk.id to fresh.mapValues { it.value.size })
            historyRevision++
            // If it ended by itself while the phone was in your pocket, this plays the
            // next time you open the app.
            recapRequest++
            if (historyReady) {
                recap = WalkRecap.make(walk, cities, fresh, foundStickers, history, clock(), counts)
            } else {
                // Quest counts aren't worked out yet, and the recap's earnings need them.
                val request = recapRequest
                val generation = dataGeneration
                val id = walk.id
                afterHistory.add {
                    val closed = walks.firstOrNull { it.id == id }
                    if (generation == dataGeneration && request == recapRequest && closed != null) {
                        recap = WalkRecap.make(closed, cities, fresh, foundStickers,
                            walks.filter { it.id != id && Progression.walkedFirst.compare(it, closed) < 0 }, clock(),
                            questTileCounts - id)
                    }
                }
            }
        } else if (fresh.isNotEmpty()) {
            // Doesn't count for walk history, distance, days or streaks, but its tiles do.
            questTileCounts = questTileCounts + (walk.id to fresh.mapValues { it.value.size })
            historyRevision++
        }
        // Any spot check from before this walk started is now stale and mustn't steal
        // selection if an earlier suburb download finishes after the walk ends.
        spotToCheck = null
        commit(walk)
        askForSteps(walk.id)
        refreshProgressPicks()
        requestSync?.invoke()
        addPlacesYouveBeen()
        onChange()
        return true
    }

    private fun clearOpenWalk(keepTracer: Boolean) {
        activeWalk = null
        activePath = emptyList()
        freshTiles = emptyMap()
        addedTiles = emptyMap()
        if (!keepTracer) tracer = CoverageTracer()
        tilesRevision++
    }

    /**
     * The rest of closing a walk: its credit saved into places, then it's done. A short
     * outing keeps its tiles as a TileCredit on each place, and its file goes only once
     * that's on disk.
     */
    private fun commit(sealed: Walk) {
        // The latest copy, so steps that came in meanwhile aren't written over.
        val walk = walks.firstOrNull { it.id == sealed.id } ?: sealed
        if (walk.stage != WalkStage.Sealed) {
            uncommitted.remove(walk.id)
            return
        }
        val shortSamples = if (walk.short == true) CoverageTracer.samples(walk.points) else emptyList()
        var extraShortCredits = false
        if (walk.short == true) {
            val minute = Mist.minute(walk.startedAt.epochSeconds)
            cities = cities.map { city ->
                if (city.tileCredits.orEmpty().any { it.id == walk.id }) return@map city
                val key = city.id.uuidString
                val hexes = walk.newTileHexesByPlace?.get(key)
                if (!hexes.isNullOrEmpty()) {
                    city.copy(
                        tileCredits = city.tileCredits.orEmpty() + City.TileCredit(walk.id, walk.startedAt, hexes),
                        updatedAt = now(),
                    )
                } else if (hexes == null && shortSamples.isNotEmpty()) {
                    // A suburb arrived (e.g. via sync) while this short outing waited to commit:
                    // credit it directly before deciding whether any samples remain outside saved places.
                    val (visited, fresh) = city.visit(shortSamples, shape(city))
                    if (fresh.isNotEmpty()) {
                        extraShortCredits = true
                        questTileCounts = questTileCounts + (walk.id to (questTileCounts[walk.id].orEmpty() + (city.id to fresh.size)))
                        visited.copy(
                            tileCredits = visited.tileCredits.orEmpty() + City.TileCredit(walk.id, walk.startedAt, fresh),
                            updatedAt = now(),
                        ).mergingLastWalked(fresh.associateWith { minute })
                    } else {
                        city
                    }
                } else {
                    city
                }
            }
        }
        // Its tiles go up with each place it reached, so they count as a change to sync.
        val credit = walk.newTileHexesByPlace
        val reached = credit.orEmpty().filterValues { it.isNotEmpty() }.keys
        cities = cities.map { city -> if (credit == null || city.id.uuidString in reached) city.copy(updatedAt = now()) else city }
        // Until the places are on disk, the sealed file is the only record of this walk's
        // credit. If they can't be written, it stays sealed and is tried again.
        if (!store.writeCities(committedCities)) {
            uncommitted[walk.id] = walk
            return
        }
        if (extraShortCredits) {
            historyRevision++
            tilesRevision++
            requestSync?.invoke()
        }
        if (walk.short == true) {
            // Persist short outings that stepped outside saved places BEFORE deleting the
            // sealed checkpoint, so a crash or write failure never loses them.
            if (shortSamples.any { s -> cities.none { shape(it).contains(HexGrid.projection.project(s)) } }) {
                val updated = autoPlaces.addPendingOuting(walk.id, walk.startedAt, shortSamples).tidied(now())
                if (!store.writeAutoPlaces(updated)) {
                    uncommitted[walk.id] = walk
                    return
                }
                autoPlaces = updated
            }
            uncommitted.remove(walk.id)
            val done = walk.moved(WalkStage.Event.Committed) ?: return
            store.delete(done)
        } else {
            uncommitted.remove(walk.id)
            val done = walk.moved(WalkStage.Event.Committed) ?: return
            store.save(done)
            walks = walks.map { if (it.id == done.id) done else it }
        }
    }

    private fun retryCommits() {
        for (walk in uncommitted.values.sortedWith(Progression.walkedFirst)) commit(walk)
    }

    /**
     * A walk that closed just before the app stopped, whose credit may not have reached
     * the saved places. Adding it again changes nothing if it did.
     */
    private fun commitAfterRelaunch(walk: Walk) {
        val last = walk.points.lastOrNull()
        if (walk.newTileHexesByPlace == null && last != null) {
            // Unknown credit, so the route itself is what puts its tiles in the places.
            val samples = CoverageTracer.samples(walk.points)
            cities = cities.map { city ->
                val (visited, traced) = city.visit(samples, shape(city))
                val walked = visited.noteWalked(samples, last.time, mistDays).city
                if (traced.isEmpty()) walked
                else walked.copy(updatedAt = now()).also { unlockStickers(it, traced, notify = false, popUp = false) }
            }
        }
        cities = cities.map { city ->
            val key = city.id.uuidString
            val hexes = walk.newTileHexesByPlace?.get(key)
            if (hexes.isNullOrEmpty()) city
            else city.copy(visited = city.visited + hexes, tiles = city.tiles + walk.addedTilesByPlace?.get(key).orEmpty(),
                updatedAt = now())
        }
        for (city in cities) {
            val hexes = walk.newTileHexesByPlace?.get(city.id.uuidString)
            if (!hexes.isNullOrEmpty()) unlockStickers(city, hexes, notify = false, popUp = false)
        }
        commit(walk)
    }

    /**
     * Older versions saved tiles into places as you walked, and only closed a walk once
     * its steps came in, carrying the next outing inside it. Close each of those now with
     * the credit it had saved: its tiles are already in the saved places. One that was
     * still recording, or never saved credit, comes back open, to be traced again and
     * carried on or closed like any other.
     */
    private fun closeLegacy(walk: Walk, existing: Set<UUID>): List<Walk> {
        val request = walk.pendingFinish
        val carried = request?.carried.orEmpty().filter { it.id !in existing }
        val closed = ArrayList<Walk>()
        // The outings it carried go first: until each has its own file, the parent's is the
        // only copy. If one can't be written, the parent is left as it was for next time.
        for (outing in carried) {
            val migrated = migrateLegacy(outing, request = null, first = false) ?: return emptyList()
            migrated.walk?.let(closed::add)
        }
        val migrated = migrateLegacy(walk, request, first = true) ?: return closed
        migrated.walk?.let(closed::add)
        return closed
    }

    /** An outing from an older version's file, saved under the new rules: [walk] is null when it's dropped. */
    private class Migrated(val walk: Walk?)

    /** One outing from an older version's file, saved under the new rules, or null when it couldn't be written. */
    private fun migrateLegacy(legacy: Walk, request: LegacyFinish?, first: Boolean): Migrated? {
        val byYou = request?.byYou == true
        val outing = legacy.copy(pendingFinish = null, continuation = null,
            rideSeen = if (legacy.continuation == "rode") true else legacy.rideSeen,
            distance = CoverageTracer.distance(legacy.points))
        val credited = outing.newTileHexesByPlace.orEmpty().values.any { it.isNotEmpty() }
        val reopened = outing.copy(stage =
            if (credited || !outing.isAutomatic || displacement(outing.points) >= AUTO_WALK_CONFIRM_DISTANCE) WalkStage.Walking
            else WalkStage.Tentative)
        // Without saved credit, its tiles may not have reached the places (a carried outing,
        // or a save just after launch), so it's traced again like any open walk, and its
        // credit left unknown for history to work out. With saved credit, the walk carries on
        // if it was still recording and recent enough, its credit back on the map.
        // One whose finish was already asked for (End, say) is closed as it was asked.
        if ((outing.newTileHexesByPlace == null && (!first || request == null)) || (first && request == null && canResume(reopened))) {
            return if (store.saveWalkCheckpoint(reopened)) Migrated(reopened) else null
        }
        val ended = outing.copy(
            endedAt = request?.at ?: outing.points.lastOrNull()?.let { SwiftDate.epoch(it.time) } ?: outing.startedAt,
            endReason = request?.reason ?: WalkEndReason.Recovered,
            resumeAnchor = null, rideSeen = null,
        )
        val kept = !outing.isAutomatic || byYou || countsAsAutoWalk(outing.points)
        if (!kept && !credited) {
            store.delete(ended)
            return Migrated(null)
        }
        val sealed = ended.copy(short = if (kept) null else true, stepsPending = if (kept && countSteps) true else null,
            stage = WalkStage.Sealed)
        return if (store.saveWalkCheckpoint(sealed)) Migrated(sealed) else null
    }

    private fun rebuildCountingTiles() {
        countingTilesByPlace = Progression.countingTiles(cities)
    }

    /** Waits until the saved walks' tile counts are worked out. */
    suspend fun waitForHistory() = historyDone.await()

    private fun prepareHistory() {
        val generation = dataGeneration
        // The open walk's tiles are counted live, from freshTiles, until it closes.
        val savedWalks = walks
        val savedCities = committedCities
        fun install(repaired: Progression.Backfill) {
            if (generation != dataGeneration) return
            installBackfill(repaired)
            historyReady = true
            historyRevision++
            historyDone.complete(Unit)
            refreshProgressPicks()
            val waiting = afterHistory.toList()
            afterHistory.clear()
            for (run in waiting) run()
            onChange()
        }
        val scope = historyScope
        if (scope == null) install(Progression.backfill(savedWalks, savedCities)) else scope.launch {
            install(withContext(Dispatchers.Default) { Progression.backfill(savedWalks, savedCities) })
        }
    }

    /** Saves walks whose tile identities were recovered, and keeps the counts for rewards. */
    private fun installBackfill(repaired: Progression.Backfill) {
        val byId = HashMap<UUID, Walk>()
        for (walk in repaired.walks) byId.putIfAbsent(walk.id, walk)
        walks = walks.map { walk ->
            val recovered = byId[walk.id] ?: return@map walk
            val newTiles = recovered.newTileHexesByPlace?.values?.sumOf { it.size } ?: recovered.newTiles
            if (walk.newTiles == newTiles && walk.newTilesByPlace == recovered.newTilesByPlace && walk.newTileHexesByPlace == recovered.newTileHexesByPlace) {
                walk
            } else {
                walk.copy(newTiles = newTiles, newTilesByPlace = recovered.newTilesByPlace, newTileHexesByPlace = recovered.newTileHexesByPlace)
                    .also { store.save(it) }
            }
        }
        // Anything closed while the backfill ran isn't in it: keep its counts.
        val counts = HashMap(questTileCounts)
        counts.putAll(repaired.counts)
        for (walk in walks) if (walk.id !in counts) counts[walk.id] = Progression.countsByPlaceId(walk.newTilesByPlace)
        questTileCounts = counts
    }

    val selectedCity: City? get() = cities.firstOrNull { it.id == selectedCityId }

    // Walks

    fun startWalk() {
        if (activeWalk != null || alwaysOn) return
        when (location.authorization) {
            LocationAccess.Authorization.NotDetermined -> {
                startWhenAllowed = true
                location.requestPermission()
                return
            }
            LocationAccess.Authorization.Denied -> return
            LocationAccess.Authorization.Allowed -> Unit
        }
        activeWalk = Walk(startedAt = now(), newTilesByPlace = emptyMap(), newTileHexesByPlace = emptyMap(), addedTilesByPlace = emptyMap(),
            stage = WalkStage.Walking)
        activePath = emptyList()
        freshTiles = emptyMap()
        addedTiles = emptyMap()
        tracer = CoverageTracer()
        if (inForeground) {
            checkSpotOnNextFix = true
            // Only use a fresh fix; a stale one from earlier shouldn't consume the check.
            lastLocation?.takeIf { clock() - it.time <= 10 }?.let(::noteWhereYouAre)
        }
        onChange()
    }

    fun endWalk() {
        if (activeWalk == null) return
        closeWalk(now(), WalkEndReason.You, byYou = true)
    }

    /** The celebration's closed. */
    fun dismissRecap() {
        if (recap == null) return
        recap = null
        onChange()
    }

    /**
     * Works out a historical walk's recap and the pre-walk cloud state of every untouched place
     * off the main thread. Used by both replay and video export.
     */
    suspend fun buildHistoricalRecap(walk: Walk): Pair<WalkRecap, List<City>> {
        val earlier = walks.filter { it.id != walk.id && it.startedAt < walk.startedAt }
        val savedCities = cities
        val counts = questTileCounts
        val found = foundStickers
        val now = clock()
        return withContext(Dispatchers.Default) {
            computeHistoricalRecap(walk, earlier, savedCities, counts, found, now)
        }
    }

    private fun computeHistoricalRecap(
        walk: Walk,
        earlier: List<Walk>,
        savedCities: List<City>,
        counts: Map<UUID, Map<UUID, Int>>,
        found: Map<String, SwiftDate>,
        now: Double,
    ): Pair<WalkRecap, List<City>> {
        class SampledWalk(points: List<TrackPoint>) {
            val samples = CoverageTracer.samples(points)
            val south: Double
            val north: Double
            val west: Double
            val east: Double
            init {
                var loLat = Double.POSITIVE_INFINITY; var hiLat = Double.NEGATIVE_INFINITY
                var loLon = Double.POSITIVE_INFINITY; var hiLon = Double.NEGATIVE_INFINITY
                for (c in samples) {
                    if (c.lat < loLat) loLat = c.lat; if (c.lat > hiLat) hiLat = c.lat
                    if (c.lon < loLon) loLon = c.lon; if (c.lon > hiLon) hiLon = c.lon
                }
                south = loLat; north = hiLat; west = loLon; east = hiLon
            }
            fun overlaps(b: com.mikecann.walkies.place.Boundary.Bounds, pad: Double = 0.002): Boolean =
                samples.isNotEmpty() &&
                    north + pad >= b.south && south - pad <= b.north &&
                    east + pad >= b.west && west - pad <= b.east
        }

        val targetSampled = SampledWalk(walk.points)
        val earlierSampled = earlier.map { SampledWalk(it.points) }

        val fresh = HashMap<UUID, Set<Hex>>()
        val preWalkOthers = ArrayList<City>()
        val afterCities = savedCities.map { saved ->
            val b = saved.boundary.bounds
            var city = saved.copy(visited = emptySet())
            val overlappingEarlier = earlierSampled.filter { it.overlaps(b) }
            val targetOverlaps = targetSampled.overlaps(b)
            if (overlappingEarlier.isEmpty() && !targetOverlaps) {
                preWalkOthers.add(city)
                return@map city
            }
            val shape = city.shape()
            for (old in overlappingEarlier) {
                city = city.visit(old.samples, shape).first
            }
            val beforeWalk = city
            val (after, new) = if (targetOverlaps) city.visit(targetSampled.samples, shape) else Pair(city, emptySet())
            if (new.isNotEmpty()) {
                fresh[city.id] = new
            } else {
                preWalkOthers.add(beforeWalk)
            }
            after
        }
        val recap = WalkRecap.make(walk, afterCities, fresh, found, earlier, now, counts)
            .copy(isRewatch = true, earnings = Progression.WalkEarnings())
        return recap to preWalkOthers
    }

    /**
     * Plays an old walk's replay again, from walk history. Which tiles were new on it
     * is worked out again: the tiles under its route that no earlier walk crossed.
     * It's marked as a rewatch, so it only recaps the walk and awards nothing.
     */
    fun replay(walk: Walk) {
        val earlier = walks.filter { it.id != walk.id && it.startedAt < walk.startedAt }
        val savedCities = cities
        val counts = questTileCounts
        val found = foundStickers
        val now = clock()
        val generation = dataGeneration
        val request = ++recapRequest
        fun show(result: WalkRecap) {
            if (generation != dataGeneration || request != recapRequest) return
            recap = result
            onChange()
        }
        val scope = services
        if (scope == null) {
            show(computeHistoricalRecap(walk, earlier, savedCities, counts, found, now).first)
        } else {
            scope.launch {
                val result = withContext(Dispatchers.Default) {
                    computeHistoricalRecap(walk, earlier, savedCities, counts, found, now).first
                }
                show(result)
            }
        }
    }

    /** The End walk button on an always-on walk: ends it now and plays the celebration. */
    fun endAutoWalk() {
        if (activeWalk?.isAutomatic != true) return
        closeWalk(now(), WalkEndReason.You, byYou = true)
    }

    private fun finishCoverage(walk: Walk): Walk {
        // From an older version, with tiles it found before then already in the places:
        // left unknown, so history works its credit out from its route (Progression.backfill).
        // A short outing needs its tiles for its TileCredit, so it keeps what it has.
        if (walk.newTileHexesByPlace == null && walk.short != true) return walk
        return walk.copy(
        newTilesByPlace = countsByPlace(freshTiles),
        newTileHexesByPlace = hexesByPlace(freshTiles),
        addedTilesByPlace = hexesByPlace(addedTiles),
        newTiles = freshTiles.values.sumOf { it.size },
        )
    }

    /** Saves the walk so far and the places, say when the app goes into the background. */
    fun saveNow(waiting: Boolean = false) {
        retryCommits()
        activeWalk?.let { walk ->
            val saved = finishCoverage(walk).copy(resumeAnchor = tracer.anchor)
            activeWalk = saved
            store.save(saved)
        }
        saveCities()
        lastSave = clock()
        if (waiting) store.flush()
    }

    /**
     * What the motion chip says, for a walk's points. It only reports while always on is on
     * (WalkiesApplication.refreshTracking), so with always on off what it last said is stale
     * (a "still" from sitting down to switch it off, an "in a car" from the drive there) and
     * would be saved into every point of a walk you start, which then counts nothing.
     */
    private val chip: Motion get() = if (alwaysOn) motion else Motion.Unknown

    /** A GPS fix. */
    fun record(fix: TrackPoint) {
        // A cached fix from wherever you last were when tracking starts.
        if (clock() - fix.time > 10) return
        lastLocation = fix
        var point = fix
        if (chip.onWheels) point = point.copy(wheels = true)
        // Fixes marked still are ignored, so a "still" the chip hasn't caught up on yet kept
        // whole walks from starting (Dad's Pixel, 1 and 2 Nov 2026). Not when the fix itself
        // shows you walking.
        if (chip.still && !CoverageTracer.atWalkingPace(fix)) point = point.copy(still = true)
        if (alwaysOn) {
            recordAlwaysOn(point)
        } else if (activeWalk != null) {
            recordWalk(point)
        }
        if (activeWalk != null || placeYouOnNextFix) {
            placeYouOnNextFix = false
            followIntoPlace(point.coordinate)
        }
        noteWhereYouAre(point)
        prepareLoreNear(fix.coordinate, onlyIfMoved = true)
        onChange()
    }

    /**
     * On a walk, whichever of your places you're in becomes the selected one, so the
     * percentage is for where you are. The map doesn't jump to it.
     */
    private fun followIntoPlace(point: Coordinate) {
        selectedCity?.let { current -> if (shape(current).contains(current.grid.projection.project(point))) return }
        cities.firstOrNull { shape(it).contains(it.grid.projection.project(point)) }?.let {
            selectedCityId = it.id
            settings.selectedCity = it.id.uuidString
        }
    }

    /** Picks a place to look at, and flies the map there. */
    fun select(id: UUID) {
        selectedCityId = id
        settings.selectedCity = id.uuidString
        flyToSelected++
        onChange()
    }

    /** A walk you started yourself: keep every fix. */
    private fun recordWalk(point: TrackPoint) {
        var walk = activeWalk ?: return
        if (!walk.currentStage.isOpen) return
        walk = walk.copy(points = walk.points + point)
        val step = tracer.add(point)
        walk = apply(step, point, walk)
        activeWalk = walk
        saveIfDue()
        if (step.samples.isNotEmpty()) checkPlacesWhileWalking(point.coordinate)
    }

    /**
     * Always on: a walk starts the moment you're moving on foot and ends once you've
     * stopped for a while or ridden somewhere. Only on-foot fixes are kept, so drives
     * don't fill the phone.
     */
    private fun recordAlwaysOn(point: TrackPoint) {
        val last = activeWalk?.points?.lastOrNull()
        if (last != null && point.time - last.time >= autoWalkGap &&
            !closeWalk(SwiftDate.epoch(last.time), WalkEndReason.Gap, byYou = false)) {
            // It couldn't be saved closed. Leave this fix out rather than add it to the old walk.
            return
        }
        // In a car or on a bike, by the motion chip or a trustworthy GPS speed.
        if (riding(point)) noteRide()
        val anchor = tracer.anchor
        val step = tracer.add(point)
        activeWalk?.takeIf { it.points.size == 1 }?.let { walk ->
            if (point.time - walk.points.first().time > FRESH_START && tracer.anchor == point) {
                activeWalk = walk.copy(startedAt = SwiftDate.epoch(point.time), points = listOf(point), distance = 0.0,
                    resumeAnchor = point)
                activePath = emptyList()
                saveNow(waiting = true)
                return
            }
        }
        if (step.samples.isEmpty()) {
            // An unconfirmed arrival isn't a walking point, but it decides where the next
            // outing begins after a relaunch.
            activeWalk?.let { walk ->
                if (walk.resumeAnchor != tracer.anchor) {
                    val saved = finishCoverage(walk).copy(resumeAnchor = tracer.anchor)
                    activeWalk = saved
                    store.save(saved)
                }
            }
            return
        }
        // Only decided once you're walking on from the new spot, so one bad fix can't
        // end a walk. The next outing starts where you turned up.
        val walkEnd = activeWalk?.points?.lastOrNull()
        if (walkEnd != null && anchor != null && rode(walkEnd, anchor) &&
            !closeWalk(SwiftDate.epoch(walkEnd.time), WalkEndReason.Rode, byYou = false, keepTracer = true)) {
            return
        }
        // The tracer's last spot can be hours old when the GPS has been off (the first fix
        // after a restart, then nothing until you head out). Start from this fix instead, or
        // the walk says it began back then: Dad's 16:20 walk on 30 Oct 2026 ran from 11:00.
        if (activeWalk == null && anchor != null && point.time - anchor.time > FRESH_START) return
        if (activeWalk == null) {
            activeWalk = Walk(
                startedAt = SwiftDate.epoch(anchor?.time ?: point.time),
                newTilesByPlace = emptyMap(), newTileHexesByPlace = emptyMap(), addedTilesByPlace = emptyMap(),
                automatic = true, stage = WalkStage.Tentative,
            )
            activePath = emptyList()
            freshTiles = emptyMap()
            addedTiles = emptyMap()
        }
        var walk = activeWalk ?: return
        // The fix this step started from, so replaying the points gives the same
        // route, distance and tiles as recording them did.
        var points = walk.points
        if (anchor != null && points.lastOrNull() != anchor) points = points + anchor
        walk = walk.copy(points = points + point, rideSeen = null, resumeAnchor = tracer.anchor)
        if (walk.stage == WalkStage.Tentative) {
            walk = walk.copy(distance = walk.distance + step.distance)
            if (displacement(walk.points) >= AUTO_WALK_CONFIRM_DISTANCE) {
                // It's a real walk: uncover everything since it started in one go.
                walk = walk.moved(WalkStage.Event.Confirmed) ?: walk
                activeWalk = walk
                val samples = CoverageTracer.samples(walk.points)
                activePath = samples
                val uncovered = visit(samples, point.time)
                walk = walk.copy(newTiles = walk.newTiles + uncovered)
                revealCount += uncovered
                // Saved now: a file still saying tentative is deleted if the app stops
                // and doesn't come back within the gap.
                activeWalk = walk
                saveNow()
                checkPlacesWhileWalking(point.coordinate)
                return
            }
        } else {
            walk = apply(step, point, walk)
        }
        activeWalk = walk
        saveIfDue()
        if (walk.stage != WalkStage.Tentative && step.samples.isNotEmpty()) checkPlacesWhileWalking(point.coordinate)
    }

    private fun riding(point: TrackPoint) = point.wheels == true ||
        (point.accuracy in 0.0..CoverageTracer.MAX_ACCURACY && (point.speed ?: 0.0) > CoverageTracer.MAX_SPEED)

    /**
     * A ride since the last walking fix. Saved straight away, so a relaunch in the car
     * still knows the next walking fix may be somewhere else entirely.
     */
    private fun noteRide() {
        val walk = activeWalk ?: return
        if (!walk.isAutomatic) return
        // Any arrival the tracer had is from before this ride, so it goes too.
        val hadArrival = tracer.anchor != null
        tracer = CoverageTracer()
        if (walk.rideSeen == true && !hadArrival) return
        activeWalk = walk.copy(rideSeen = true)
        saveNow(waiting = true)
    }

    /**
     * You've turned up somewhere you can't have walked to from the walk's last spot:
     * too far too fast, or the phone saw you riding in between.
     */
    private fun rode(last: TrackPoint, start: TrackPoint): Boolean {
        val distance = last.coordinate.distance(start.coordinate)
        if (distance <= CoverageTracer.MAX_GAP) return false
        val elapsed = start.time - last.time
        return activeWalk?.rideSeen == true || elapsed <= 0 || distance / elapsed > CoverageTracer.MAX_SPEED
    }

    /** How far a pending walk has got from where it started, in metres. */
    val pendingWalkDistance: Double get() = activeWalk?.let { displacement(it.points) } ?: 0.0

    private fun apply(step: CoverageTracer.Step, point: TrackPoint, walk: Walk): Walk {
        var result = walk.copy(distance = walk.distance + step.distance)
        if (step.samples.isEmpty()) return result
        val origin = step.origin
        if (origin != null && activePath.lastOrNull() != origin) activePath = activePath + origin
        activePath = activePath + point.coordinate
        val uncovered = visit(step.samples, point.time)
        if (uncovered > 0) {
            result = result.copy(newTiles = result.newTiles + uncovered)
            revealCount += uncovered
        }
        return result
    }

    private fun saveIfDue() {
        if (clock() - lastSave > 30) saveNow()
    }

    /**
     * Closes an always-on walk that's gone quiet. New fixes do this too, but there
     * may not be any for a while, so the app checks again whenever it comes back.
     */
    fun finishStaleAutoWalk() {
        val walk = activeWalk ?: return
        if (!walk.isAutomatic) return
        val last = walk.points.lastOrNull() ?: return
        if (clock() - last.time >= autoWalkGap) closeWalk(SwiftDate.epoch(last.time), WalkEndReason.Quiet, byYou = false)
    }

    private fun turnOnAlwaysOn() {
        // Hand over from a walk you started yourself, without the summary popping up.
        if (activeWalk != null) {
            endWalk()
            recap = null
        }
        tracer = CoverageTracer()
    }

    private fun turnOffAlwaysOn() {
        val walk = activeWalk ?: return
        if (!walk.isAutomatic) return
        closeWalk(walk.points.lastOrNull()?.let { SwiftDate.epoch(it.time) } ?: walk.startedAt, WalkEndReason.AlwaysOnOff, byYou = false)
    }

    /** Location permission changed. Starts the walk that was waiting on it. */
    fun authorizationChanged() {
        if (!startWhenAllowed || location.authorization == LocationAccess.Authorization.NotDetermined) {
            onChange()
            return
        }
        startWhenAllowed = false
        startWalk()
        onChange()
    }

    /**
     * Marks these points as visited in every city, walked at [time] (seconds since
     * 1970). Returns how many tiles were new. [quietly]: tracing a resumed walk again, so
     * no pop-ups or alerts.
     */
    private fun visit(points: List<Coordinate>, time: Double, quietly: Boolean = false): Int {
        var uncovered = 0
        val updated = cities.toMutableList()
        val mistDays = mistDays
        for (i in updated.indices) {
            val original = updated[i]
            val (visitedCity, fresh) = original.visit(points, shape(original))
            // Every tile walked gets today's date, clearing any mist over it. That
            // changes nothing else: no tiles, %, shells or quests.
            val walked = visitedCity.noteWalked(points, time, mistDays)
            val visited = walked.city
            if (walked.changed && fresh.isEmpty()) {
                updated[i] = visited.copy(updatedAt = now())
                if (walked.cleared.isNotEmpty()) tilesRevision++
            }
            if (fresh.isEmpty()) continue
            val city = visited.copy(updatedAt = now())
            updated[i] = city
            freshTiles = freshTiles + (city.id to (freshTiles[city.id].orEmpty() + fresh))
            addedTiles = addedTiles + (city.id to (addedTiles[city.id].orEmpty() + (fresh - original.tiles)))
            countingTilesByPlace = countingTilesByPlace + (city.id to ((countingTilesByPlace[city.id] ?: 0) + fresh.size))
            tilesRevision++
            uncovered += fresh.size
            unlockStickers(city, fresh, notify = !quietly, popUp = !quietly)
        }
        cities = updated.toList()
        if (uncovered > 0) refreshProgressPicks()
        return uncovered
    }

    // Stickers

    /** Every sticker hidden in the selected city, found or not. */
    val stickersHere: List<Pair<LoreEntry, Hex>>
        get() = selectedCity?.stickers.orEmpty()
            .mapNotNull { (id, hex) -> loreEntry(id)?.let { it to hex } }
            .sortedBy { it.first.title }

    /**
     * A pin another phone put down for one of the server's secrets, before this phone
     * has heard from the server about that place. It stays, so the secret keeps the
     * same tile on every phone.
     */
    private fun waitingForServer(id: String, city: City): Boolean {
        val osmId = city.osmId ?: return false
        return id.startsWith("osm$osmId-") && !serverLore.hasAnswered(osmId)
    }

    /**
     * A secret by id, bundled or from the server. This model's own server secrets,
     * rather than what LoreLibrary was last handed (loreEntry in AppModel.swift).
     */
    private fun loreEntry(id: String): LoreEntry? = LoreLibrary.bundledEntry(id) ?: serverLore.entry(id)

    /** The first sticker in the queue has been seen; on to the next. */
    fun popSticker() {
        if (stickerQueue.isEmpty()) return
        stickerQueue = stickerQueue.drop(1)
        onChange()
    }

    /** The "new secrets in places you've walked" card has been seen or closed. */
    fun dismissSecretsAlreadyWalked() {
        if (secretsAlreadyWalked == 0) return
        secretsAlreadyWalked = 0
        onChange()
    }

    /**
     * Hides each place's secrets under its tiles. A secret that now belongs to a
     * different place (say its suburb's just been added) moves there, unless you've
     * already found it, when it stays where you found it. Secrets under tiles you've
     * already walked are yours straight away.
     */
    private fun placeStickers() {
        val assigned = LoreLibrary.assign(LoreLibrary.bundled, cities, serverLore.byPlace) { city, point ->
            shape(city).contains(city.grid.projection.project(point))
        }
        var changed = false
        val updated = cities.toMutableList()
        for (i in updated.indices) {
            val wanted = assigned[updated[i].id].orEmpty().mapTo(HashSet()) { it.id }
            val placed = updated[i].stickers ?: continue
            val leaving = placed.keys.filter { it !in wanted && foundStickers[it] == null && !waitingForServer(it, updated[i]) }
            if (leaving.isEmpty()) continue
            updated[i] = updated[i].copy(stickers = placed - leaving.toSet(), updatedAt = now())
            changed = true
        }
        val hidden = updated.flatMapTo(HashSet()) { it.stickers.orEmpty().keys }
        for (i in updated.indices) {
            val missing = assigned[updated[i].id].orEmpty().filter { it.id !in hidden }
            if (missing.isEmpty()) continue
            val placed = updated[i].stickers.orEmpty()
            // The ones already here stay where they are.
            updated[i] = updated[i].copy(
                stickers = updated[i].placeStickers(missing, placed.values.toSet()) + placed,
                updatedAt = now(),
            )
            changed = true
            secretsAlreadyWalked += unlockStickers(updated[i], updated[i].visited, notify = false, popUp = false)
        }
        if (changed) {
            cities = updated.toList()
            tilesRevision++
            saveCities()
        }
    }

    /**
     * Secrets hidden under these tiles are yours. [notify]: found by walking just now,
     * so it's dated now and gets a notification if the app's closed; otherwise it was
     * under a tile you'd already explored. [popUp]: queue it to pop up. Returns how many.
     */
    private fun unlockStickers(city: City, hexes: Set<Hex>, notify: Boolean, popUp: Boolean): Int {
        val placed = city.stickers ?: return 0
        val ids = placed.filter { it.value in hexes && foundStickers[it.key] == null }.keys.sorted()
        if (ids.isEmpty()) return 0
        val entries = ids.mapNotNull(::loreEntry)
        val at = if (notify) now() else SwiftDate.distantFuture
        foundStickers = foundStickers + entries.associate { it.id to at }
        store.saveStickers(foundStickers)
        if (popUp) stickerQueue = stickerQueue + entries
        if (notify && entries.isNotEmpty()) secretsFound?.invoke(entries)
        refreshProgressPicks()
        requestSync?.invoke()
        return entries.size
    }

    // Secrets from the server

    /** Secrets that have just come from the server, or a place that's turned out quiet, for a note on the map. */
    var loreNotice: LoreNotice? = null
        private set

    /** [count] is how many arrived; none means there wasn't much to find there. */
    data class LoreNotice(val id: UUID, val name: String, val count: Int)

    private var refreshingLore = false
    /** Places to ask about straight after the ask that's going. */
    private val loreAgain = HashSet<Long>()
    /** Tests stand in for lore:forPlace and the sticker download. */
    var askForLore: (suspend (Long) -> ServerLore.Answer)? = null
    var downloadSticker: (suspend (String) -> ByteArray)? = null

    /** One of your places the server's still looking for secrets in, the selected one first, for a line on the map. */
    val lookingForSecrets: City?
        get() {
            val looking = cities.filter { city -> city.osmId?.let { serverLore.place(it)?.status?.isLooking } == true }
            return looking.firstOrNull { it.id == selectedCityId } ?: looking.firstOrNull()
        }

    /** The note's been seen or tapped. */
    fun dismissLoreNotice() {
        if (loreNotice == null) return
        loreNotice = null
        onChange()
    }

    /**
     * Asks the server about your places without bundled secrets that are due a look
     * ([ServerLore.due]), and [now] straight away. Called when the app opens, after
     * each sync and every couple of minutes while it's open. With none of those places,
     * or none due, it makes no calls at all.
     */
    fun refreshLore(now: Long? = null) {
        val scope = services ?: return
        lastLocation?.let { prepareLoreNear(it.coordinate) }
        scope.launch { updateLore(now) }
    }

    // Secrets for the suburbs round you

    private var lorePrep = LorePrep()
    private var preparingLore = false
    /** Where and when the suburbs round you were last looked at, so it isn't on every fix. */
    private var lorePrepSpot: Coordinate? = null
    private var lorePrepCheckedAt = Double.NEGATIVE_INFINITY
    /** Tests stand in for lore:prepare. */
    var prepareLore: (suspend (List<Long>) -> Unit)? = null

    /**
     * Asks the server to start on secrets for the suburb you're in and the ones next to
     * it ([LorePrep]), when that list changes, or again after half an hour for the same
     * list. Only signed in, and fire-and-forget: if it fails, it's just logged. Called
     * when the app opens and after each sync, and as you move about ([onlyIfMoved]:
     * once you've gone 100 m or a few minutes have passed since the last look).
     */
    private fun prepareLoreNear(here: Coordinate, onlyIfMoved: Boolean = false) {
        val scope = services ?: return
        if (prepareLore == null && makePlaceClient == null) return
        val now = clock()
        val last = lorePrepSpot
        if (onlyIfMoved && last != null && last.distance(here) < LORE_PREP_MOVE && now - lorePrepCheckedAt < LORE_PREP_CHECK) return
        lorePrepSpot = here
        lorePrepCheckedAt = now
        if (preparingLore) return
        val ids = LorePrep.around(
            here,
            cities.map { LorePrep.Suburb(it.osmId, it.boundary) },
            nearby.map { LorePrep.Suburb(it.osmId, it.boundary) },
        ) { id -> id in LoreLibrary.bundledOsmIds || serverLore.place(id)?.status == ServerLore.Status.Bundled }
        if (!lorePrep.due(ids, now)) return
        preparingLore = true
        val generation = dataGeneration
        scope.launch {
            try {
                val send = prepareLore ?: run {
                    // Signed out: nothing's noted as asked, so it asks once you've signed in.
                    val client = makePlaceClient?.invoke() ?: return@launch
                    val call: suspend (List<Long>) -> Unit = { list ->
                        client.mutation("lore:prepare", buildJsonObject { put("osmIds", JsonArray(list.map(::JsonPrimitive))) })
                    }
                    call
                }
                if (generation != dataGeneration) return@launch
                // Noted before asking, so a server that keeps failing isn't asked again on every fix.
                lorePrep = lorePrep.asked(ids, clock())
                send(ids)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                log.info("Couldn't ask the server to get secrets ready nearby: $e")
            } finally {
                preparingLore = false
            }
        }
    }

    suspend fun updateLore(now: Long? = null) {
        now?.let { loreAgain.add(it) }
        if (refreshingLore) return
        val (trimmed, unused) = serverLore.keepingOnly(cities.mapNotNullTo(HashSet()) { it.osmId }, foundStickers)
        serverLore = trimmed
        if (unused.isNotEmpty()) {
            for (id in unused) store.deleteServerSticker(id)
            loreChanged(emptyList())
        }
        val askable = serverLore.askable(cities)
        val due = serverLore.due(askable, now()) + loreAgain.filter { it in askable }.sorted()
        loreAgain.clear()
        if (due.isEmpty()) return
        refreshingLore = true
        try {
            val generation = dataGeneration
            val client = if (askForLore == null || downloadSticker == null) makePlaceClient?.invoke() ?: return else null
            val ask: suspend (Long) -> ServerLore.Answer = askForLore ?: { osmId ->
                ServerLore.Answer.from(client!!.query("lore:forPlace", buildJsonObject { put("osmId", osmId) }))
            }
            val download: suspend (String) -> ByteArray = downloadSticker ?: { url -> client!!.download(url) }
            val arrived = ArrayList<Pair<Long, ServerLore.Change>>()
            var changed = false
            for (osmId in due.distinct()) {
                if (generation != dataGeneration) return
                val answer = try {
                    ask(osmId)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    if (generation != dataGeneration) return
                    log.info("Couldn't ask about secrets for $osmId: $e")
                    serverLore = serverLore.asked(osmId, now())
                    continue
                }
                if (generation != dataGeneration) return
                val version = serverLore.place(osmId)?.version
                val (taken, change) = serverLore.taking(answer, osmId, now(), foundStickers)
                serverLore = taken
                if (serverLore.place(osmId)?.version != version) changed = true
                for ((id, url) in change.stickers.toSortedMap()) {
                    // One that won't download is tried again on the next ask.
                    val png = try {
                        download(url)
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        null
                    }
                    if (png == null || !ServerLore.isPng(png)) continue
                    if (generation != dataGeneration) return
                    store.saveServerSticker(png, id)
                    serverLore = serverLore.copy(savedStickers = serverLore.savedStickers + (id to url))
                    changed = true
                }
                if (change.arrived.isNotEmpty() || change.quiet) arrived += osmId to change
            }
            store.saveServerLore(serverLore)
            // Most asks just say it's the same as before, and change nothing on the map.
            if (changed || arrived.isNotEmpty()) loreChanged(arrived)
            onChange()
        } finally {
            refreshingLore = false
        }
        if (loreAgain.isNotEmpty()) refreshLore()
    }

    /**
     * The server's secrets have changed: hand them to the views, hide the new ones
     * under their place's tiles (leaving every sticker already placed where it is, and
     * dropping any taken down that you hadn't found), and say what's arrived.
     */
    private fun loreChanged(arrived: List<Pair<Long, ServerLore.Change>>) {
        LoreLibrary.useServer(serverLore, store.serverStickers)
        placeStickers()
        unlockArrivedSecrets()
        for ((osmId, change) in arrived) {
            val city = cities.firstOrNull { it.osmId == osmId } ?: continue
            loreNotice = LoreNotice(city.id, city.name, change.arrived.size)
            break
        }
    }

    /**
     * Pins already down for server secrets that hadn't arrived yet (say another phone
     * placed them) on tiles you've walked. Walking there couldn't find a secret this
     * phone didn't have, and [placeStickers] keeps the pin rather than placing it again,
     * so they're yours now, counted like newly placed ones.
     */
    private fun unlockArrivedSecrets() {
        for (city in cities) {
            val arrived = city.stickers.orEmpty().filter { (id, hex) ->
                foundStickers[id] == null && hex in city.visited &&
                    LoreLibrary.bundledEntry(id) == null && serverLore.entry(id) != null
            }
            if (arrived.isEmpty()) continue
            // Just these pins, so a bundled one under a walked tile is left as it was.
            secretsAlreadyWalked += unlockStickers(city.copy(stickers = arrived), city.visited, notify = false, popUp = false)
        }
    }

    // Places

    /**
     * [selecting]: pick it and fly there. Places that add themselves while you've got
     * others don't take you away from what you're looking at. [builtFrom]: the walks it
     * was built with ([walksToBuildWith]). The rest, ones that have ended since and ones
     * the auto-add hadn't finished with, are walked into it here, and the tiles they
     * uncover are new on them, so they count for those walks' quests too.
     */
    fun add(city: City, selecting: Boolean = true, builtFrom: List<Walk>? = null) {
        // Already one of yours: the same suburb added by hand and found by itself, or
        // added on another phone and synced meanwhile. Just go there.
        val have = cities.firstOrNull { it.id == city.id || (city.osmId != null && it.osmId == city.osmId) }
        if (have != null) {
            if (selecting) select(have.id)
            return
        }
        val shape = city.shape()
        var walked = city
        val uncovered = HashMap<UUID, Pair<Set<Hex>, Set<Hex>>>()
        val shortCredited = ArrayList<Pair<UUID, Int>>()
        if (builtFrom != null) {
            val had = builtFrom.mapTo(HashSet()) { it.id }
            // Replay unbuilt kept walks and pending short outings together in chronological
            // order so a later walk can never steal tiles earned by an earlier short outing.
            val items = ArrayList<Pair<Pair<SwiftDate, String>, Any>>()
            for (walk in walks) {
                if (walk.id !in had) items.add((walk.startedAt to walk.id.uuidString) to walk)
            }
            for (outing in autoPlaces.pendingOutings) {
                if (walked.tileCredits.orEmpty().none { it.id == outing.id }) {
                    items.add((outing.at to outing.id.uuidString) to outing)
                }
            }
            items.sortWith(compareBy<Pair<Pair<SwiftDate, String>, Any>> { it.first.first }.thenBy { it.first.second })
            for ((_, item) in items) {
                when (item) {
                    is Walk -> {
                        val (visited, fresh) = walked.visit(CoverageTracer.samples(item.points), shape)
                        if (fresh.isNotEmpty()) uncovered[item.id] = fresh to (fresh - walked.tiles)
                        walked = visited
                    }
                    is AutoPlaces.PendingOuting -> {
                        val (visited, fresh) = walked.visit(item.samples, shape)
                        walked = if (fresh.isNotEmpty()) {
                            shortCredited.add(item.id to fresh.size)
                            visited.copy(tileCredits = visited.tileCredits.orEmpty() + City.TileCredit(item.id, item.at, fresh))
                        } else {
                            visited
                        }
                    }
                }
            }
        }
        val added = walkActiveWalk(walked, shape).copy(updatedAt = now())
        cities = cities + added
        placesAdded?.invoke(listOf(added.id))
        placesRevision++
        rebuildCountingTiles()
        credit(uncovered, added.id)
        if (shortCredited.isNotEmpty()) {
            val counts = questTileCounts.toMutableMap()
            for ((id, count) in shortCredited) counts[id] = counts[id].orEmpty() + (added.id to count)
            questTileCounts = counts
            historyRevision++
        }
        shapes[added.id] = shape
        // Its dates for the mist come from your walks, even if the walk you're on gave it some.
        lastWalkedPending.add(added.id)
        if (selecting) select(added.id)
        placeStickers()
        tilesRevision++
        saveCities()
        refreshProgressPicks()
        requestSync?.invoke()
        refreshNeighbours()
        fillInLastWalked()
        onChange()
    }

    /**
     * The walks a place is built with: all but the ones the auto-add hasn't finished
     * with yet, the walk that's just ended say, which [add] walks into it afterwards so
     * the tiles they uncover there count for their quests. Older walks only uncover its
     * tiles, as they always have for a place added by hand, rather than changing quests
     * from weeks ago.
     */
    private fun walksToBuildWith(): List<Walk> {
        val due = autoPlaces.due(walks, now()).mapTo(HashSet()) { it.id }
        val earliestPending = autoPlaces.pendingOutings.minOfOrNull { it.at }
        return walks.filter { it.id !in due && (earliestPending == null || it.startedAt < earliestPending) }
    }

    /**
     * Tiles a place that's just been added uncovered on finished walks it wasn't built
     * with ([uncovered]: each walk's new tiles, and those it added to the place's tiles).
     * They're new on those walks, as if it had been one of your places when you walked
     * them, so they count for their quests. A tile a walk already had for this place (it
     * was deleted and added again, say) isn't counted twice.
     */
    private fun credit(uncovered: Map<UUID, Pair<Set<Hex>, Set<Hex>>>, placeId: UUID) {
        val key = placeId.uuidString
        val changed = ArrayList<UUID>()
        walks = walks.map { walk ->
            val (tiles, added) = uncovered[walk.id] ?: return@map walk
            val hexes = walk.newTileHexesByPlace ?: return@map walk
            val had = hexes[key].orEmpty()
            val all = had + tiles
            if (all.size == had.size) return@map walk
            val before = walk.addedTilesByPlace
            val grew = if (added.isEmpty()) before else before.orEmpty() + (key to (before?.get(key).orEmpty() + added))
            val credited = walk.copy(
                newTileHexesByPlace = hexes + (key to all),
                newTilesByPlace = walk.newTilesByPlace.orEmpty() + (key to all.size),
                addedTilesByPlace = grew,
                newTiles = walk.newTiles + all.size - had.size,
            )
            changed.add(walk.id)
            credited
        }
        if (changed.isEmpty()) return
        // Already uploaded, most likely, so they go up again with the new tiles. Marked
        // before the files change, as with steps, so the app stopping between the two can
        // only send them again.
        walksChanged?.invoke(changed)
        for (walk in walks) if (walk.id in changed) store.save(walk)
        // Deduplicated against every other walk the way the next launch's backfill does,
        // so the two always agree.
        val counts = questTileCounts.toMutableMap()
        for ((id, n) in Progression.placeCounts(placeId, walks, cities)) counts[id] = counts[id].orEmpty() + (placeId to n)
        questTileCounts = counts
        historyRevision++
    }

    /**
     * A place added partway through a walk gets the walk so far, as if it had been
     * there all along: its tiles count, and are new on this walk.
     */
    private fun walkActiveWalk(city: City, shape: BoundaryShape): City {
        // A walk that adds itself uncovers everything since it started once it's sure
        // it's a walk, and this place will be among them then.
        val walk = activeWalk ?: return city
        if (autoWalkPending) return city
        val timed = CoverageTracer.timedSamples(walk.points)
        val (visited, fresh) = city.visit(timed.samples, shape)
        val dated = timed.times.lastOrNull()?.let { visited.noteWalked(timed.samples, it, mistDays).city } ?: visited
        if (fresh.isEmpty()) return dated
        freshTiles = freshTiles + (city.id to (freshTiles[city.id].orEmpty() + fresh))
        addedTiles = addedTiles + (city.id to (addedTiles[city.id].orEmpty() + (fresh - city.tiles)))
        activeWalk = walk.copy(newTiles = walk.newTiles + fresh.size)
        return dated
    }

    /** Place search adds to your own places, with your walks so far replayed into it. */
    suspend fun addPlace(place: PlaceResult, status: (String) -> Unit) {
        // Already one of yours, say it added itself: no need to fetch it again.
        val have = place.osmId?.let { osmId -> cities.firstOrNull { it.osmId == osmId } }
        if (have != null) {
            select(have.id)
            return
        }
        val generation = dataGeneration
        val builtFrom = walksToBuildWith()
        val build = buildPlace
        val city = if (build != null) build(place, builtFrom) else CityBuilder.build(place, builtFrom, makePlaceClient?.invoke(), osm, status)
        if (generation != dataGeneration) throw CancellationException("Signed out while adding ${place.name}")
        add(city, builtFrom = builtFrom)
        autoPlaces = autoPlaces.added(place)
        saveAutoPlaces()
    }

    /**
     * Deletes a place on purpose, so sync deletes it from the account too. Its walks
     * are kept. A place that's just missing, say from a file that wouldn't load,
     * is never deleted from the account.
     */
    fun deleteCity(id: UUID) {
        if (cities.none { it.id == id }) return
        placesDeleted?.invoke(listOf(id))
        removeCities(listOf(id))
    }

    /**
     * Places deleted on another of the account's phones: they go from this one too, and
     * none of them add themselves here, even ones this phone never had. The account
     * already knows, so there's nothing to sync. Returns the ones that went.
     */
    fun dropCities(ids: Collection<UUID>, deletedInAccount: Set<UUID>): List<UUID> {
        if (!autoPlaces.deletedInAccount.containsAll(deletedInAccount)) {
            autoPlaces = autoPlaces.copy(deletedInAccount = autoPlaces.deletedInAccount + deletedInAccount)
            saveAutoPlaces()
        }
        val gone = cities.map { it.id }.filter { it in ids }
        if (gone.isEmpty()) return emptyList()
        removeCities(gone, sync = false)
        return gone
    }

    /** All at once, so the stickers are placed again once rather than between each. */
    private fun removeCities(ids: List<UUID>, sync: Boolean = true) {
        askedYours.clear()
        val removing = cities.filter { it.id in ids }
        if (removing.isEmpty()) return
        val removed = removing.mapTo(HashSet()) { it.id }
        // Deleted on purpose, so it doesn't add itself again next time you walk there.
        for (city in removing) autoPlaces = autoPlaces.decline(city)
        saveAutoPlaces()
        // Its tiles on the walk that's open go too, so the walk doesn't count a place that's gone.
        val walk = activeWalk
        if (walk != null && removed.any { it in freshTiles }) {
            activeWalk = walk.copy(newTiles = walk.newTiles - removed.sumOf { freshTiles[it]?.size ?: 0 })
            freshTiles = freshTiles - removed
        }
        addedTiles = addedTiles - removed
        cities = cities.filter { it.id !in removed }
        placesRevision++
        rebuildCountingTiles()
        for (id in removed) shapes.remove(id)
        if (selectedCityId in removed) {
            val next = cities.firstOrNull()?.id
            if (next != null) {
                select(next)
            } else {
                selectedCityId = null
                settings.selectedCity = null
            }
        }
        tilesRevision++
        placeStickers()
        saveCities()
        refreshProgressPicks()
        if (sync) requestSync?.invoke()
        onChange()
    }

    // Neighbours

    /** Suburbs around your places, fetched from OpenStreetMap. */
    var nearby: List<PlaceResult> = emptyList()
        private set
    private var fetchingNearby = false
    private var nearbyRetries = 0
    private var warmedNeighbourIds: List<Long>? = null
    private var warmingNeighbours = false

    /**
     * The box around your places, grown by this many metres each way. When they're
     * spread far apart (a holiday suburb that added itself, say), it's just the ones
     * near the selected place, so the suburbs nearby are looked up for one area at a
     * time rather than for everywhere in between.
     */
    private fun box(metres: Double): Boundary.Bounds? {
        val all = neighbourhoodPlaces().map { it.boundary.bounds }
        if (all.isEmpty()) return null
        val south = all.minOf { it.south }
        val west = all.minOf { it.west }
        val north = all.maxOf { it.north }
        val east = all.maxOf { it.east }
        val dLat = metres / 111_320
        val dLon = dLat / max(0.1, cos((south + north) / 2 * Math.PI / 180))
        return Boundary.Bounds(south - dLat, west - dLon, north + dLat, east + dLon)
    }

    /** Your places close enough together to share one list of neighbours. */
    private fun neighbourhoodPlaces(): List<City> {
        val all = cities.map { it.boundary.bounds }
        if (all.isEmpty()) return cities
        val corner = Coordinate(all.minOf { it.south }, all.minOf { it.west })
        val across = corner.distance(Coordinate(all.maxOf { it.north }, all.maxOf { it.east }))
        val centre = (selectedCity ?: cities.first()).boundary.centre
        if (across <= NEIGHBOURHOOD_SPAN) return cities
        return cities.filter { it.boundary.centre.distance(centre) <= NEIGHBOURHOOD_SPAN / 2 }
    }

    /**
     * Uses the saved list if it still covers your places and is under a month old.
     * Otherwise asks Overpass, which is quick when it's up, and falls back to asking
     * Nominatim point by point when it isn't. Tries again a few times if both fail,
     * and again whenever the app comes back.
     */
    fun refreshNeighbours() {
        val scope = services ?: return
        if (fetchingNearby) return
        val wanted = box(NEIGHBOURHOOD) ?: return
        val fetch = box(NEIGHBOURHOOD * 2) ?: return
        val saved = store.loadNearby()
        if (saved != null && saved.covers(wanted.south, wanted.west, wanted.north, wanted.east) &&
            clock() - saved.fetchedAt.epochSeconds < 30 * 24 * 3600
        ) {
            if (saved.places != nearby) {
                nearby = saved.places
                lastLocation?.let { prepareLoreNear(it.coordinate) }
                onChange()
            }
            warmNeighbours()
            return
        }
        fetchingNearby = true
        val generation = dataGeneration
        val points = samplePoints(wanted)
        scope.launch {
            var found: Pair<List<PlaceResult>, Boundary.Bounds>? = null
            try {
                found = osm.placesNear(fetch.south, fetch.west, fetch.north, fetch.east) to fetch
            } catch (e: CancellationException) {
                fetchingNearby = false
                throw e
            } catch (e: Exception) {
                log.info("Overpass couldn't list suburbs, asking Nominatim instead: $e")
                try {
                    found = osm.placesAt(points) to wanted
                } catch (e: CancellationException) {
                    fetchingNearby = false
                    throw e
                } catch (e: Exception) {
                    log.info("Nominatim couldn't list suburbs either: $e")
                }
            }
            fetchingNearby = false
            if (generation != dataGeneration) return@launch
            if (found == null) {
                if (nearbyRetries < 3) {
                    nearbyRetries++
                    delay(90_000)
                    refreshNeighbours()
                }
                return@launch
            }
            nearbyRetries = 0
            val (places, box) = found
            nearby = places
            warmNeighbours()
            store.saveNearby(NearbyPlaces(box.south, box.west, box.north, box.east, now(), places))
            // The suburbs next to you may be in it now.
            lastLocation?.let { prepareLoreNear(it.coordinate) }
            onChange()
        }
    }

    private var refreshingStreets = false

    /**
     * Places built before the current WalkableRule (busy roads used to count) get
     * their street tiles worked out again, once each, quietly in the background
     * (refreshStreets in AppModel.swift). Visited tiles, credits, stickers and secrets
     * are kept; only which tiles count, and so the clouds and %, change. Waits for a
     * server that has the new streets. Walks carry on recording meanwhile: only the
     * tile sets are swapped at the end.
     */
    fun refreshStreets() {
        val scope = services ?: return
        scope.launch { updateStreets() }
    }

    suspend fun updateStreets() {
        val makeClient = makePlaceClient ?: return
        if (refreshingStreets || cities.none { (it.streetsVersion ?: 0) < WalkableRule.VERSION }) return
        refreshingStreets = true
        try {
            val generation = dataGeneration
            val client = makeClient() ?: return
            for (id in cities.filter { (it.streetsVersion ?: 0) < WalkableRule.VERSION }.map { it.id }) {
                if (generation != dataGeneration) return
                val city = cities.firstOrNull { it.id == id } ?: continue
                val ways: List<OSMWay>
                val version: Int
                try {
                    val osmId = city.osmId
                    if (osmId != null) {
                        val cached = PlaceData.fetch(osmId, client)
                        // An older server's streets aren't filtered yet. Try again another time.
                        version = cached.streetsVersion ?: return
                        ways = cached.ways
                    } else {
                        val b = city.boundary.bounds
                        ways = osm.walkableWays(b.south, b.west, b.north, b.east)
                        version = WalkableRule.VERSION
                    }
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    log.info("Couldn't update the streets for ${city.name}: $e")
                    continue
                }
                val (tiles, roads) = withContext(Dispatchers.Default) {
                    val inside = City.hexes(BoundaryShape(city.boundary, HexGrid.projection), HexGrid)
                    CityBuilder.streetTiles(ways, inside) to CityBuilder.roadLines(ways)
                }
                if (generation != dataGeneration) return
                val i = cities.indexOfFirst { it.id == id }
                if (i < 0 || (cities[i].streetsVersion ?: 0) >= version) continue
                cities = cities.toMutableList().also {
                    it[i] = it[i].replacingStreetTiles(tiles, roads, version).copy(updatedAt = now())
                }
                // Streets now anyway, so they stay in the saved place whatever the open walk does.
                addedTiles[id]?.let { addedTiles = addedTiles + (id to (it - tiles)) }
                placesRevision++
                tilesRevision++
                rebuildCountingTiles()
                // The open walk's file too, so a relaunch doesn't claim the street tiles back.
                saveNow()
                requestSync?.invoke()
                onChange()
            }
        } finally {
            refreshingStreets = false
        }
    }

    /**
     * Asks the server to get the suburbs next door ready, so adding one is quick.
     * One warm per list. Failed or offline attempts retry on the next refresh, and
     * signing in can warm a list loaded before then.
     */
    private fun warmNeighbours() {
        val scope = services ?: return
        val makeClient = makePlaceClient ?: return
        val ids = nearby.mapNotNull { it.osmId }.distinct().sorted()
        if (ids.isEmpty() || ids == warmedNeighbourIds || warmingNeighbours) return
        warmingNeighbours = true
        scope.launch {
            try {
                val client = makeClient() ?: return@launch
                // Keep each request bounded for larger neighbourhoods.
                for (chunk in ids.chunked(100)) {
                    client.action("places:warm", buildJsonObject { put("osmIds", JsonArray(chunk.map(::JsonPrimitive))) })
                }
                warmedNeighbourIds = ids
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                log.info("Couldn't warm nearby streets: $e")
            } finally {
                warmingNeighbours = false
            }
            // A newer list may have arrived while this request was running.
            if (warmedNeighbourIds != null && ids != nearby.mapNotNull { it.osmId }.distinct().sorted()) warmNeighbours()
        }
    }

    /**
     * Points about 2.5 km apart across the box, leaving out the ones inside places
     * you've already got, for asking Nominatim which suburb each is in.
     */
    private fun samplePoints(box: Boundary.Bounds): List<Coordinate> {
        val step = 2500.0 / 111_320
        val lonStep = step / max(0.1, cos((box.south + box.north) / 2 * Math.PI / 180))
        val points = ArrayList<Coordinate>()
        var lat = box.south + step / 2
        while (lat < box.north) {
            var lon = box.west + lonStep / 2
            while (lon < box.east) {
                val point = Coordinate(lat, lon)
                if (cities.none { shape(it).contains(it.grid.projection.project(point)) }) points.add(point)
                lon += lonStep
            }
            lat += step
        }
        return points
    }

    // Places that add themselves

    /**
     * Whether the map's on screen. Only a fix while it is can add where you are: one in
     * the background could be from a car.
     */
    var inForeground = false
        private set
    /**
     * Set when the map comes on screen, so the next good fix is checked for a suburb to
     * add, and cleared when it goes. Never when the process starts in the background
     * for always-on: only walks add places then.
     */
    var checkSpotOnNextFix = false
    /** Where you were when the app opened, until it's been checked. */
    private var spotToCheck: AutoPlaces.Spot? = null
    /**
     * Every place in the account has come down since the app opened or you signed in,
     * so a suburb that adds itself can't be a second copy of one the account has.
     */
    var accountPulled = false
        private set
    private var autoAdding = false
    private var autoAddAgain = false
    private var autoAddJob: Job? = null
    /** While your first place is being found and built, for the place chip. */
    var findingFirstPlace = false
        private set
    /** A place that's just added itself while you had others, for a note on the map. */
    var addedPlaceNotice: AddedPlace? = null
        private set

    data class AddedPlace(val id: UUID, val name: String)

    /** Tests stand in for OpenStreetMap and the street download (for adding by hand too). */
    var lookUpSuburb: (suspend (Coordinate) -> AutoPlaces.Lookup)? = null
    var buildPlace: (suspend (PlaceResult, List<Walk>) -> City)? = null

    /**
     * Until your first tile clears, the map says to go for a walk. Tiles only ever get
     * uncovered, so once one has this never shows again.
     */
    val showWalkHint: Boolean get() = cities.isNotEmpty() && cities.none { it.visited.isNotEmpty() }

    /** The note's been seen or tapped. */
    fun dismissAddedPlaceNotice() {
        if (addedPlaceNotice == null) return
        addedPlaceNotice = null
        onChange()
    }

    /**
     * The map's come on screen, or gone from it. Coming back looks again at where you
     * are; going clears that, so a fix from later (in a car, say) can't count.
     */
    fun foreground(active: Boolean) {
        inForeground = active
        checkSpotOnNextFix = active
        if (!active) spotToCheck = null
        if (active) askForPendingSteps()
    }

    /**
     * The first good fix after the map comes on screen. If it's not in one of your
     * places, or near one, its suburb adds itself. Fixes moving faster than a walk, or
     * that the motion chip says are on wheels, are passed over for the next.
     */
    fun noteWhereYouAre(fix: TrackPoint) {
        if (!checkSpotOnNextFix || !inForeground || clock() - fix.time > 60) return
        if (fix.accuracy < 0 || fix.accuracy > AutoPlaces.SPOT_ACCURACY) return
        if (fix.wheels == true || motion.onWheels || (fix.speed ?: 0.0) > CoverageTracer.MAX_SPEED) return
        checkSpotOnNextFix = false
        spotToCheck = AutoPlaces.Spot(fix.coordinate, fix.accuracy)
        addPlacesYouveBeen()
    }

    /** Sync has pulled every place in the account, so a suburb that adds itself now won't be one the account already had. */
    /**
     * Step counts the account has for walks here without one: the phone that recorded them
     * got the count after this phone had downloaded the walk. The walk's copy in the account
     * already has them, so nothing goes up again.
     */
    fun fillInSteps(counts: Map<UUID, Int>) {
        if (counts.isEmpty()) return
        var changed = false
        walks = walks.map { walk ->
            val count = counts[walk.id]
            if (walk.steps != null || walk.stepsPending == true || count == null) walk
            else walk.copy(steps = count).also { store.save(it); changed = true }
        }
        if (changed) {
            historyRevision++
            onChange()
        }
    }

    fun pulledAccount() {
        accountPulled = true
        addPlacesYouveBeen()
    }

    /**
     * Adds the suburbs you've been in that aren't one of your places yet: where you
     * were when the app opened, and wherever walks since the last check went on foot.
     * Called when the app opens, when a walk ends and after each sync, never from
     * moving the map about. One run at a time, and one lookup at a time within it.
     */
    fun addPlacesYouveBeen() {
        val scope = services ?: return
        if (!accountPulled) return
        if (autoAdding) {
            autoAddAgain = true
            return
        }
        autoAdding = true
        autoAddAgain = false
        val generation = dataGeneration
        autoAddJob = scope.launch {
            try {
                addPlacesYouveBeen(generation)
            } finally {
                // Signing out resets all this itself.
                if (generation == dataGeneration) {
                    autoAdding = false
                    findingFirstPlace = false
                    onChange()
                    if (autoAddAgain) addPlacesYouveBeen()
                }
            }
        }
    }

    /** Waits for any run of [addPlacesYouveBeen], for tests. */
    suspend fun waitForPlacesYouveBeen() {
        while (autoAdding) autoAddJob?.join() ?: return
    }

    /**
     * Checks whether an active walk has stepped outside your saved places, so a new
     * suburb auto-adds while you're still walking in it rather than waiting for the walk to end.
     */
    private fun checkPlacesWhileWalking(coordinate: Coordinate) {
        if (activeWalk == null || autoWalkPending || !accountPulled || services == null) return
        val p = HexGrid.projection.project(coordinate)
        if (cities.any { shape(it).contains(p) }) return
        if (autoPlaces.missed(coordinate, now())) return
        // `addPlacesYouveBeen()` coalesces concurrent calls into a single `autoAddAgain` flag,
        // so calling it on every accepted step (~8 m+) never spams and never drops a qualifying step.
        addPlacesYouveBeen()
    }

    private suspend fun addPlacesYouveBeen(generation: Int) {
        val due = autoPlaces.due(walks, now())
        val pendingShort = autoPlaces.pendingOutings
        val activePoints = activeWalk?.takeIf { it.stage != WalkStage.Tentative && it.points.isNotEmpty() }?.points
        val tracks = withContext(Dispatchers.Default) {
            due.map { CoverageTracer.samples(it.points) } +
                pendingShort.map { it.samples } +
                (activePoints?.let { listOf(CoverageTracer.samples(it)) } ?: emptyList())
        }
        var lookups = 0
        // Exact spots asked about this run (plus any that resolved to your own places earlier
        // this session), so fuzzy saved borders don't repeatedly consume the lookup budget and
        // a different coordinate on the neighbor's side of a straddling hex still gets queried.
        val askedSpots = HashSet(askedYours)
        // Every round adds a place, asks about a spot or stops, so this is only a backstop.
        repeat(100) {
            if (generation != dataGeneration) return
            val auto = autoPlaces
            val here = spotToCheck
            val known = nearby
            val skipSpots = HashSet(askedSpots)
            val places = cities.map(::shape)
            val isYours = isYours(cities)
            val now = now()
            val next = withContext(Dispatchers.Default) { auto.next(here, tracks, places, known, isYours, emptySet(), now, skipSpots) }
            if (generation != dataGeneration) return
            when (next) {
                AutoPlaces.Next.Nothing -> {
                    if (spotToCheck == here) spotToCheck = null
                    autoPlaces = autoPlaces.checked(due).clearPendingOutings(pendingShort.mapTo(HashSet()) { it.id })
                    saveAutoPlaces()
                    return
                }
                AutoPlaces.Next.Later -> return
                is AutoPlaces.Next.Add -> {
                    finding(cities.isEmpty())
                    // Whether it's added or its streets wouldn't download (and it waits its
                    // turn), round again for the rest.
                    autoAdd(next.place, generation)
                }
                is AutoPlaces.Next.LookUp -> {
                    if (lookups >= AutoPlaces.LOOKUPS_PER_RUN) return
                    lookups++
                    askedSpots.add(next.point)
                    finding(cities.isEmpty())
                    val found = try {
                        val look = lookUpSuburb
                        if (look != null) look(next.point) else osm.suburb(next.point)
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        if (generation != dataGeneration) return
                        log.info("Couldn't find the suburb at a spot, trying again later: $e")
                        autoPlaces = autoPlaces.lookUpFailed(now())
                        saveAutoPlaces()
                        return
                    }
                    if (generation != dataGeneration) return
                    val owns = isYours(cities)
                    if (found.place != null && AutoPlaces.isSuburbSized(found.place) && owns(found.place)) {
                        if (askedYours.size >= 500) askedYours.clear()
                        askedYours.add(next.point)
                    }
                    autoPlaces = autoPlaces.looked(next.point, found, owns, now())
                    saveAutoPlaces()
                }
            }
        }
    }

    private fun finding(first: Boolean) {
        if (findingFirstPlace == first) return
        findingFirstPlace = first
        onChange()
    }

    /**
     * Builds and adds a suburb that's added itself. Your first place is selected and
     * the map flies there. Otherwise it's only selected if you're standing in it, and
     * a note on the map says it's been added. If its streets won't download, it waits
     * longer each time before it's tried again.
     */
    private suspend fun autoAdd(place: PlaceResult, generation: Int) {
        val builtFrom = walksToBuildWith()
        val city = try {
            val build = buildPlace
            if (build != null) build(place, builtFrom) else CityBuilder.build(place, builtFrom, makePlaceClient?.invoke(), osm) {}
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            if (generation != dataGeneration) return
            log.info("Couldn't add ${place.name} by itself, trying again later: $e")
            autoPlaces = autoPlaces.failedToBuild(place, now())
            saveAutoPlaces()
            return
        }
        if (generation != dataGeneration) return
        // Deleted while this one was downloading: it stays in `found`, so its spots
        // aren't asked about again, and isn't added.
        if (autoPlaces.isDeclined(place)) return
        autoPlaces = autoPlaces.added(place)
        saveAutoPlaces()
        // Added by hand, or pulled from the account, while this one was downloading.
        if (isYours(place)) return
        val first = cities.isEmpty()
        add(city, selecting = first, builtFrom = builtFrom)
        if (!first) {
            val liveSpot = if (activeWalk != null && !autoWalkPending) lastLocation?.coordinate ?: activePath.lastOrNull() else null
            val spot = liveSpot ?: spotToCheck?.point
            if (spot != null && shape(city).contains(city.grid.projection.project(spot))) {
                selectedCityId = city.id
                settings.selectedCity = city.id.uuidString
            }
            addedPlaceNotice = AddedPlace(city.id, city.name)
            onChange()
        }
    }

    /** One of your places already: the same OSM boundary, or for places saved before those were kept, the same name. */
    private fun isYours(place: PlaceResult): Boolean = isYours(cities)(place)

    private fun saveAutoPlaces() {
        autoPlaces = autoPlaces.tidied(now())
        store.saveAutoPlaces(autoPlaces)
    }

    // Progression

    /** Shells, XP and this week's quests, worked out again only when something they depend on changes. */
    val progression: Progression.State
        get() {
            val now = now()
            val day = Progression.localDate(now, Progression.zone)
            val historyKey = "$historyRevision-$placesRevision-$secretsRevision-$day"
            val key = "$tilesRevision-$historyKey"
            cachedProgression?.let { (k, state) -> if (k == key) return state }
            var inputs = Progression.Inputs(
                cities = cities, walks = walks, foundSecrets = foundStickers, now = now,
                newTilesByWalk = questTileCounts, countingTilesByPlace = countingTilesByPlace,
                unrecordedTilesByPlace = if (activeWalk == null) emptyMap() else freshTiles.mapValues { it.value.size },
            )
            if (cachedHistoricalRewards?.first != historyKey) {
                progressionHistoryBuilds++
                cachedHistoricalRewards = historyKey to Progression.historicalRewards(inputs)
            }
            inputs = inputs.copy(historicalRewards = cachedHistoricalRewards?.second)
            val state = Progression.state(inputs)
            cachedProgression = key to state
            return state
        }

    val earnedBreakdown: Progression.Earned get() = progression.earned
    val balance: Int get() = ledger.balance(progression.earned.total)
    val xp: Int get() = progression.xp
    val level: Int get() = progression.level
    val nextLevelXP: Int get() = progression.nextLevelXP
    val xpToNextLevel: Int get() = nextLevelXP - xp
    /** Levels reached whose reward hasn't been chosen yet. */
    val pendingPicks: List<Int> get() = if (historyReady && !batchingProgress) Progression.pendingLevels(xp, ledger) else emptyList()
    val weeklyQuests: List<Progression.Quest> get() = progression.quests
    val owned: Set<String> get() = ledger.owned
    val equipped: Ledger.Equipped get() = ledger.resolvedEquipment
    val spyglasses: Int get() = ledger.spyglassesLeft

    /** Read again on a timer while the map's showing, so the ring goes when it expires. */
    val activeSpyglassRing: Progression.Ring?
        get() {
            val city = selectedCity ?: return null
            return Progression.activeRing(city, ledger, foundStickers, now())
        }

    fun picks(level: Int): List<String> = ledger.picks(level)

    /**
     * False means unknown item, already owned, or too few shells. Concurrent offline
     * spending is kept on merge; the resulting debt blocks purchases.
     */
    fun buy(itemId: String): Boolean {
        val item = Progression.item(itemId) ?: return false
        if (!historyReady || item.isFree || (item.group != null && itemId in owned) || balance < item.price) return false
        // Include levels reached since the last refresh before ownership changes.
        ledger = ledger.preparedPicks(xp)
        ledger = ledger.copy(purchases = ledger.purchases + Ledger.Purchase(item = itemId, cost = item.price, at = clock()))
        item.group?.let { setEquipped(itemId, it) }
        saveProgress()
        return true
    }

    fun equip(itemId: String): Boolean {
        val group = Progression.item(itemId)?.group ?: return false
        if (itemId !in owned) return false
        setEquipped(itemId, group)
        saveProgress()
        return true
    }

    fun claim(level: Int, choice: String): Boolean {
        if (level !in pendingPicks || choice !in picks(level)) return false
        // A frozen offer may have been bought in the meantime. Give the bag instead of
        // taking a level pick for something already owned.
        val reward = if (choice in owned) Progression.SHELL_BAG else choice
        ledger = ledger.copy(claims = ledger.claims + Ledger.Claim(level, reward))
        Progression.item(reward)?.group?.let { setEquipped(reward, it) }
        saveProgress()
        return true
    }

    fun useSpyglass(): Boolean {
        val city = selectedCity ?: return false
        if (spyglasses <= 0 || activeSpyglassRing != null) return false
        val use = Progression.spyglass(city, lastLocation?.coordinate, foundStickers, now()) ?: return false
        ledger = ledger.copy(spyglasses = ledger.spyglasses + use)
        saveProgress()
        return true
    }

    private fun setEquipped(itemId: String, group: Progression.Group) {
        val equipped = ledger.equipped.with(group, itemId)
        ledger = ledger.copy(equipped = equipped.copy(updatedAt = max(clock(), Math.nextUp(equipped.updatedAt))))
    }

    private fun refreshProgressPicks() {
        if (!historyReady || batchingProgress) return
        val old = ledger
        ledger = ledger.preparedPicks(xp)
        if (ledger != old) saveProgress()
    }

    private fun saveProgress() {
        if (historyReady && !batchingProgress) ledger = ledger.preparedPicks(xp)
        store.saveProgress(ledger)
        requestSync?.invoke()
        onChange()
    }

    // Sync

    /**
     * Takes in a batch from the account (addRemote in AppModel.swift): the ledger,
     * secrets, places and walks. Places merge with the ones here; walks this phone
     * hasn't got are added, then every place they touch has its coverage replayed
     * on a worker thread.
     */
    /** Takes tiles out of the open walk's new ones, because a finished walk has them. */
    private fun disown(hexes: Set<Hex>, placeId: UUID) {
        if (activeWalk == null) return
        val fresh = freshTiles[placeId] ?: return
        if (fresh.none { it in hexes }) return
        freshTiles = freshTiles + (placeId to (fresh - hexes))
        addedTiles[placeId]?.let { addedTiles = addedTiles + (placeId to (it - hexes)) }
    }

    /**
     * [isDeleted]: places deleted on this phone, which a copy downloaded before you deleted
     * it mustn't bring back. Asked after waiting for history, so a place deleted while
     * this waited stays deleted too.
     */
    suspend fun addRemote(
        remoteCities: List<City>, remoteWalks: List<Walk>, progress: Ledger?, secrets: Map<String, SwiftDate>,
        isDeleted: (UUID) -> Boolean = { false },
    ) {
        val generation = dataGeneration
        waitForHistory()
        if (generation != dataGeneration) return
        // Merge ownership before preparing any level menu, and refresh once at the end.
        batchingProgress = true
        try {
            addRemoteBatch(generation, remoteCities.filterNot { isDeleted(it.id) }, remoteWalks, progress, secrets)
        } finally {
            batchingProgress = false
            if (generation == dataGeneration) {
                refreshProgressPicks()
                onChange()
            }
        }
    }

    private suspend fun addRemoteBatch(generation: Int, remoteCities: List<City>, remoteWalks: List<Walk>, progress: Ledger?, secrets: Map<String, SwiftDate>) {
        progress?.let(::addRemoteProgress)
        addRemoteSecrets(secrets)
        val changedCities = HashSet<UUID>()
        val merged = cities.toMutableList()
        for (remote in remoteCities) {
            changedCities.add(remote.id)
            val i = merged.indexOfFirst { it.id == remote.id }
            if (i >= 0) {
                val city = merged[i]
                // Tiles already walked on another phone aren't the open walk's to claim.
                disown(remote.visited, remote.id)
                addedTiles[remote.id]?.let { addedTiles = addedTiles + (remote.id to (it - remote.tiles)) }
                val (streets, hadMore) = city.merged(remote)
                merged[i] = streets.copy(updatedAt = if (hadMore) now() else maxOf(city.lastChanged, remote.lastChanged))
            } else {
                merged.add(remote)
                if (remote.lastWalked == null) lastWalkedPending.add(remote.id)
            }
            shapes.remove(remote.id)
        }
        cities = merged
        if (selectedCityId == null) cities.firstOrNull { it.id in changedCities }?.let { select(it.id) }

        val have = walks.mapTo(HashSet()) { it.id }
        // Steps still to come are the other phone's to ask for, not this one's.
        val missing = remoteWalks.filter { it.endedAt != null && it.id != activeWalk?.id && it.id !in have }
            .map { it.copy(stepsPending = null, stage = WalkStage.Done) }
        walks = (walks + missing).sortedBy { it.startedAt }
        for (walk in missing) store.save(walk)
        if (changedCities.isEmpty() && missing.isEmpty()) return
        placesRevision++
        tilesRevision++
        rebuildCountingTiles()
        onChange()

        val snapshotCities = committedCities
        val snapshotWalks = walks
        val snapshotPending = autoPlaces.pendingOutings
        val newIds = missing.mapTo(HashSet()) { it.id }
        val restored = withContext(Dispatchers.Default) {
            val out = snapshotCities.toMutableList()
            val shapes = out.map { it.shape() }
            val walkedBy = HashMap<UUID, MutableList<Walk>>()
            val outingWalked = HashMap<UUID, HashMap<Hex, Int>>()
            // Replay kept walks and pending short outings chronologically so synced places
            // receive uncredited short outings before discovery clears them.
            val items = ArrayList<Pair<Pair<SwiftDate, String>, Any>>(snapshotWalks.size + snapshotPending.size)
            for (walk in snapshotWalks) items.add((walk.startedAt to walk.id.uuidString) to walk)
            for (outing in snapshotPending) items.add((outing.at to outing.id.uuidString) to outing)
            items.sortWith(compareBy<Pair<Pair<SwiftDate, String>, Any>> { it.first.first }.thenBy { it.first.second })
            for ((_, item) in items) {
                when (item) {
                    is Walk -> {
                        val targets = out.indices.filter { out[it].id in changedCities || item.id in newIds }
                        if (targets.isEmpty()) continue
                        val samples = CoverageTracer.samples(item.points)
                        for (i in targets) {
                            out[i] = out[i].visit(samples, shapes[i]).first
                            walkedBy.getOrPut(out[i].id) { ArrayList() }.add(item)
                        }
                    }
                    is AutoPlaces.PendingOuting -> {
                        val targets = out.indices.filter { out[it].id in changedCities }
                        if (targets.isEmpty()) continue
                        val minute = Mist.minute(item.at.epochSeconds)
                        for (i in targets) {
                            if (out[i].tileCredits.orEmpty().any { it.id == item.id }) continue
                            val (visited, fresh) = out[i].visit(item.samples, shapes[i])
                            out[i] = if (fresh.isNotEmpty()) {
                                val dates = outingWalked.getOrPut(out[i].id) { HashMap() }
                                for (hex in fresh) dates[hex] = max(dates[hex] ?: Int.MIN_VALUE, minute)
                                visited.copy(tileCredits = visited.tileCredits.orEmpty() + City.TileCredit(item.id, item.at, fresh))
                            } else {
                                visited
                            }
                        }
                    }
                }
            }
            // When the walks just pulled (from a phone that doesn't keep dates yet, say)
            // last crossed each tile, for the mist — including synced short-outing credits.
            val lastWalked = HashMap<UUID, Map<Hex, Int>>()
            for (city in out) {
                val merged = HashMap<Hex, Int>()
                walkedBy[city.id]?.let { walks -> Mist.lastWalked(listOf(city), walks)[city.id]?.let(merged::putAll) }
                outingWalked[city.id]?.forEach { (hex, minute) -> merged[hex] = max(merged[hex] ?: Int.MIN_VALUE, minute) }
                if (merged.isNotEmpty()) lastWalked[city.id] = merged
            }
            Triple(out, Progression.backfill(snapshotWalks, out), lastWalked)
        }
        if (generation != dataGeneration) return
        // Location fixes can arrive while the worker runs. Union its result so no
        // live coverage is overwritten by the snapshot it started with.
        var creditedSyncedCity = false
        cities = cities.map { city ->
            val again = restored.first.firstOrNull { it.id == city.id } ?: return@map city
            // Walks pulled from another phone own these now, earlier or not.
            disown(again.visited, city.id)
            val beforeCredits = city.tileCredits.orEmpty().size
            val credited = city.mergeTileCredits(again)
            val gotNewCredit = credited.tileCredits.orEmpty().size > beforeCredits
            if (gotNewCredit) creditedSyncedCity = true
            // Only the visited ones: the rest of its tiles are the snapshot's, which a
            // street update since then may have changed.
            val walked = restored.third[city.id]?.takeIf { it.isNotEmpty() }
            credited.copy(
                visited = credited.visited + again.visited,
                tiles = credited.tiles + again.visited,
                updatedAt = if (gotNewCredit) now() else credited.updatedAt,
            ).mergingLastWalked(walked)
        }
        installBackfill(restored.second)
        historyRevision++
        placesRevision++
        tilesRevision++
        rebuildCountingTiles()
        placeStickers()
        for (city in cities) unlockStickers(city, city.visited, notify = false, popUp = false)
        // The open walk's file too, so a relaunch doesn't claim what it gave up.
        saveNow()
        if (creditedSyncedCity) requestSync?.invoke()
        refreshNeighbours()
        fillInLastWalked()
    }

    /**
     * Another phone's ledger, merged so both converge. The server accepted its first
     * claim for a level, so its copy goes first and two offline choices settle on one.
     */
    fun addRemoteProgress(remote: Ledger) {
        val merged = remote.merged(ledger)
        if (merged == ledger) return
        ledger = merged
        if (historyReady && !batchingProgress) ledger = ledger.preparedPicks(xp)
        store.saveProgress(ledger)
        requestSync?.invoke()
    }

    /**
     * A genuine discovery beats the explored-coverage sentinel; otherwise the
     * earliest discovery wins, matching the server's secret merge.
     */
    fun addRemoteSecrets(remote: Map<String, SwiftDate>) {
        val found = foundStickers.toMutableMap()
        var changed = false
        for ((id, date) in remote) {
            val mine = found[id]
            if (mine == null || date < mine) {
                found[id] = date
                changed = true
            }
        }
        if (changed) {
            foundStickers = found
            store.saveStickers(foundStickers)
            refreshProgressPicks()
        }
    }

    /** Forgets everything on this phone, for signing out. It's all in the account. */
    fun wipeLocalData() {
        dataGeneration++
        // Before always on goes off, so turning it off doesn't close a walk into the next
        // account's files, and no retry writes this account's walks back.
        activeWalk = null
        uncommitted.clear()
        askingSteps.clear()
        alwaysOn = false
        settings.setupDone = false
        activePath = emptyList()
        freshTiles = emptyMap()
        addedTiles = emptyMap()
        tracer = CoverageTracer()
        cities = emptyList()
        walks = emptyList()
        shapes.clear()
        foundStickers = emptyMap()
        stickerQueue = emptyList()
        secretsAlreadyWalked = 0
        recap = null
        recapRequest++
        ledger = Ledger()
        cachedProgression = null
        cachedHistoricalRewards = null
        questTileCounts = emptyMap()
        countingTilesByPlace = emptyMap()
        lastWalkedPending.clear()
        afterHistory.clear()
        // Nothing's left to work out, and a backfill still running for the last account's
        // walks won't install (its generation has gone), so what waits for history (sync's
        // addRemote) goes on now rather than for ever. The iPhone's wipe does the same.
        historyReady = true
        historyDone.complete(Unit)
        historyRevision++
        nearby = emptyList()
        warmedNeighbourIds = null
        nearbyRetries = 0
        lorePrep = LorePrep()
        lorePrepSpot = null
        selectedCityId = null
        settings.selectedCity = null
        placeYouOnNextFix = true
        autoPlaces = AutoPlaces(walksSince = now())
        spotToCheck = null
        // Ready for whoever signs in next, if you're looking. Not when a sync in the
        // background has found someone else signed in: that fix could be from anywhere.
        checkSpotOnNextFix = inForeground
        accountPulled = false
        autoAdding = false
        autoAddAgain = false
        askedYours.clear()
        findingFirstPlace = false
        addedPlaceNotice = null
        serverLore = ServerLore()
        loreNotice = null
        loreAgain.clear()
        LoreLibrary.useServer(serverLore, store.serverStickers)
        tilesRevision++
        store.wipe()
        onChange()
    }

    // Mist

    /**
     * Works out when each tile was last walked from the saved walks, once for each
     * place saved before that was kept (or added since), in the background
     * ([historyScope]; straight away in tests). Walks carry on recording meanwhile:
     * the dates are merged in, the later one winning.
     */
    private fun fillInLastWalked() {
        for (city in cities) if (city.lastWalked == null) lastWalkedPending.add(city.id)
        lastWalkedPending.retainAll(cities.mapTo(HashSet()) { it.id })
        if (fillingLastWalked || lastWalkedPending.isEmpty()) return
        fillingLastWalked = true
        val ids = HashSet(lastWalkedPending)
        val generation = dataGeneration
        val places = cities.filter { it.id in ids }
        val routes = walks
        fun install(found: Map<UUID, Map<Hex, Int>>) {
            fillingLastWalked = false
            if (generation != dataGeneration) return
            cities = cities.map { city -> found[city.id]?.let { city.mergingLastWalked(it) } ?: city }
            lastWalkedPending.removeAll(ids)
            if (found.values.any { it.isNotEmpty() }) tilesRevision++
            // Not marked as changed: the other phone works out the same from the same
            // walks, and it goes up with the place's next change.
            saveCities()
            fillInLastWalked()
            onChange()
        }
        val scope = historyScope
        if (scope == null) {
            install(Mist.lastWalked(places, routes))
        } else {
            scope.launch { install(withContext(Dispatchers.Default) { Mist.lastWalked(places, routes) }) }
        }
    }

    private fun shape(city: City): BoundaryShape = shapes.getOrPut(city.id) { city.shape() }

    private fun now() = SwiftDate.epoch(clock())

    companion object {
        /**
         * Shorter than this and it wasn't really a walk: pottering round the house, or
         * GPS drift. Any tiles it uncovered stay uncovered.
         */
        const val MINIMUM_AUTO_WALK = 300.0

        /** Seconds the tracer's last spot can be old and still start a new always-on walk. */
        const val FRESH_START = 120.0

        /**
         * An always-on walk only counts once you've got this far (metres, as the crow
         * flies) from where it started. GPS indoors can wander tens of metres back and
         * forth, which adds up as distance but never carries you this far away.
         */
        const val AUTO_WALK_CONFIRM_DISTANCE = 150.0

        /**
         * How far around your places to look for suburbs, in metres, for adding themselves
         * as you walk in. Twice this is fetched and kept, so walking on into the next
         * suburb over doesn't mean fetching again.
         */
        const val NEIGHBOURHOOD = 5000.0

        /** Metres corner to corner. Places spread wider than this get neighbours only around the selected one. */
        const val NEIGHBOURHOOD_SPAN = 60_000.0

        /** The suburbs round you are looked at again once you've moved this many metres... */
        const val LORE_PREP_MOVE = 100.0
        /** ...or this many seconds have passed. */
        const val LORE_PREP_CHECK = 300.0

        private val log: Logger = Logger.getLogger("walkies.places")

        /** [isYours] for these places, to take off the main thread. */
        private fun isYours(cities: List<City>): (PlaceResult) -> Boolean {
            val mine = cities.map { it.osmId to it.name }
            return { place ->
                mine.any { (osmId, name) ->
                    if (place.osmId != null && osmId != null) place.osmId == osmId else name.equals(place.name, ignoreCase = true)
                }
            }
        }

        /** Far enough from where it started, and long enough, to be a walk. */
        fun countsAsAutoWalk(points: List<TrackPoint>): Boolean =
            displacement(points) >= AUTO_WALK_CONFIRM_DISTANCE && CoverageTracer.distance(points) >= MINIMUM_AUTO_WALK

        /** How far the furthest point gets from the first, in metres. */
        fun displacement(points: List<TrackPoint>): Double {
            val first = points.firstOrNull()?.coordinate ?: return 0.0
            return points.maxOf { first.distance(it.coordinate) }
        }

        private fun countsByPlace(tiles: Map<UUID, Set<Hex>>) = tiles.entries.associate { it.key.uuidString to it.value.size }
        private fun hexesByPlace(tiles: Map<UUID, Set<Hex>>) = tiles.entries.associate { it.key.uuidString to it.value }

        private fun byPlaceId(map: Map<String, Set<Hex>>?): Map<UUID, Set<Hex>> {
            val out = LinkedHashMap<UUID, Set<Hex>>()
            for ((key, hexes) in map.orEmpty()) {
                val id = runCatching { UUID.fromString(key) }.getOrNull() ?: continue
                out[id] = out[id].orEmpty() + hexes
            }
            return out
        }
    }
}
