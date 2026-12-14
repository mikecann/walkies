package com.mikecann.walkies.model

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

// The What's new tour's data and rules (WhatsNew.swift and WhatsNewPrompt.swift). The
// release notes are shared/whats-new.json, copied into the app's assets at build time,
// one entry per app version. Android has no Chef, so its tours are only release notes.

/** One app version's notes: a page per change, and maybe a web page with the rest. */
data class WhatsNewRelease(val version: String, val detailsUrl: String? = null, val pages: List<WhatsNewPage>)

/** One change: its picture and what it says. */
data class WhatsNewPage(val art: Art, val text: String) {
    /** Which picture goes above the words, drawn in code over the treasure map. */
    enum class Art(val key: String) {
        TrailToMap("trailToMap"),
        HexGrid("hexGrid"),
        CloudsClearing("cloudsClearing"),
        TwoPhones("twoPhones"),
        Request("request");

        companion object {
            /** An art kind this version doesn't know draws as the plain one. */
            fun from(key: String?): Art = entries.firstOrNull { it.key == key } ?: Request
        }
    }
}

/** What a tour shows. */
data class WhatsNewTour(val id: Long, val pages: List<WhatsNewPage>, val detailsUrl: String?)

/** What this phone has already been shown. [version] is null on a phone that had Walkies before the tour. */
data class WhatsNewSeen(val version: String?)

object WhatsNewRules {
    fun listReleases(json: String): List<WhatsNewRelease> = runCatching {
        Json.parseToJsonElement(json).jsonObject["releases"]!!.jsonArray.map { element ->
            val o = element.jsonObject
            WhatsNewRelease(
                version = o["version"]!!.jsonPrimitive.content,
                // null or "" means there's no page to link to.
                detailsUrl = (o["detailsUrl"] as? JsonPrimitive)?.contentOrNull?.takeIf { it.isNotEmpty() },
                pages = o["pages"]!!.jsonArray.map { page ->
                    val p = page.jsonObject
                    WhatsNewPage(WhatsNewPage.Art.from(p["art"]?.jsonPrimitive?.contentOrNull), p["text"]!!.jsonPrimitive.content)
                },
            )
        }
    }.getOrDefault(emptyList())

    /** -1, 0 or 1, comparing dotted versions by number: 1.0.10 is after 1.0.9, and 1.1 is 1.1.0. */
    fun compareVersions(a: String, b: String): Int {
        val left = a.split(".").map { it.toIntOrNull() ?: 0 }
        val right = b.split(".").map { it.toIntOrNull() ?: 0 }
        for (i in 0 until maxOf(left.size, right.size)) {
            val l = left.getOrElse(i) { 0 }
            val r = right.getOrElse(i) { 0 }
            if (l != r) return if (l < r) -1 else 1
        }
        return 0
    }

    /** The newest release this app version has, for Settings' "What's new". */
    fun findLatestRelease(releases: List<WhatsNewRelease>, appVersion: String): WhatsNewRelease? =
        releases.filter { compareVersions(it.version, appVersion) <= 0 && it.pages.isNotEmpty() }
            .maxWithOrNull { x, y -> compareVersions(x.version, y.version) }

    /** The newest release this app version has, if it's newer than the one last seen. */
    fun findUnseenRelease(releases: List<WhatsNewRelease>, appVersion: String, seenVersion: String?): WhatsNewRelease? {
        val latest = findLatestRelease(releases, appVersion) ?: return null
        if (seenVersion == null) return latest
        return latest.takeIf { compareVersions(it.version, seenVersion) > 0 }
    }

    /** What counts as seen the first time the tour looks: everything, on a fresh install. */
    fun getSeenAtLaunch(stored: WhatsNewSeen?, isFreshInstall: Boolean, appVersion: String): WhatsNewSeen =
        stored ?: WhatsNewSeen(if (isFreshInstall) appVersion else null)

    /** Seen once a tour's dismissed: this version's notes. Never goes backwards. */
    fun getSeenAfterDismissing(seen: WhatsNewSeen, appVersion: String): WhatsNewSeen =
        if (seen.version == null || compareVersions(appVersion, seen.version) > 0) WhatsNewSeen(appVersion) else seen

    fun encodeSeen(seen: WhatsNewSeen): String =
        buildJsonObject { put("version", seen.version?.let(::JsonPrimitive) ?: JsonNull) }.toString()

