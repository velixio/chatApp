package org.example.app.calls.session

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.withTimeoutOrNull
import org.example.app.contracts.ServerException
import org.example.app.core.calls.CallEndReason

/** A frame waiting to go to the server, with the call it belongs to and its sealed payload (null for a hang-up). */
class OutFrame(val callID: String, val frame: CallEffect.SendFrame, val sealed: ByteArray? = null)

/** The frames that end a call on the server: they go first and are sent again when they fail. */
fun isClosing(type: String): Boolean = type == CallFrame.HANGUP || type == CallFrame.DECLINE

/**
 * The call frames waiting for the socket, in order (all but the invite, which goes beside the media setup). A hang-up
 * goes ahead of everything of its call: the offers, candidates and restarts still queued no longer matter once the
 * call is over, and each of them could hold the hang-up back for up to 10 s. A second hang-up for the same call is
 * dropped. Pure; the engine's pump takes frames with [poll]. Thread-safe.
 */
class OutboundQueue {
    private val frames = ArrayDeque<OutFrame>()
    private var pumping = false

    /** Adds [item]; true when the caller must start the pump. */
    @Synchronized fun offer(item: OutFrame): Boolean {
        val closingQueued = frames.any { it.callID == item.callID && isClosing(it.frame.type) }
        if (closingQueued) return false // nothing follows a hang-up or decline of its call, and a second one is not needed
        if (isClosing(item.frame.type)) {
            frames.removeAll { it.callID == item.callID }
            frames.addFirst(item)
        } else {
            frames.addLast(item)
        }
        if (pumping) return false
        pumping = true
        return true
    }

    /** The next frame, or null when the queue is empty (the pump then stops: the next [offer] says to start it again). */
    @Synchronized fun poll(): OutFrame? {
        val next = frames.removeFirstOrNull()
        if (next == null) pumping = false
        return next
    }
}

/**
 * Sends a hang-up, and sends it again when the socket is back, for at most [BUDGET_MS] in total. A hang-up the server
 * already knows about is harmless: the server answers an ended call with an error, changes nothing and tells nobody
 * (server/internal/calls: `Call.Hangup` returns ErrWrongState), and a peer that already ended ignores it.
 */
object HangupDelivery {
    const val BUDGET_MS = 10_000L
    /** Least wait between two attempts, so a socket that says "connected" but refuses is not hammered. */
    const val PAUSE_MS = 500L
    /** One try is cut off after this long, so a silently dead socket gets several tries inside the budget. */
    const val ATTEMPT_MS = 3_000L

    sealed interface Result {
        /** The server took the hang-up, or answered it (it knows the call is over). */
        data class Done(val attempts: Int, val ms: Long) : Result
        data class GaveUp(val attempts: Int, val error: Throwable?) : Result
    }

    /** A failure of the connection, not an answer of the server: only these are tried again. */
    fun isLostConnection(e: Throwable): Boolean =
        e !is ServerException || e.code == "network" || e.code == "timeout"

    suspend fun deliver(
        nowMs: () -> Long,
        send: suspend () -> Unit,
        /** Returns when the socket is connected again. */
        awaitConnected: suspend () -> Unit,
        onRetry: (attempt: Int, error: Throwable) -> Unit = { _, _ -> },
    ): Result {
        val start = nowMs()
        var attempts = 0
        var last: Throwable? = null
        val result: Result.Done? = withTimeoutOrNull(BUDGET_MS) {
            var done: Result.Done? = null
            while (done == null) {
                attempts += 1
                try {
                    if (withTimeoutOrNull(ATTEMPT_MS) { send() } == null) throw ServerException(0, "timeout", null, null)
                    done = Result.Done(attempts, nowMs() - start)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    if (!isLostConnection(e)) {
                        done = Result.Done(attempts, nowMs() - start)
                    } else {
                        last = e
                        onRetry(attempts, e)
                    }
                }
                if (done == null) {
                    awaitConnected()
                    delay(PAUSE_MS)
                }
            }
            done
        }
        return result ?: Result.GaveUp(attempts, last)
    }
}

/** Who ended the call, for the `calls.end` line. */
enum class EndedBy(val word: String) { Local("local"), Remote("remote"), Timeout("timeout") }

/**
 * [toldServer] is whether this device sent the server a hang-up or decline when it ended the call. A call ended by a
 * deadline (connection lost, a ring nobody answered) is a timeout; one ended by this device's own action or failure
 * is local; the rest came from the server.
 */
fun endedBy(reason: CallEndReason, toldServer: Boolean): EndedBy = when (reason) {
    CallEndReason.ConnectionLost -> EndedBy.Timeout
    CallEndReason.Missed -> if (toldServer) EndedBy.Timeout else EndedBy.Remote
    CallEndReason.Failed, CallEndReason.Unavailable, CallEndReason.AccountSuspended -> EndedBy.Local
    CallEndReason.HungUp, CallEndReason.Declined -> if (toldServer) EndedBy.Local else EndedBy.Remote
    CallEndReason.AnsweredElsewhere -> EndedBy.Remote
}
