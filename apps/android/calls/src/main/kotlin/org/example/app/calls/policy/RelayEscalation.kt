package org.example.app.calls.policy

/**
 * Reconnect through the relay (spec 2026-12-09-reconnect-through-relay). The first two restarts of a call use the
 * normal policy; from the third on, the call is relay-only until it ends. Without a relay nothing changes.
 */
class RelayEscalation(relayAvailable: Boolean = false) {
    companion object {
        const val RELAY_ONLY_FROM_ATTEMPT = 3
    }

    var relayAvailable: Boolean = relayAvailable
        private set
    var attempts: Int = 0
        private set
    var isRelayOnly: Boolean = false
        private set

    fun setRelayAvailable(on: Boolean) { relayAvailable = on }

    /** The call recovered: the next reconnect starts a new episode and counts from zero. Relay-only, once on, stays on. */
    fun recovered() { attempts = 0 }

    /** Counts one reconnect restart. Returns the attempt number when the call must switch to relay-only now (once per call), otherwise null. */
    fun restartStarted(): Int? {
        attempts += 1
        if (!relayAvailable || isRelayOnly || attempts < RELAY_ONLY_FROM_ATTEMPT) return null
        isRelayOnly = true
        return attempts
    }
}
