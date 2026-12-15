package com.mikecann.walkies

import android.app.Application
import com.mikecann.walkies.model.WhatsNewPrompt
import com.mikecann.walkies.model.WhatsNewRules
import com.mikecann.walkies.model.WhatsNewStore
import android.content.Context
import android.os.Handler
import android.os.Looper
import com.mikecann.walkies.auth.Account
import com.mikecann.walkies.auth.GoogleSignIn
import com.mikecann.walkies.auth.KeystoreVault
import com.mikecann.walkies.convex.Backend
import com.mikecann.walkies.grid.Coordinate
import com.mikecann.walkies.location.ActivityMotion
import com.mikecann.walkies.location.ActivityTransitions
import com.mikecann.walkies.location.AlwaysOnTracking
import com.mikecann.walkies.location.AndroidGeofence
import com.mikecann.walkies.location.LocationTracker
import com.mikecann.walkies.location.MotionActivity
import com.mikecann.walkies.location.Permissions
import com.mikecann.walkies.location.TrackingService
import com.mikecann.walkies.location.WalkState
import com.mikecann.walkies.location.StepCounter
import com.mikecann.walkies.lore.LoreLibrary
import com.mikecann.walkies.lore.SecretNotifier
import com.mikecann.walkies.store.Store
import com.mikecann.walkies.sync.SyncEngine
import com.mikecann.walkies.sync.SyncPrefs
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.launch
import java.io.File

/**
 * Owns the model, the store and the GPS for the whole process, so the always-on
 * service can record walks with no activity on screen. A boot, a fence exit or an
 * activity transition starts the process, and [onCreate] picks everything back up,
 * including a walk that was going when the process was killed. It also owns the
 * account and sync (WalkiesApp.swift's AppDelegate).
 */
class WalkiesApplication : Application() {
    lateinit var model: AppModel
        private set
    lateinit var tracker: LocationTracker
        private set
    lateinit var prefs: Prefs
        private set
    /** The What's new tour, and when it comes up. */
    lateinit var whatsNew: WhatsNewPrompt
        private set
    lateinit var account: Account
        private set
    lateinit var sync: SyncEngine
        private set
    lateinit var googleSignIn: GoogleSignIn
        private set
    /** Main-thread work that outlives any one screen: sync, sign-in, adding places. */
    val scope = MainScope()
    lateinit var steps: StepCounter
        private set
    private lateinit var motion: ActivityMotion
    private lateinit var tracking: AlwaysOnTracking
    private lateinit var transitions: ActivityTransitions

    /** Whether the activity is visible; also controls steps and notifications. */
    var onScreen = false
        set(value) {
            field = value
            refreshTracking()
            if (value) { steps.refreshToday(); steps.refreshLive(model.activeWalk) } else steps.stopLive()
        }

    /** The live map, rather than settings, history, or a cover over it. */
    var mapOnScreen = false
        set(value) {
            if (field == value) return
            field = value
            refreshTracking()
        }

    private val handler = Handler(Looper.getMainLooper())
    private val tick = object : Runnable {
        override fun run() {
            model.finishStaleAutoWalk()
            tracking.tick()
            handler.postDelayed(this, TICK_MILLIS)
        }
    }
    private var ticking = false
    private var stepsTicking = false
    private var stepWalkId: java.util.UUID? = null
    private val stepsTick = object : Runnable {
        override fun run() {
            steps.refreshLive(model.activeWalk)
            handler.postDelayed(this, 20_000)
        }
    }

    override fun onCreate() {
        super.onCreate()
        // First, so a crash anywhere in startup is reported. Does nothing on debug builds.
        CrashReporting.start(this)
        tracker = LocationTracker(this)
        prefs = Prefs(this)
        // The release notes both phones share (shared/whats-new.json). Before setup's done, this is a fresh install.
        val notes = runCatching { assets.open("whats-new.json").bufferedReader().use { it.readText() } }.getOrDefault("")
        whatsNew = WhatsNewPrompt(prefs, WhatsNewRules.listReleases(notes), BuildConfig.VERSION_NAME)
        whatsNew.noteLaunch(isSetupDone = prefs.setupDone)
        motion = ActivityMotion()
        tracking = AlwaysOnTracking(tracker, AndroidGeofence(this), motion, ::now, prefs.fenceCenter)
        tracking.onFenceMoved = { prefs.fenceCenter = it }
        transitions = ActivityTransitions(this)
        account = Account(KeystoreVault(this), Backend(BuildConfig.CONVEX_CLOUD_URL, BuildConfig.CONVEX_SITE_URL))
        googleSignIn = GoogleSignIn(this, account)
        // The lore JSON, copied from the iPhone's sources into assets at build time.
        LoreLibrary.reader = { name -> runCatching { assets.open("lore/$name.json").bufferedReader().use { it.readText() } }.getOrNull() }
        // Application Support/Walkies on the iPhone.
        val store = Store(File(filesDir, "Walkies"))
        steps = StepCounter(this, scope)
        steps.configure(prefs.countSteps)
        model = AppModel(store, prefs, tracker, motion, historyScope = scope, stepQuery = steps::count)
        // With the app open the secret pops up instead.
        model.secretsFound = { if (!onScreen) SecretNotifier.stickersFound(this, it) }
        model.services = scope
        model.makePlaceClient = { account.client() }
        sync = SyncEngine(
            model, store,
            isSignedIn = { account.isSignedIn },
            userId = { account.userId },
            makeClient = { account.client() },
            scope = scope,
            prefs = prefs,
        )
        model.requestSync = { sync.schedule() }
        tracker.onLocation = { fix ->
            model.record(fix)
            tracking.fix(fix)
        }
        tracker.onAuthorizationChange = {
            model.authorizationChanged()
            refreshTracking()
        }
        model.listen { refreshTracking() }
        refreshTracking()
        // Fences go on a reboot or an update, so put it back.
        tracking.restoreFence()
        if (account.isSignedIn) {
            model.refreshNeighbours()
            sync.schedule()
        }
    }

