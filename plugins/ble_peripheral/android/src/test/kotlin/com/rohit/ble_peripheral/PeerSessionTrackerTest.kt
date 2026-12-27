package com.rohit.ble_peripheral

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

internal class PeerSessionTrackerTest {
    @Test
    fun unpairedPeerIsRetainedAcrossPairingDisconnectAndReconnect() {
        val tracker = PeerSessionTracker()

        val connected = tracker.onLinkConnected("peer-a", PeerBondState.NONE)
        val initial = assertNotNull(connected.snapshot)
        assertTrue(connected.accepted)
        assertTrue(connected.connectionChanged)
        assertTrue(connected.shouldCreateBond)
        assertTrue(tracker.markBondRequested("peer-a", initial.generation))

        val bonding = tracker.onBondStateChanged("peer-a", PeerBondState.BONDING)
        assertFalse(bonding.pairingFailed)
        assertEquals(PeerBondState.BONDING, bonding.snapshot?.bondState)

        val disconnected = tracker.onLinkDisconnected(
            address = "peer-a",
            keepBondedPeerForReconnect = true,
        )
        assertTrue(disconnected.accepted)
        assertTrue(disconnected.retainedForReconnect)
        assertFalse(disconnected.snapshot!!.linkConnected)

        val bonded = tracker.onBondStateChanged("peer-a", PeerBondState.BONDED)
        assertFalse(bonded.pairingFailed)
        assertEquals(PeerBondState.BONDED, bonded.snapshot?.bondState)

        val reconnected = tracker.onLinkConnected("peer-a", PeerBondState.BONDED)
        assertTrue(reconnected.accepted)
        assertEquals(initial.generation, reconnected.snapshot?.generation)
        assertFalse(reconnected.shouldCreateBond)

        val subscription = tracker.onSubscriptionChanged(
            address = "peer-a",
            characteristicId = "state-notify",
            isSubscribed = true,
        )
        assertTrue(subscription.accepted)
        assertTrue(subscription.changed)
        assertTrue(subscription.snapshot!!.isReadyFor("state-notify"))
    }

    @Test
    fun existingBondDoesNotRequestPairingAndKeepsTheSameSessionOnReconnect() {
        val tracker = PeerSessionTracker()

        val connected = tracker.onLinkConnected("peer-a", PeerBondState.BONDED)
        assertTrue(connected.accepted)
        assertFalse(connected.shouldCreateBond)
        val initialGeneration = connected.snapshot!!.generation

        val subscribed = tracker.onSubscriptionChanged("peer-a", "state-notify", true)
        assertTrue(subscribed.changed)
        assertFalse(tracker.onSubscriptionChanged("peer-a", "state-notify", true).changed)

        val disconnected = tracker.onLinkDisconnected("peer-a", keepBondedPeerForReconnect = true)
        assertTrue(disconnected.retainedForReconnect)
        assertEquals(setOf("state-notify"), disconnected.subscriptionsToClear)

        val reconnected = tracker.onLinkConnected("peer-a", PeerBondState.BONDED)
        assertEquals(initialGeneration, reconnected.snapshot?.generation)
        assertTrue(reconnected.snapshot!!.linkConnected)
        assertTrue(reconnected.snapshot!!.subscriptions.isEmpty())
    }

    @Test
    fun subscriptionBeforeBondIsTrackedButCannotMakeThePeerReady() {
        val tracker = PeerSessionTracker()
        val connected = tracker.onLinkConnected("peer-a", PeerBondState.NONE)
        assertTrue(tracker.markBondRequested("peer-a", connected.snapshot!!.generation))

        val subscription = tracker.onSubscriptionChanged("peer-a", "state-notify", true)
        assertTrue(subscription.changed)
        assertFalse(subscription.snapshot!!.isReadyFor("state-notify"))

        tracker.onBondStateChanged("peer-a", PeerBondState.BONDING)
        val bonded = tracker.onBondStateChanged("peer-a", PeerBondState.BONDED)
        assertTrue(bonded.snapshot!!.isReadyFor("state-notify"))
    }

    @Test
    fun rejectedPairingClearsThePeerAndRejectsLateCallbacks() {
        val tracker = PeerSessionTracker()

        val connected = tracker.onLinkConnected("peer-a", PeerBondState.NONE)
        val generation = connected.snapshot!!.generation
        assertTrue(tracker.markBondRequested("peer-a", generation))
        assertFalse(tracker.onBondStateChanged("peer-a", PeerBondState.BONDING).pairingFailed)

        val rejected = tracker.onBondStateChanged("peer-a", PeerBondState.NONE)
        assertTrue(rejected.pairingFailed)
        assertNull(tracker.snapshot())
        assertFalse(tracker.onBondStateChanged("peer-a", PeerBondState.BONDED).accepted)

        val nextPeer = tracker.onLinkConnected("peer-b", PeerBondState.BONDED)
        assertTrue(nextPeer.accepted)
        assertTrue(nextPeer.snapshot!!.generation > generation)
    }

