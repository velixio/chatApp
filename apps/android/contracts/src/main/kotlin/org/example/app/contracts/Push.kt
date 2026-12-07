package org.example.app.contracts

sealed interface NotificationOutcome {
    object Nothing : NotificationOutcome

    /** Shows "[App]", "New message". */
    object Generic : NotificationOutcome
    /** [expiresAtMs]: when the message disappears (epoch ms), so its notification does not outlive it; null when it stays. */
    class Message(val chatId: String, val senderName: String, val preview: String, val expiresAtMs: Long? = null) : NotificationOutcome

    /** Shows "Message request". */
    class Request(val chatId: String) : NotificationOutcome
    class NewOwnDevice(val deviceName: String?) : NotificationOutcome

    /** The push payload was empty. */
    object FetchInbox : NotificationOutcome
}

sealed interface RingOutcome {
    class Ring(val callId: String, val fromAccountId: String, val callerName: String, val video: Boolean) : RingOutcome

    /** A stranger called: no ring. */
    class SilentMissed(val callId: String, val fromAccountId: String) : RingOutcome

    /** The call ended or was cancelled before it was answered: no ring, a "Missed call" for that chat. */
    class MissedBeforeAnswer(val callId: String, val chatId: String, val callerName: String) : RingOutcome

    /** Show nothing at all: the call is already over (answered or declined on another device), or the caller is blocked. */
    object Ignore : RingOutcome

    /** The ring could not be opened or read. */
    object Drop : RingOutcome
}

interface PushPayloadHandler {
    /** Implemented by `:messaging` (D7). */
    suspend fun onMessagePush(padded: ByteArray): NotificationOutcome

    /** Implemented by `:messaging` (D7). */
    suspend fun onCallPush(padded: ByteArray): RingOutcome

    /**
     * Called by the dispatcher after [onMessagePush] returned and `MlsGate` was released, still inside the push
     * handling: the place for network work the push path may not do (the delivered receipts). Must not throw.
     */
    suspend fun afterMessagePush() {}
}
