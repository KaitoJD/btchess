package com.rohit.ble_peripheral

/** The phone's own Bluetooth name, and the lobby name that replaced it. */
internal data class NameRecord(val original: String, val applied: String)

internal interface NameStore {
    /** Survives a crash. Null when there is nothing to restore. */
    var record: NameRecord?
}

/**
 * Decides when the phone's Bluetooth name changes and what it goes back to.
 *
 * Android can only advertise the system-wide Bluetooth name, so hosting has to
 * borrow it. Renaming is asynchronous: a request only counts once its name has
 * been seen. This class deliberately has no Android dependencies so its rules
 * can be unit tested. Use it from one thread only.
 *
 * @param fallbackNames guesses of the original, best first, for phones that an
 * older version of the app left renamed without a record.
 */
internal class AdapterNameKeeper(
    private val store: NameStore,
    private val fallbackNames: () -> List<String?>,
) {
    // The last requested name, until it has been seen.
    private var requested: String? = null

    // Whether an earlier request was still open when [requested] was made. The
    // current name can then be a leftover, and only a change event is proof.
    private var overlapping = false

    /** Whether the last requested name is in effect. */
    val isSettled: Boolean get() = requested == null

    /**
     * Prepares advertising as [wanted]. Returns whether the adapter has to be
     * renamed; the original is on record by then.
     */
    fun prepare(current: String?, wanted: String): Boolean {
        poll(current)
        if (isSettled && current == wanted) return false

        if (current != null && !isOurs(current)) {
            store.record = NameRecord(original = current, applied = wanted)
        } else {
            // Ours or unreadable: keep the original that is already on record.
            store.record?.let { store.record = it.copy(applied = wanted) }
        }
        request(wanted)
        return true
    }

    /**
     * Returns the name to give back to the phone, or null if there is nothing
     * to do. A name chosen by the user in the meantime is left alone.
     */
    fun restore(current: String?): String? {
        if (current == null) return null
        poll(current)
        if (isSettled && !isOurs(current)) {
            store.record = null
            return null
        }
        val original = store.record?.original
            ?: fallbackNames().firstOrNull { !it.isNullOrBlank() && !isLobbyName(it) }
            ?: return null
        if (requested == original) return null
        request(original)
        return original
    }

    /** The system announced that the adapter is now called [name]. */
    fun onNameChanged(name: String) {
        if (name == requested) forgetRequest()
        // Restored, or renamed by the user.
        if (isSettled && !isOurs(name)) store.record = null
    }

    /** Settles a request on phones that do not announce the change. */
    fun poll(current: String?) {
        if (current != null && !overlapping && current == requested) onNameChanged(current)
    }

    /** The adapter refused the request, or lost it when Bluetooth went off. */
    fun forgetRequest() {
        requested = null
        overlapping = false
    }

    /**
     * Whether advertising may start under [current] although the requested name
     * was never seen: other phones must still recognize it as a lobby.
     */
    fun isUsable(current: String?): Boolean = current == null || isOurs(current)

    private fun request(name: String) {
        overlapping = requested != null
        requested = name
    }

    private fun isOurs(name: String): Boolean =
        isLobbyName(name) || name == store.record?.applied

    private fun isLobbyName(name: String): Boolean = name.startsWith(LOBBY_PREFIX)

    private companion object {
        // BleConstants.deviceNamePrefix and the separator on the Dart side.
        const val LOBBY_PREFIX = "BTChess-"
    }
}