    @Test
    fun aSecondPeerIsRejectedUntilTheCurrentSessionIsReleased() {
        val tracker = PeerSessionTracker()
        val first = tracker.onLinkConnected("peer-a", PeerBondState.BONDED)
        assertTrue(first.accepted)
        tracker.onSubscriptionChanged("peer-a", "state-notify", true)

        val second = tracker.onLinkConnected("peer-b", PeerBondState.BONDED)
        assertFalse(second.accepted)

        val released = tracker.onLinkDisconnected("peer-a", keepBondedPeerForReconnect = false)
        assertFalse(released.retainedForReconnect)
        assertTrue(tracker.onLinkConnected("peer-b", PeerBondState.BONDED).accepted)
    }

    @Test
    fun cancellingAnUnfinishedAttemptInvalidatesLateBondCallbacks() {
        val tracker = PeerSessionTracker()
        val connected = tracker.onLinkConnected("peer-a", PeerBondState.NONE)
        assertTrue(tracker.markBondRequested("peer-a", connected.snapshot!!.generation))

        assertNotNull(tracker.clearIfNotReadyFor("state-notify"))
        assertFalse(tracker.onBondStateChanged("peer-a", PeerBondState.BONDED).accepted)
    }

    @Test
    fun controlOnlySubscriptionDoesNotPreserveAStoppedAttempt() {
        val tracker = PeerSessionTracker()
        tracker.onLinkConnected("peer-a", PeerBondState.BONDED)
        tracker.onSubscriptionChanged("peer-a", "control-notify", true)

        assertNotNull(tracker.clearIfNotReadyFor("state-notify"))
        assertNull(tracker.snapshot())
    }

    @Test
    fun staleBondingCallbackCannotDowngradeAnAlreadyBondedPeer() {
        val tracker = PeerSessionTracker()
        tracker.onLinkConnected("peer-a", PeerBondState.BONDED)

        val stale = tracker.onBondStateChanged("peer-a", PeerBondState.BONDING)
        assertTrue(stale.accepted)
        assertFalse(stale.stateChanged)
        assertEquals(PeerBondState.BONDED, stale.snapshot?.bondState)
    }

    @Test
    fun losingTheBondOnALiveLinkReportsTheLinkLossOnce() {
        val tracker = PeerSessionTracker()
        tracker.onLinkConnected("peer-a", PeerBondState.BONDED)
        tracker.onSubscriptionChanged("peer-a", "state-notify", true)

        val lost = tracker.onBondStateChanged("peer-a", PeerBondState.NONE)
        assertTrue(lost.pairingFailed)
        assertTrue(lost.linkLost)
        assertEquals(setOf("state-notify"), lost.subscriptionsToClear)

        // The stack's own callbacks for the same link must not report it again.
        assertFalse(tracker.onLinkDisconnected("peer-a", true).accepted)
        assertFalse(tracker.onBondStateChanged("peer-a", PeerBondState.NONE).accepted)
    }

    @Test
    fun failedPairingAfterTheLinkDroppedDoesNotReportTheLinkAgain() {
        val tracker = PeerSessionTracker()
        tracker.onLinkConnected("peer-a", PeerBondState.NONE)
        tracker.onBondStateChanged("peer-a", PeerBondState.BONDING)
        assertTrue(tracker.onLinkDisconnected("peer-a", true).connectionChanged)

        val rejected = tracker.onBondStateChanged("peer-a", PeerBondState.NONE)
        assertTrue(rejected.pairingFailed)
        assertFalse(rejected.linkLost)
    }

    @Test
    fun lateDisconnectOfAFailedPeerLeavesTheNextSessionAlone() {
        val tracker = PeerSessionTracker()
        tracker.onLinkConnected("peer-a", PeerBondState.BONDED)
        tracker.onBondStateChanged("peer-a", PeerBondState.NONE)
        val next = tracker.onLinkConnected("peer-b", PeerBondState.BONDED).snapshot!!

        assertFalse(tracker.onLinkDisconnected("peer-a", true).accepted)
        assertTrue(tracker.isCurrentConnected("peer-b", next.generation))
    }

    @Test
    fun linkIsIgnoredWithoutBeingRejectedWhenNoPeerIsWanted() {
        val tracker = PeerSessionTracker()
        val watch = tracker.onLinkConnected("watch", PeerBondState.BONDED, acceptNewPeer = false)
        assertFalse(watch.accepted)
        assertFalse(watch.rejectedBecauseBusy)
        assertNull(tracker.snapshot())

        assertTrue(tracker.onLinkConnected("peer-a", PeerBondState.BONDED).accepted)
        // During a game a new unrelated link is ignored, not disconnected.
        val other = tracker.onLinkConnected("other", PeerBondState.NONE, acceptNewPeer = false)
        assertFalse(other.rejectedBecauseBusy)
        // While advertising, a second peer is turned away.
        assertTrue(tracker.onLinkConnected("peer-b", PeerBondState.NONE).rejectedBecauseBusy)
    }

