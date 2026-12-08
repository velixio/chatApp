package org.example.app.calls.session

/**
 * Phase-timing lines for one call, the same names and format as the iPhone's `CallPhaseTimer`:
 * `call.phase <name> call=<first 8 of id> role=<caller|callee> t=<ms since the first mark>`. Each name is logged once.
 */
class CallPhaseTimer(callId: String, caller: Boolean, private val clock: Clock) {
    private val short = callId.take(8)
    private val role = if (caller) "caller" else "callee"
    private var origin: Long? = null
    private val seen = HashSet<String>()

    /** The log line for [name], or null when it was logged already. The first mark is t=0. [atMs] is when it really happened (the button press), when earlier than now. */
    @Synchronized
    fun mark(name: String, atMs: Long? = null): String? {
        if (!seen.add(name)) return null
        val now = atMs ?: clock.nowMs()
        val start = origin ?: now
        origin = start
        return "call.phase $name call=$short role=$role t=${now - start}"
    }

    companion object {
        val NAMES = listOf(
            "call.tap", "turn.fetched", "pc.configured", "camera.first_local_frame", "invite.sent", "ring.received",
            "offer.ready", "answer.tapped", "answer.sent", "answered.received", "ice.checking", "ice.connected",
            "audio.activated", "audio.first_packet", "remote.first_frame",
        )

        /** `iceCandidatePoolSize`: 2 for the caller so gathering runs during the ring; the callee gathers nothing before it consents. */
        fun candidatePoolSize(caller: Boolean): Int = if (caller) 2 else 0
    }
}
