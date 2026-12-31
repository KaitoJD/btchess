package com.rohit.ble_peripheral

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

internal class PeerSessionTrackerTest {
    private val tracker = PeerSessionTracker()

    private fun connect(address: String, bond: PeerBondState = PeerBondState.NONE) =
        tracker.onLinkConnected(address, bond)

    private fun subscribe(address: String) =
        tracker.onSubscriptionChanged(address, "state-notify", true)

    @Test
    fun unbondedSubscribedPeerIsReadyAndSurvivesAStoppedAdvertisement() {
        val connected = connect("peer-a")
        assertTrue(connected.accepted)
        assertTrue(connected.connectionChanged)
        assertFalse(connected.snapshot!!.isReadyFor("state-notify"))

        val subscription = subscribe("peer-a")
        assertTrue(subscription.changed)
        assertTrue(subscription.snapshot!!.isReadyFor("STATE-NOTIFY"))
        assertFalse(subscribe("peer-a").changed)

        assertNull(tracker.clearIfNotReadyFor("state-notify"))
        assertTrue(tracker.isCurrentConnected("peer-a", connected.snapshot!!.generation))
    }

    @Test
    fun noBondChangeEndsOrDowngradesAReadySession() {
        val generation = connect("peer-a", PeerBondState.BONDED).snapshot!!.generation
        subscribe("peer-a")

        listOf(
            PeerBondState.NONE,
            PeerBondState.BONDING,
            PeerBondState.NONE,
            PeerBondState.BONDING,
            PeerBondState.BONDED,
        ).forEach { state ->
            val changed = assertNotNull(tracker.onBondStateChanged("peer-a", state))
            assertEquals(state, changed.bondState)
            assertTrue(changed.isReadyFor("state-notify"))
            assertTrue(tracker.isCurrentConnected("peer-a", generation))
        }
        assertNull(tracker.clearIfNotReadyFor("state-notify"))
    }

    @Test
    fun repeatedOrForeignBondBroadcastsAreNotForwarded() {
        assertNull(tracker.onBondStateChanged("peer-a", PeerBondState.BONDING))
        connect("peer-a")
        assertNull(tracker.onBondStateChanged("peer-a", PeerBondState.NONE))
        assertNull(tracker.onBondStateChanged("peer-b", PeerBondState.BONDING))
        assertEquals(PeerBondState.NONE, tracker.snapshot()!!.bondState)
    }

    @Test
    fun aDisconnectAlwaysFreesTheSlotAndIsReportedOnce() {
        PeerBondState.entries.forEach { bond ->
            listOf("same", "other").forEach { next ->
                val first = connect("same", bond).snapshot!!
                subscribe("same")

                val lost = assertNotNull(tracker.onLinkDisconnected("same"))
                assertEquals(setOf("state-notify"), lost.subscriptions)
                assertNull(tracker.snapshot())
                assertNull(tracker.onLinkDisconnected("same"))

                val second = connect(next)
                assertTrue(second.accepted)
                assertTrue(second.connectionChanged)
                assertTrue(second.snapshot!!.generation > first.generation)
                // CCCD values belong to one physical link.
                assertTrue(second.snapshot!!.subscriptions.isEmpty())
                tracker.onLinkDisconnected(next)
            }
        }
    }

    @Test
    fun aRepeatedConnectedCallbackKeepsTheSession() {
        val first = connect("peer-a").snapshot!!
        subscribe("peer-a")

        val again = tracker.onLinkConnected("peer-a", PeerBondState.NONE, acceptNewPeer = false)
        assertTrue(again.accepted)
        assertFalse(again.connectionChanged)
        assertEquals(first.generation, again.snapshot!!.generation)
        assertTrue(again.snapshot!!.isReadyFor("state-notify"))
    }

    @Test
    fun aBusyRejectedLinkCanBeClaimedOnceTheSlotIsFree() {
        connect("peer-a")
        assertTrue(connect("peer-b").rejectedBecauseBusy)
        assertNull(tracker.claimIgnoredLink("peer-b", PeerBondState.NONE, acceptNewPeer = true))

        tracker.onLinkDisconnected("peer-a")
        val claimed = tracker.claimIgnoredLink("peer-b", PeerBondState.NONE, acceptNewPeer = true)
        assertTrue(claimed!!.accepted)
        assertTrue(claimed.connectionChanged)
        assertTrue(subscribe("peer-b").snapshot!!.isReadyFor("state-notify"))
    }

    @Test
    fun lateCallbacksOfAnOldPeerLeaveTheNextSessionAlone() {
        connect("peer-a")
        tracker.clear()
        val next = connect("peer-b").snapshot!!

        assertNull(tracker.onLinkDisconnected("peer-a"))
        assertNull(tracker.onBondStateChanged("peer-a", PeerBondState.BONDED))
        assertFalse(subscribe("peer-a").accepted)
        assertTrue(tracker.isCurrentConnected("peer-b", next.generation))
    }

