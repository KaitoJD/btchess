package com.rohit.ble_peripheral

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

internal class AdapterNameKeeperTest {
    private class MemoryStore : NameStore {
        override var record: NameRecord? = null
    }

    private val store = MemoryStore()
    private var fallbacks = listOf<String?>("Device name", "Model")
    private var names = newKeeper()

    /** Null while the app may not read it. */
    private var current: String? = "Nam's phone"

    private fun newKeeper() = AdapterNameKeeper(store) { fallbacks }

    // Nothing but the record survives.
    private fun killApp() {
        names = newKeeper()
    }

    private fun prepare(lobby: String): Boolean = names.prepare(current, lobby)

    private fun change(name: String) {
        current = name
        names.onNameChanged(name)
    }

    private fun host(lobby: String) {
        assertTrue(prepare(lobby))
        change(lobby)
        assertTrue(names.isSettled)
    }

    private fun restore(): String? = names.restore(current)

    @Test
    fun theOriginalIsOnRecordBeforeTheRenameAndUntilItIsBack() {
        assertTrue(prepare(LOBBY_A))
        assertEquals(NameRecord("Nam's phone", LOBBY_A), store.record)
        assertFalse(names.isSettled)
        change(LOBBY_A)
        assertTrue(names.isSettled)

        assertEquals("Nam's phone", restore())
        assertEquals("Nam's phone", store.record?.original)
        // Already on its way.
        assertNull(restore())

        change("Nam's phone")
        assertNull(store.record)
        assertNull(restore())
    }

    @Test
    fun anAdapterThatIsAlreadyRenamedStartsAtOnce() {
        host(LOBBY_A)
        assertFalse(prepare(LOBBY_A))
        assertTrue(names.isSettled)
    }

    @Test
    fun twoLobbiesInARowKeepTheFirstOriginal() {
        host(LOBBY_A)
        host(LOBBY_B)
        assertEquals(NameRecord("Nam's phone", LOBBY_B), store.record)
        assertEquals("Nam's phone", restore())
    }

    @Test
    fun aKilledAppRestoresOnTheNextStart() {
        host(LOBBY_A)
        killApp()
        assertEquals("Nam's phone", restore())

        // Killed again before the change arrived.
        killApp()
        assertEquals("Nam's phone", restore())
        change("Nam's phone")
        assertNull(store.record)
    }

    @Test
    fun aRestoreFinishedWhileTheAppWasGoneClearsTheRecord() {
        host(LOBBY_A)
        restore()
        killApp()
        current = "Nam's phone"
        assertNull(restore())
        assertNull(store.record)
    }

    @Test
    fun aNameChosenByTheUserMeanwhileIsKept() {
        host(LOBBY_A)
        change("New name")
        assertNull(store.record)
        assertNull(restore())

        // Also if it happened while the app was not running.
        host(LOBBY_A)
        killApp()
        current = "Newer name"
        assertNull(restore())
        assertNull(store.record)

        host(LOBBY_B)
        assertEquals("Newer name", restore())
    }

    @Test
    fun anUnreadableNameLosesNoRecord() {
        host(LOBBY_A)
        val lobby = current
        current = null
        assertNull(restore())
        assertTrue(prepare(LOBBY_B))
        assertEquals(NameRecord("Nam's phone", LOBBY_B), store.record)

        current = lobby
        change(LOBBY_B)
        assertEquals("Nam's phone", restore())
    }

    @Test
    fun aPhoneLeftRenamedByAnOlderVersionIsRepaired() {
        current = "BTChess-Old"
        assertEquals("Device name", restore())
        change("Device name")
        assertNull(restore())

        for (bad in listOf(null, " ", "BTChess-Old")) {
            killApp()
            current = "BTChess-Old"
            fallbacks = listOf(bad, "Model")
            assertEquals("Model", restore())
        }

        killApp()
        fallbacks = listOf(null, null)
        assertNull(restore())
    }

    @Test
    fun hostingOnSuchAPhoneNeverRecordsALobbyNameAsTheOriginal() {
        current = "BTChess-Old"
        host(LOBBY_A)
        assertNull(store.record)
        assertEquals("Device name", restore())
    }

    @Test
    fun similarNamesAreNotTouched() {
        for (name in listOf("BTChess", "BTChess phone", "btchess-a", "My BTChess-a")) {
            current = name
            assertNull(restore())
        }
    }

    @Test
    fun bluetoothOffThenOnRestoresLater() {
        host(LOBBY_A)
        // The request got lost with the adapter.
        restore()
        names.forgetRequest()
        assertEquals("Nam's phone", store.record?.original)

        assertEquals("Nam's phone", restore())
        change("Nam's phone")
        assertNull(store.record)
    }

    @Test
    fun aRefusedRequestCanBeRepeated() {
        host(LOBBY_A)
        restore()
        names.forgetRequest()
        assertEquals("Nam's phone", restore())
    }

    @Test
    fun stoppingBeforeTheRenameArrivedStillRestores() {
        assertTrue(prepare(LOBBY_A))
        // The phone still shows its own name, but not for long.
        assertEquals("Nam's phone", restore())
        names.poll(current)
        assertFalse(names.isSettled)
        assertEquals("Nam's phone", store.record?.original)

        change(LOBBY_A)
        assertFalse(names.isSettled)
        change("Nam's phone")
        assertTrue(names.isSettled)
        assertNull(store.record)
    }

    @Test
    fun aNewStartWaitsForItsOwnNameOnly() {
        assertTrue(prepare(LOBBY_A))
        assertTrue(prepare(LOBBY_B))
        change(LOBBY_A)
        assertFalse(names.isSettled)
        change(LOBBY_B)
        assertTrue(names.isSettled)
        assertEquals("Nam's phone", restore())
    }

    @Test
    fun hostingTheSameLobbyDuringARestoreRenamesAgain() {
        host(LOBBY_A)
        restore()

        // The name looks right but is about to be replaced by the original.
        assertTrue(prepare(LOBBY_A))
        names.poll(current)
        assertFalse(names.isSettled)
        change("Nam's phone")
        assertFalse(names.isSettled)
        change(LOBBY_A)
        assertTrue(names.isSettled)
        assertEquals("Nam's phone", restore())
    }

    @Test
    fun aPhoneThatAnnouncesNoChangesIsPolled() {
        assertTrue(prepare(LOBBY_A))
        names.poll(current)
        assertFalse(names.isSettled)
        current = LOBBY_A
        names.poll(current)
        assertTrue(names.isSettled)

        assertEquals("Nam's phone", restore())
        current = "Nam's phone"
        assertNull(restore())
        assertNull(store.record)
    }

    @Test
    fun onlyALobbyNameIsUsableAfterTheTimeout() {
        prepare(LOBBY_A)
        assertFalse(names.isUsable("Nam's phone"))
        assertTrue(names.isUsable(LOBBY_A))
        assertTrue(names.isUsable(null))
    }

    private companion object {
        const val LOBBY_A = "BTChess-A"
        const val LOBBY_B = "BTChess-B"
    }
}
