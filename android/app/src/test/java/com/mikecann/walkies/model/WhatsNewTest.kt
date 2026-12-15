package com.mikecann.walkies.model

import com.mikecann.walkies.model.WhatsNewPrompt.Phase.Event
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The What's new tour's rules, the same as WhatsNewTests.swift's (Android has no Chef pages). */
class WhatsNewTest {
    private class MemoryStore : WhatsNewStore {
        override var whatsNewSeen: String? = null
    }

    private fun release(version: String, vararg texts: String) =
        WhatsNewRelease(version, null, texts.map { WhatsNewPage(WhatsNewPage.Art.TrailToMap, it) })

    private val releases = listOf(release("1.0.4", "a", "b"), release("1.0.6", "c"), release("1.0.10", "d"))

    private fun launch(store: WhatsNewStore, version: String = "1.0.6") = WhatsNewPrompt(store, releases, version)

    @Test fun sharedNotesHaveTheFourPagesFor104() {
        val fixtures = System.getProperty("walkies.fixtures") ?: "../../shared/fixtures"
        val json = File(File(fixtures).parentFile, "whats-new.json").readText()
        val latest = WhatsNewRules.findLatestRelease(WhatsNewRules.listReleases(json), "1.0.4")!!
        assertEquals("1.0.4", latest.version)
        assertEquals(
            listOf(WhatsNewPage.Art.TrailToMap, WhatsNewPage.Art.HexGrid, WhatsNewPage.Art.CloudsClearing, WhatsNewPage.Art.TwoPhones),
            latest.pages.map { it.art },
        )
        assertEquals("Delete a place on one phone and Walkies removes it from your other phones too.", latest.pages[3].text)
        assertNull(latest.detailsUrl)
    }

    @Test fun decodesUnknownArtAndEmptyUrl() {
        val json = """{"releases":[{"version":"2.0","detailsUrl":"","pages":[{"art":"rocket","text":"x"}]},{"version":"2.1","detailsUrl":"https://example.com/notes","pages":[]}]}"""
        val decoded = WhatsNewRules.listReleases(json)
        assertEquals(2, decoded.size)
        assertNull(decoded[0].detailsUrl)
        assertEquals(WhatsNewPage.Art.Request, decoded[0].pages[0].art)
        assertEquals("https://example.com/notes", decoded[1].detailsUrl)
        assertTrue(WhatsNewRules.listReleases("nonsense").isEmpty())
    }

    @Test fun comparesVersionsByNumber() {
        assertEquals(1, WhatsNewRules.compareVersions("1.0.10", "1.0.9"))
        assertEquals(0, WhatsNewRules.compareVersions("1.1", "1.1.0"))
        assertEquals(-1, WhatsNewRules.compareVersions("1.0.4", "1.0.5"))
    }

    @Test fun showsTheNewestReleaseAtOrBelowTheAppVersion() {
        assertEquals("1.0.4", WhatsNewRules.findUnseenRelease(releases, "1.0.5", null)?.version)
        assertEquals("1.0.6", WhatsNewRules.findUnseenRelease(releases, "1.0.9", "1.0.4")?.version)
        assertEquals("1.0.10", WhatsNewRules.findUnseenRelease(releases, "1.0.10", "1.0.4")?.version)
        assertNull(WhatsNewRules.findUnseenRelease(releases, "1.0.3", null))
        assertNull(WhatsNewRules.findUnseenRelease(releases, "1.0.7", "1.0.7"))
        assertNull(WhatsNewRules.findUnseenRelease(emptyList(), "1.0.7", null))
    }

