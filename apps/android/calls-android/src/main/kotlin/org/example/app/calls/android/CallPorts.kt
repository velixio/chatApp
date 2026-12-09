package org.example.app.calls.android

import org.example.app.core.calls.CallEndReason
import org.example.app.core.chats.CallSummary
import org.example.app.core.chats.Contact

/** A call the phone shows. */
data class CallInfo(val callId: String, val contact: Contact, val video: Boolean)

/**
 * Shows calls on the phone: Telecom ([org.example.app.calls.android.telecom.TelecomCallController]) or, where
 * Telecom refuses, a plain foreground service and notification
 * ([org.example.app.calls.android.telecom.PlainCallController]). Main thread or any thread; never blocks.
 */
interface CallController {
    /** A ringing call. Throws when the platform refuses it. */
    fun reportIncoming(call: CallInfo)
    fun reportOutgoing(call: CallInfo)

    /** The user answered (callee) or the call is being set up (caller): the microphone, and the camera for video, are in use. */
    fun reportAnswered(callId: String, video: Boolean)
    fun reportActive(callId: String)
    fun reportEnded(callId: String, reason: CallEndReason)

    /**
     * A call that never connected ended (declined, or an outgoing ring cancelled): the ringing, notification and Telecom
     * call end at once, but the call service (which keeps the process alive for the decline or hang-up still being sent)
     * is left. [reportEnded] follows when that settles.
     */
    fun reportRingEnded(callId: String, reason: CallEndReason) = reportEnded(callId, reason)

    /** A call that ended before this device could ring: a "Missed call" notice. */
    fun reportMissed(call: CallInfo)

    /**
     * Where this call's sound goes (earpiece, speaker, headset, Bluetooth), done the way this controller shows the
     * call: through Telecom, or through `AudioManager`. Asked once when the call's audio starts.
     */
    fun audioRouter(callId: String): AudioRouter = NoAudioRouter
}

/** Who an account is to this device. Only a contact that is not blocked rings. */
class CallPeer(val contact: Contact, val isContact: Boolean, val isBlocked: Boolean)

fun interface CallPeers {
    /** Null for an account this device knows nothing about. */
    fun peer(accountId: String): CallPeer?
}

/** Writes the call into the chat (`ChatStore.recordCall`). */
fun interface CallHistory {
    fun record(summary: CallSummary, contactId: String, outgoing: Boolean)
}