    /** Just signed in: sync, and offer the suburbs nearby. */
    fun signedIn() {
        sync.schedule()
        model.refreshNeighbours()
        scope.launch { account.refreshProfile() }
    }

    /** Sync stops first, so nothing from this account comes back after the wipe. */
    fun signOut() {
        scope.launch {
            sync.wipe()
            account.signOut()
            googleSignIn.forget()
            refreshTracking()
        }
    }

    /**
     * Brings the service, Activity Recognition and the GPS in line with always-on, any
     * walk going, the permissions and whether the map's showing. Cheap enough to call
     * whenever anything changes.
     */
    fun refreshTracking() {
        steps.configure(model.countSteps)
        val pollSteps = onScreen && model.activeWalk != null && model.countSteps
        if (pollSteps && (!stepsTicking || stepWalkId != model.activeWalk?.id)) {
            steps.refreshLive(model.activeWalk)
        }
        stepWalkId = model.activeWalk?.id
        if (pollSteps && !stepsTicking) handler.postDelayed(stepsTick, 20_000)
        if (!pollSteps) { handler.removeCallbacks(stepsTick); steps.stopLive() }
        stepsTicking = pollSteps
        val located = Permissions.location(this)
        val alwaysOn = model.alwaysOn && located
        val walk = when {
            model.activeWalk == null -> WalkState.None
            model.autoWalkPending -> WalkState.Pending
            model.activeWalk?.isAutomatic == true -> WalkState.Automatic
            else -> WalkState.Manual
        }
        tracking.update(alwaysOn, onScreen && mapOnScreen, walk)

        if (alwaysOn) {
            transitions.start()
        } else {
            transitions.stop()
            motion.reset()
        }

        if (alwaysOn || (located && model.activeWalk != null)) {
            TrackingService.start(this, inBackground = !onScreen)
            TrackingService.update(this, model)
        } else {
            TrackingService.stop(this)
        }

        val tick = alwaysOn || model.activeWalk != null
        if (tick && !ticking) handler.postDelayed(this.tick, TICK_MILLIS)
        if (!tick && ticking) handler.removeCallbacks(this.tick)
        ticking = tick
    }

    fun leftFence() {
        tracking.leftFence()
        refreshTracking()
    }

    fun motionChanged(activity: MotionActivity, entered: Boolean) {
        tracking.motionChanged(activity, entered)
        refreshTracking()
    }

    private fun now() = System.currentTimeMillis() / 1000.0

    companion object {
        private const val TICK_MILLIS = 60_000L
    }
}

/** UserDefaults on the iPhone. */
class Prefs(context: Context) : Settings, SyncPrefs, WhatsNewStore {
    private val prefs = context.getSharedPreferences("walkies", Context.MODE_PRIVATE)

    override var whatsNewSeen: String?
        get() = prefs.getString("whatsNewSeen", null)
        set(value) = prefs.edit().putString("whatsNewSeen", value).apply()

    /** Off until the first-run setup switches it on, like the iPhone. */
    override var alwaysOn: Boolean
        get() = prefs.getBoolean("alwaysOn", false)
        set(value) = prefs.edit().putBoolean("alwaysOn", value).apply()

    override var countSteps: Boolean
        get() = prefs.getBoolean("countSteps", true)
        set(value) = prefs.edit().putBoolean("countSteps", value).apply()

    override var autoWalkGap: Double
        get() = prefs.getFloat("autoWalkGap", 0f).toDouble()
        set(value) = prefs.edit().putFloat("autoWalkGap", value.toFloat()).apply()

    override var mistDays: Double
        get() = prefs.getFloat("mistDays", 0f).toDouble()
        set(value) = prefs.edit().putFloat("mistDays", value.toFloat()).apply()

    override var selectedCity: String?
        get() = prefs.getString("selectedCity", null)
        set(value) = prefs.edit().putString("selectedCity", value).apply()

    /** Whether the first-run setup (location, activity, notifications, battery, always on) is done. */
    override var setupDone: Boolean
        get() = prefs.getBoolean("setupDone", false)
        set(value) = prefs.edit().putBoolean("setupDone", value).apply()

    override var lastSynced: Double?
        get() = if (prefs.contains("lastSynced")) Double.fromBits(prefs.getLong("lastSynced", 0)) else null
        set(value) {
            if (value == null) prefs.edit().remove("lastSynced").apply()
            else prefs.edit().putLong("lastSynced", value.toRawBits()).apply()
        }

    /** Where the stationary fence is, so it can go back after a reboot. */
    var fenceCenter: Coordinate?
        get() {
            if (!prefs.contains("fenceLat")) return null
            return Coordinate(
                Double.fromBits(prefs.getLong("fenceLat", 0)),
                Double.fromBits(prefs.getLong("fenceLon", 0)),
            )
        }
        set(value) {
            val edit = prefs.edit()
            if (value == null) {
                edit.remove("fenceLat").remove("fenceLon")
            } else {
                edit.putLong("fenceLat", value.lat.toRawBits()).putLong("fenceLon", value.lon.toRawBits())
            }
            edit.apply()
        }
}