    @Test
    fun currentPeerCanReconnectEvenWhenNoNewPeerIsWanted() {
        val tracker = PeerSessionTracker()
        val first = tracker.onLinkConnected("peer-a", PeerBondState.BONDED).snapshot!!
        tracker.onLinkDisconnected("peer-a", keepBondedPeerForReconnect = true)

        val again = tracker.onLinkConnected("peer-a", PeerBondState.BONDED, acceptNewPeer = false)
        assertTrue(again.accepted)
        assertEquals(first.generation, again.snapshot?.generation)
    }

    @Test
    fun ignoredLinkIsClaimedOnlyWhileAPeerIsWantedAndTheSlotIsFree() {
        val tracker = PeerSessionTracker()
        tracker.onLinkConnected("peer-a", PeerBondState.NONE, acceptNewPeer = false)

        assertNull(tracker.claimIgnoredLink("peer-a", PeerBondState.NONE, acceptNewPeer = false))
        assertNull(tracker.claimIgnoredLink("unknown", PeerBondState.NONE, acceptNewPeer = true))

        val claimed = tracker.claimIgnoredLink("peer-a", PeerBondState.NONE, acceptNewPeer = true)
        assertTrue(claimed!!.accepted)
        assertTrue(claimed.connectionChanged)
        assertTrue(claimed.shouldCreateBond)

        tracker.onLinkConnected("watch", PeerBondState.BONDED, acceptNewPeer = false)
        assertNull(tracker.claimIgnoredLink("watch", PeerBondState.BONDED, acceptNewPeer = true))
    }

    @Test
    fun disconnectedOrFailedLinksCannotBeClaimed() {
        val tracker = PeerSessionTracker()
        tracker.onLinkConnected("gone", PeerBondState.BONDED, acceptNewPeer = false)
        tracker.onLinkDisconnected("gone", keepBondedPeerForReconnect = false)
        assertNull(tracker.claimIgnoredLink("gone", PeerBondState.BONDED, acceptNewPeer = true))

        tracker.onLinkConnected("failed", PeerBondState.BONDED)
        tracker.onBondStateChanged("failed", PeerBondState.NONE)
        assertNull(tracker.claimIgnoredLink("failed", PeerBondState.NONE, acceptNewPeer = true))
    }

    @Test
    fun refusedBondRequestCanBeRetriedOnReconnect() {
        val tracker = PeerSessionTracker()
        val peer = tracker.onLinkConnected("peer-a", PeerBondState.NONE).snapshot!!
        assertTrue(tracker.markBondRequested("peer-a", peer.generation))

        assertEquals(
            PeerBondState.NONE,
            tracker.onBondRequestNotStarted("peer-a", peer.generation, PeerBondState.NONE),
        )
        // An unbonded peer with nothing in progress does not hold the slot.
        assertFalse(tracker.onLinkDisconnected("peer-a", true).retainedForReconnect)
        assertTrue(tracker.onLinkConnected("peer-a", PeerBondState.NONE).shouldCreateBond)
    }

    @Test
    fun refusedBondRequestFollowsBondingAlreadyInProgress() {
        val tracker = PeerSessionTracker()
        val peer = tracker.onLinkConnected("peer-a", PeerBondState.NONE).snapshot!!
        tracker.markBondRequested("peer-a", peer.generation)

        assertEquals(
            PeerBondState.BONDING,
            tracker.onBondRequestNotStarted("peer-a", peer.generation, PeerBondState.BONDING),
        )
        assertTrue(tracker.onLinkDisconnected("peer-a", true).retainedForReconnect)
        assertTrue(tracker.onBondStateChanged("peer-a", PeerBondState.NONE).pairingFailed)
    }

    @Test
    fun refusedBondRequestAdoptsACompletedBondAndIgnoresStaleSessions() {
        val tracker = PeerSessionTracker()
        val peer = tracker.onLinkConnected("peer-a", PeerBondState.NONE).snapshot!!
        tracker.markBondRequested("peer-a", peer.generation)

        assertNull(
            tracker.onBondRequestNotStarted("peer-a", peer.generation + 1, PeerBondState.NONE),
        )
        assertEquals(
            PeerBondState.BONDED,
            tracker.onBondRequestNotStarted("peer-a", peer.generation, PeerBondState.BONDED),
        )
        assertFalse(tracker.snapshot()!!.bondRequested)
    }
}