    @Test fun seenNeverGoesBackwards() {
        assertEquals(WhatsNewSeen("1.0.9"), WhatsNewRules.getSeenAfterDismissing(WhatsNewSeen("1.0.9"), "1.0.6"))
        assertEquals(WhatsNewSeen("1.0.6"), WhatsNewRules.getSeenAfterDismissing(WhatsNewSeen(null), "1.0.6"))
        assertEquals(WhatsNewSeen(null), WhatsNewRules.decodeSeen(WhatsNewRules.encodeSeen(WhatsNewSeen(null))))
        assertEquals(WhatsNewSeen("1.0.4"), WhatsNewRules.decodeSeen(WhatsNewRules.encodeSeen(WhatsNewSeen("1.0.4"))))
    }

    @Test fun phaseMovesOnlyTheAllowedWays() {
        val tour = WhatsNewTour(1, listOf(WhatsNewPage(WhatsNewPage.Art.Request, "x")), null)
        assertEquals(WhatsNewPrompt.Phase.Finished, WhatsNewPrompt.Phase.NotChecked.after(Event.Found(null)))
        assertEquals(WhatsNewPrompt.Phase.WaitingForMap(tour), WhatsNewPrompt.Phase.NotChecked.after(Event.Found(tour)))
        assertNull(WhatsNewPrompt.Phase.NotChecked.after(Event.MapIdle))
        assertEquals(WhatsNewPrompt.Phase.Showing(tour), WhatsNewPrompt.Phase.WaitingForMap(tour).after(Event.MapIdle))
        assertNull(WhatsNewPrompt.Phase.WaitingForMap(tour).after(Event.Dismiss))
        assertEquals(WhatsNewPrompt.Phase.Finished, WhatsNewPrompt.Phase.Showing(tour).after(Event.Dismiss))
        assertNull(WhatsNewPrompt.Phase.Showing(tour).after(Event.Replay(tour)))
        assertEquals(WhatsNewPrompt.Phase.Showing(tour), WhatsNewPrompt.Phase.Finished.after(Event.Replay(tour)))
    }

    @Test fun freshInstallNeverShows() {
        val prompt = launch(MemoryStore())
        prompt.noteLaunch(isSetupDone = false)
        prompt.check()
        assertEquals(WhatsNewPrompt.Phase.Finished, prompt.phase)
    }

    @Test fun upgradeShowsWhenTheMapIsIdleThenNeverAgain() {
        val store = MemoryStore()
        val first = launch(store)
        first.noteLaunch(isSetupDone = true)
        first.check()
        assertTrue(first.isWaitingForMap)
        assertNull(first.tourOnScreen)
        first.noteMapIdle()
        assertEquals(listOf("c"), first.tourOnScreen?.pages?.map { it.text })
        first.dismiss()

        val second = launch(store)
        second.noteLaunch(isSetupDone = true)
        second.check()
        assertEquals(WhatsNewPrompt.Phase.Finished, second.phase)

        val updated = launch(store, version = "1.0.10")
        updated.noteLaunch(isSetupDone = true)
        updated.check()
        updated.noteMapIdle()
        assertEquals(listOf("d"), updated.tourOnScreen?.pages?.map { it.text })
    }

    @Test fun notDismissedShowsAgainNextLaunch() {
        val store = MemoryStore()
        launch(store).apply { noteLaunch(isSetupDone = true); check() }
        val second = launch(store)
        second.noteLaunch(isSetupDone = true)
        second.check()
        assertTrue(second.isWaitingForMap)
    }

    @Test fun replayShowsTheLatestReleaseAnyTime() {
        val prompt = launch(MemoryStore(), version = "1.0.9")
        prompt.noteLaunch(isSetupDone = false)
        assertTrue(prompt.hasLatestRelease)
        prompt.replayLatest()
        assertEquals(listOf("c"), prompt.tourOnScreen?.pages?.map { it.text })
        prompt.dismiss()
        prompt.replayLatest()
        assertTrue(prompt.tourOnScreen != null)
    }

    @Test fun noReleaseForThisVersionHasNoReplay() {
        val prompt = launch(MemoryStore(), version = "1.0.3")
        assertFalse(prompt.hasLatestRelease)
        prompt.replayLatest()
        assertNull(prompt.tourOnScreen)
    }
}