    fun decodeSeen(json: String?): WhatsNewSeen? = json?.let {
        runCatching { WhatsNewSeen((Json.parseToJsonElement(it) as JsonObject)["version"]?.jsonPrimitive?.contentOrNull) }.getOrNull()
    }
}

/** Where the seen state is kept (SharedPreferences on the phone). */
interface WhatsNewStore {
    var whatsNewSeen: String?
}

/**
 * When the tour comes up, as on the iPhone: once per launch it looks for release notes
 * newer than the last seen, waits for the map to be idle (no walk going or starting, no
 * celebration, secret or sheet), and dismissing it any way marks it seen. A fresh install
 * has seen everything. Settings' "What's new" plays the latest release again.
 */
class WhatsNewPrompt(
    private val store: WhatsNewStore,
    private val releases: List<WhatsNewRelease>,
    private val appVersion: String,
) {
    /** The tour's life this launch. Every move it can make is in [after]. */
    sealed interface Phase {
        data object NotChecked : Phase
        data class WaitingForMap(val tour: WhatsNewTour) : Phase
        data class Showing(val tour: WhatsNewTour) : Phase
        /** Seen, or nothing new: nothing more this launch, apart from a replay. */
        data object Finished : Phase

        sealed interface Event {
            /** What's new, or null if nothing is. */
            data class Found(val tour: WhatsNewTour?) : Event
            data object MapIdle : Event
            data class Replay(val tour: WhatsNewTour) : Event
            data object Dismiss : Event
        }

        /** Where the tour goes on [event], or null if that isn't a move it can make from here. */
        fun after(event: Event): Phase? = when {
            this == NotChecked && event is Event.Found -> event.tour?.let(::WaitingForMap) ?: Finished
            this is WaitingForMap && event == Event.MapIdle -> Showing(tour)
            this is Showing && event == Event.Dismiss -> Finished
            this is Showing && event is Event.Replay -> null
            event is Event.Replay -> Showing(event.tour)
            else -> null
        }
    }

    var phase: Phase = Phase.NotChecked
        private set
    var seen: WhatsNewSeen? = null
        private set
    /** Debug only: show the tour whatever's been seen. */
    var isForced = false
    private var nextId = 1L

    val tourOnScreen: WhatsNewTour? get() = (phase as? Phase.Showing)?.tour
    val isWaitingForMap: Boolean get() = phase is Phase.WaitingForMap
    val hasLatestRelease: Boolean get() = WhatsNewRules.findLatestRelease(releases, appVersion) != null

    /** Once per launch: before the setup's done, this is a fresh install and everything's seen. */
    fun noteLaunch(isSetupDone: Boolean) {
        if (seen != null) return
        val stored = WhatsNewRules.decodeSeen(store.whatsNewSeen)
        val start = WhatsNewRules.getSeenAtLaunch(stored, isFreshInstall = !isSetupDone, appVersion = appVersion)
        seen = start
        if (stored == null) store.whatsNewSeen = WhatsNewRules.encodeSeen(start)
    }

    /** Works out what's new, once per launch. Does nothing until [noteLaunch]. */
    fun check() {
        val seen = seen ?: return
        if (phase != Phase.NotChecked) return
        val release = if (isForced) WhatsNewRules.findLatestRelease(releases, appVersion)
        else WhatsNewRules.findUnseenRelease(releases, appVersion, seen.version)
        send(Phase.Event.Found(release?.let(::makeTour)))
    }

    fun noteMapIdle() = send(Phase.Event.MapIdle)

    /** Settings' "What's new": the latest release's pages, straight away. */
    fun replayLatest() {
        val release = WhatsNewRules.findLatestRelease(releases, appVersion) ?: return
        send(Phase.Event.Replay(makeTour(release) ?: return))
    }

    /** Gone, any way: it's seen. */
    fun dismiss() {
        if (tourOnScreen == null) return
        send(Phase.Event.Dismiss)
        val seen = seen ?: return
        if (isForced) return
        val next = WhatsNewRules.getSeenAfterDismissing(seen, appVersion)
        this.seen = next
        store.whatsNewSeen = WhatsNewRules.encodeSeen(next)
    }

    private fun makeTour(release: WhatsNewRelease): WhatsNewTour? =
        release.pages.takeIf { it.isNotEmpty() }?.let { WhatsNewTour(nextId++, it, release.detailsUrl) }

    private fun send(event: Phase.Event) {
        phase = phase.after(event) ?: return
    }
}