    @Test
    fun aReleasedReadyPeerIsIgnoredUntilANewAdvertisementWantsIt() {
        val old = connect("peer-a").snapshot!!
        subscribe("peer-a")
        assertNotNull(tracker.clear())
        assertNull(tracker.clear())

        // The link stayed up, but its requests are refused now.
        assertFalse(tracker.isCurrentConnected("peer-a", old.generation))
        assertNull(tracker.currentGenerationIfConnected("peer-a"))
        assertNull(tracker.claimIgnoredLink("peer-a", PeerBondState.NONE, acceptNewPeer = false))

        val claimed = tracker.claimIgnoredLink("peer-a", PeerBondState.NONE, acceptNewPeer = true)
        assertFalse(claimed!!.snapshot!!.isReadyFor("state-notify"))
        assertTrue(subscribe("peer-a").snapshot!!.isReadyFor("state-notify"))
    }

    @Test
    fun aReleasedPeerThatDisconnectsCannotBeClaimed() {
        connect("peer-a")
        tracker.clear()
        assertNull(tracker.onLinkDisconnected("peer-a"))
        assertNull(tracker.claimIgnoredLink("peer-a", PeerBondState.NONE, acceptNewPeer = true))
    }

    @Test
    fun resetForgetsReleasedAndIgnoredLinks() {
        connect("peer-a")
        connect("peer-b")
        assertEquals("peer-a", tracker.reset()!!.address)
        assertNull(tracker.reset())
        listOf("peer-a", "peer-b").forEach {
            assertNull(tracker.claimIgnoredLink(it, PeerBondState.NONE, acceptNewPeer = true))
        }
        assertTrue(connect("peer-c").accepted)
    }

    @Test
    fun controlOnlySubscriptionDoesNotPreserveAStoppedAttempt() {
        connect("peer-a", PeerBondState.BONDED)
        tracker.onSubscriptionChanged("peer-a", "control-notify", true)

        assertNotNull(tracker.clearIfNotReadyFor("state-notify"))
        assertNull(tracker.snapshot())
    }

    @Test
    fun anAbandonedLinkThatStaysUpCanBeClaimedByTheNextAdvertisement() {
        val first = connect("peer-a").snapshot!!
        assertNotNull(tracker.clearIfNotReadyFor("state-notify"))
        assertNull(tracker.claimIgnoredLink("peer-a", PeerBondState.NONE, acceptNewPeer = false))

        val claimed = tracker.claimIgnoredLink("peer-a", PeerBondState.NONE, acceptNewPeer = true)
        assertTrue(claimed!!.snapshot!!.generation > first.generation)
    }

    @Test
    fun linkIsIgnoredWithoutBeingRejectedWhenNoPeerIsWanted() {
        val watch = tracker.onLinkConnected("watch", PeerBondState.BONDED, acceptNewPeer = false)
        assertFalse(watch.accepted)
        assertFalse(watch.rejectedBecauseBusy)
        assertNull(tracker.snapshot())

        assertTrue(connect("peer-a").accepted)
        // During a game a new unrelated link is ignored, not disconnected.
        val other = tracker.onLinkConnected("other", PeerBondState.NONE, acceptNewPeer = false)
        assertFalse(other.rejectedBecauseBusy)
        // While advertising, a second peer is turned away.
        assertTrue(connect("peer-b").rejectedBecauseBusy)
    }

    @Test
    fun ignoredLinkIsClaimedOnlyWhileAPeerIsWantedAndTheSlotIsFree() {
        tracker.onLinkConnected("peer-a", PeerBondState.NONE, acceptNewPeer = false)

        assertNull(tracker.claimIgnoredLink("peer-a", PeerBondState.NONE, acceptNewPeer = false))
        assertNull(tracker.claimIgnoredLink("unknown", PeerBondState.NONE, acceptNewPeer = true))

        val claimed = tracker.claimIgnoredLink("peer-a", PeerBondState.NONE, acceptNewPeer = true)
        assertTrue(claimed!!.accepted)
        assertTrue(claimed.connectionChanged)

        tracker.onLinkConnected("watch", PeerBondState.BONDED, acceptNewPeer = false)
        assertNull(tracker.claimIgnoredLink("watch", PeerBondState.BONDED, acceptNewPeer = true))
    }

    @Test
    fun disconnectedLinksCannotBeClaimed() {
        tracker.onLinkConnected("gone", PeerBondState.BONDED, acceptNewPeer = false)
        tracker.onLinkDisconnected("gone")
        assertNull(tracker.claimIgnoredLink("gone", PeerBondState.BONDED, acceptNewPeer = true))

        connect("peer-a")
        tracker.clearIfNotReadyFor("state-notify")
        tracker.onLinkDisconnected("peer-a")
        assertNull(tracker.claimIgnoredLink("peer-a", PeerBondState.NONE, acceptNewPeer = true))
    }
}
