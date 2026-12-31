package com.rohit.ble_peripheral

/**
 * Keeps the Android GATT-server callbacks scoped to one peer/session.
 *
 * A session exists exactly as long as its GATT link: it opens with the link and
 * every disconnect frees the slot. Bonding is optional and never part of the
 * session rules, because no attribute of the game service requires it and some
 * phones cannot start it from the peripheral side. This class deliberately has
 * no Android dependencies so its transition rules can be unit tested.
 */
internal enum class PeerBondState {
    NONE,
    BONDING,
    BONDED,
}

internal data class PeerSnapshot(
    val address: String,
    val generation: Long,
    /** For diagnostics and progress display only. */
    val bondState: PeerBondState,
    val subscriptions: Set<String>,
) {
    fun isReadyFor(requiredSubscriptionId: String): Boolean {
        return subscriptions.any { it.equals(requiredSubscriptionId, ignoreCase = true) }
    }
}

internal data class PeerConnectionUpdate(
    val accepted: Boolean,
    val snapshot: PeerSnapshot? = null,
    val connectionChanged: Boolean = false,
    val rejectedBecauseBusy: Boolean = false,
)

internal data class PeerSubscriptionUpdate(
    val accepted: Boolean,
    val snapshot: PeerSnapshot? = null,
    val changed: Boolean = false,
)

internal class PeerSessionTracker {
    private data class PeerSession(
        val address: String,
        val generation: Long,
        var bondState: PeerBondState,
        val subscriptions: LinkedHashSet<String> = linkedSetOf(),
    ) {
        fun snapshot(): PeerSnapshot {
            return PeerSnapshot(
                address = address,
                generation = generation,
                bondState = bondState,
                subscriptions = subscriptions.toSet(),
            )
        }
    }

    private var nextGeneration = 0L
    private var session: PeerSession? = null

    // Live links without a session: they arrived while no peer was wanted or
    // the slot was taken, or their session was released. Android reports every
    // LE link to a GATT server, including the phone's own accessories, and
    // cancelConnection() may leave a link opened by the remote side up.
    private val ignoredLinks = HashSet<String>()

    /**
     * Accepts the first peer. A different peer is rejected until the active
     * session has finished or been cleared. A new session is only opened when
     * [acceptNewPeer] is set.
     */
    @Synchronized
    fun onLinkConnected(
        address: String,
        observedBondState: PeerBondState,
        acceptNewPeer: Boolean = true,
    ): PeerConnectionUpdate {
        val current = session
        if (current?.address == address) {
            return PeerConnectionUpdate(accepted = true, snapshot = current.snapshot())
        }
        if (current != null || !acceptNewPeer) {
            ignoredLinks.add(address)
            return PeerConnectionUpdate(
                accepted = false,
                rejectedBecauseBusy = acceptNewPeer,
            )
        }
        ignoredLinks.remove(address)

        val peer = PeerSession(
            address = address,
            generation = ++nextGeneration,
            bondState = observedBondState,
        )
        session = peer
        return PeerConnectionUpdate(
            accepted = true,
            snapshot = peer.snapshot(),
            connectionChanged = true,
        )
    }

    /**
     * Opens a session for a link that was ignored earlier and now subscribes to
     * our GATT service. Android does not repeat the connected callback for a link
     * that was already up, so this is the only sign that it is an opponent.
     * Returns null if the link was not ignored or no peer can be accepted.
     */
    @Synchronized
    fun claimIgnoredLink(
        address: String,
        observedBondState: PeerBondState,
        acceptNewPeer: Boolean,
    ): PeerConnectionUpdate? {
        if (!acceptNewPeer || session != null || address !in ignoredLinks) return null
        return onLinkConnected(address, observedBondState)
    }

    /**
     * Records a system bond broadcast. It never ends or downgrades a session: a
     * link that is really lost is reported by the disconnect callback. Returns
     * null if nothing changed for the current peer.
     */
    @Synchronized
    fun onBondStateChanged(
        address: String,
        bondState: PeerBondState,
    ): PeerSnapshot? {
        val peer = session
        if (peer == null || peer.address != address || peer.bondState == bondState) {
            return null
        }
        peer.bondState = bondState
        return peer.snapshot()
    }

    /**
     * Frees the slot. Returns the session as it was when the link dropped, or
     * null if the link did not belong to the current peer.
     */
    @Synchronized
    fun onLinkDisconnected(address: String): PeerSnapshot? {
        ignoredLinks.remove(address)
        val peer = session
        if (peer == null || peer.address != address) return null
        session = null
        return peer.snapshot()
    }

    @Synchronized
    fun onSubscriptionChanged(
        address: String,
        characteristicId: String,
        isSubscribed: Boolean,
    ): PeerSubscriptionUpdate {
        val peer = session
        if (peer == null || peer.address != address) {
            return PeerSubscriptionUpdate(accepted = false)
        }

        val changed = if (isSubscribed) {
            peer.subscriptions.add(characteristicId)
        } else {
            peer.subscriptions.remove(characteristicId)
        }

        return PeerSubscriptionUpdate(
            accepted = true,
            snapshot = peer.snapshot(),
            changed = changed,
        )
    }

    @Synchronized
    fun currentGenerationIfConnected(address: String): Long? {
        return session?.takeIf { it.address == address }?.generation
    }

    @Synchronized
    fun isCurrentConnected(address: String, generation: Long): Boolean {
        val peer = session
        return peer?.address == address && peer.generation == generation
    }

    /**
     * Advertising is stopped only after the host considers a peer ready. If it
     * is stopped before that point (cancel/timeout), discard the unfinished
     * peer so delayed Android callbacks are ignored. Its link may stay up, so a
     * later subscription can still claim a slot in a new advertisement.
     */
    @Synchronized
    fun clearIfNotReadyFor(requiredSubscriptionId: String): PeerSnapshot? {
        val snapshot = session?.snapshot() ?: return null
        if (snapshot.isReadyFor(requiredSubscriptionId)) return null
        session = null
        ignoredLinks.add(snapshot.address)
        return snapshot
    }

    /**
     * Releases the current peer. Cancelling a link that the remote side opened
     * may not drop it, so the link stays claimable: the same phone can then join
     * a new lobby over it.
     */
    @Synchronized
    fun clear(): PeerSnapshot? {
        val snapshot = session?.snapshot() ?: return null
        session = null
        ignoredLinks.add(snapshot.address)
        return snapshot
    }

    /** Forgets everything because no link can be left, e.g. Bluetooth is off. */
    @Synchronized
    fun reset(): PeerSnapshot? {
        val snapshot = session?.snapshot()
        session = null
        ignoredLinks.clear()
        return snapshot
    }

    @Synchronized
    fun snapshot(): PeerSnapshot? = session?.snapshot()
}
