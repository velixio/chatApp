package org.example.app.messaging.send

import java.util.Locale
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.withContext
import org.example.app.contracts.DeliveryApi
import org.example.app.contracts.Encrypted
import org.example.app.contracts.GroupId
import org.example.app.contracts.MlsEngine
import org.example.app.contracts.ServerException
import org.example.app.core.groups.ChatID
import org.example.app.core.people.Expiry
import org.example.app.messaging.content.ContentCodec
import org.example.app.messaging.content.ContentEnvelope
import org.example.app.messaging.content.ReceiptKind
import org.example.app.messaging.content.TextLimit
import org.example.app.messaging.crypto.EscrowException
import org.example.app.messaging.ports.Clock
import org.example.app.messaging.ports.ConversationMode
import org.example.app.messaging.ports.ConversationRecord
import org.example.app.core.log.AppLog
import org.example.app.core.log.LogField
import org.example.app.core.log.LogKind
import org.example.app.core.log.LogOp
import org.example.app.messaging.ports.MessageRecord
import org.example.app.messaging.ports.MlsLock
import org.example.app.messaging.ports.OutboxRecord
import org.example.app.messaging.ports.Repository
import org.example.app.messaging.sync.ConversationManager
import org.example.app.messaging.sync.EscrowSealer
import org.example.app.messaging.sync.LocalDevice
import org.example.app.messaging.sync.ModePin
import org.example.app.messaging.sync.SyncException

/** The ciphertext an earlier attempt made for a queued envelope, the conversation it was made for and its epoch. */
class StoredCiphertext(val conversationId: String, val epoch: Long, val ciphertext: ByteArray)

/** Why a send did not happen. */
sealed class OutboxError(message: String) : Exception(message) {
    /** A network or server problem; trying again later may work. */
    object Retryable : OutboxError("retryable")
    /** The account is suspended on the server: "not now", never "no". Held without using up an attempt. */
    object Suspended : OutboxError("suspended")
    /** `innerMode` is not known yet and the server is server-readable (Design 18). */
    object WaitingForMode : OutboxError("waitingForMode")
    /** The pinned mode and the server's mode disagree so that sending must stop. */
    object ModeMismatch : OutboxError("modeMismatch")
    /** The server refused the message with this error code. */
    class Rejected(val code: String) : OutboxError("rejected:$code")
    /** The escrow copy could not be made (no key, a refused key, no sealer). */
    object EscrowFailed : OutboxError("escrowFailed")
}

/** Sends content that is not stored locally (receipts, edits, reactions). */
interface ControlSender {
    /** Throws [OutboxError] when the message could not be sent (nothing is queued). */
    suspend fun sendControl(chatId: String, make: (id: String, at: Long) -> ContentEnvelope)
}

/**
 * The send queue (Design 3, 6, 18): one outbox row per stored message, retried with backoff. Port of the iPhone
 * `Outbox`. A queued message is encrypted once per epoch (the ciphertext is kept on its outbox row) and every attempt posts with the envelope ID as `clientMsgId`, so a retry (also after a
 * kill between the server's answer and the local write) is idempotent on the server. Never logs content, only IDs.
 *
 * Crash points: the message row and the outbox row are one transaction, and the outbox row is removed only after the
 * server accepted the post. A kill before the post leaves the row for the next flush; a kill after the post but before
 * the local write posts the same `clientMsgId` again, which the server answers without storing a second copy.
 *
 * Locking: the encrypt runs under the [MlsLock], not cancellable; the escrow seal and the post do not (they may use
 * the network). A pending commit is never touched here.
 *
 * @param escrow seals the escrow copy of a server-readable chat; null makes such a send fail with
 *   [OutboxError.EscrowFailed] before anything is encrypted.
 * @param syncOnce `InboxProcessor.sync`, run after a `stale_epoch` so the next try starts from the current epoch.
 * @param readReceiptsEnabled the Read receipts switch, asked when a queued read receipt is about to be sent; a read
 *   receipt found with the switch off is dropped (not held). Required so that wiring cannot forget it.
 * @param onEscrowRejected drops the cached escrow key when the server refuses a copy.
 */
class Outbox(
    val me: LocalDevice,
    private val mls: MlsEngine,
    private val server: DeliveryApi,
    private val repo: Repository,
    private val lock: MlsLock,
    private val clock: Clock,
    private val conversations: ConversationManager,
    private val escrow: EscrowSealer?,
    private val syncOnce: suspend () -> Unit,
    private val readReceiptsEnabled: () -> Boolean,
    /** How many inbox fetches in this process the server has answered (`InboxProcessor.okSyncs`). */
    private val syncOk: () -> Long = { 0L },
    /** True while the account is suspended (the client's own signal, the one its 60 s gate uses). */
    private val accountSuspended: () -> Boolean = { false },
    private val fold: (String) -> String = { it.lowercase(Locale.ROOT) },
    private val onEscrowRejected: () -> Unit = {},
    /** Called with the conversation's server ID after a send whose answer lists `missingDevices`. Must not block. */
    private val onMissingDevices: (String) -> Unit = {},
    private val log: (String) -> Unit = {},
) : ControlSender {
    private val flushing = Mutex()

    /** [syncOk] when each row was queued in this process; a row from an earlier process counts from 0. */
    private val queuedAtSync = java.util.concurrent.ConcurrentHashMap<String, Long>()
    /** [syncOk] when the account was last seen suspended: a sync must answer after that too. */
    @Volatile private var suspendedAtSync = 0L

    // Queue

    /** Drops the remembered sync count of rows that left the outbox outside [flush] (cancelled, swept, chat removed). */
    fun forget(ids: Collection<String>) {
        for (id in ids) queuedAtSync.remove(id)
    }

    internal fun remembers(id: String): Boolean = queuedAtSync.containsKey(id)

    /**
     * Stores the message as `sending` and adds its outbox row, in one transaction. Text is cut at 4096 grapheme
     * clusters here, the last place before it leaves. Throws [IllegalArgumentException] over the 64 KiB backstop.
     */
    fun enqueue(envelope: ContentEnvelope, chatId: String) {
        val now = clock.now()
        val limited = if (envelope is ContentEnvelope.Text) envelope.copy(t = TextLimit.truncate(envelope.t)) else envelope
        require(!limited.isPlaceholder()) { "an attachment without an uploaded id is never queued" }
        // A caption follows the text-message rule: too long is refused here, never cut.
        val caption = when (limited) { is ContentEnvelope.Photo -> limited.c; is ContentEnvelope.File -> limited.c; else -> null }
        require(caption == null || TextLimit.truncate(caption) == caption) { "caption over the text limit" }
        val data = ContentCodec.encode(limited)
        val (text, reply) = when (limited) {
            is ContentEnvelope.Text -> limited.t to limited.r
            is ContentEnvelope.Photo -> limited.c.orEmpty() to limited.r
            is ContentEnvelope.Voice -> "" to limited.r
            is ContentEnvelope.Poll -> (listOf(limited.question) + limited.options.map { it.text }).joinToString(" ") to null
            is ContentEnvelope.File -> listOfNotNull(limited.name, limited.c).joinToString(" ") to limited.r
            else -> "" to null
        }
        val message = MessageRecord(
            id = limited.id, chatId = chatId, conversationId = null, senderAccount = me.accountId, senderDevice = me.deviceId,
            sentAt = limited.at, receivedAt = now, envelope = data, status = "sending", replyTo = reply, folded = fold(text),
            expiresAt = expiryOf(limited), caption = caption,
            linkPreview = (limited as? ContentEnvelope.Text)?.lp?.let(ContentCodec::linkPreviewJson),
        )
        queuedAtSync[limited.id] = syncOk()
        repo.enqueueSend(message, OutboxRecord(limited.id, chatId, data, 0, now))
        AppLog.ok(LogOp.SendQueued, LogField.id(limited.id))
    }

    /**
     * Queues a control message (edit, delete, reaction, receipt) in the chat's queue, so it stays behind the messages
     * queued before it, is retried like a message and survives a restart. It has no message row: the outbox row's ID
     * is the envelope ID.
     */
    fun enqueueControl(chatId: String, make: (id: String, at: Long) -> ContentEnvelope) {
        val now = clock.now()
        val envelope = make(UUID.randomUUID().toString().lowercase(), now)
        val limited = if (envelope is ContentEnvelope.Edit) envelope.copy(t = TextLimit.truncate(envelope.t)) else envelope
        queuedAtSync[limited.id] = syncOk()
        repo.enqueue(OutboxRecord(limited.id, chatId, ContentCodec.encode(limited), 0, now))
    }

    /** Manual retry of a failed message: it goes to the END of its chat's queue. False when it is not a failed message. */
    fun retry(messageId: String): Boolean {
        // A row still holding the placeholder of an attachment that has not uploaded must never go out as it is.
        val stored = repo.message(messageId)?.let { ContentCodec.decode(it.envelope) }
        if (stored != null && stored.isPlaceholder()) return false
        if (!repo.requeueSend(messageId, clock.now())) return false
        queuedAtSync[messageId] = syncOk() // a retry starts again: an earlier answer says nothing about it
        return true
    }

    /** `at + ttl` of a content message, null for everything else. */
    private fun expiryOf(e: ContentEnvelope): Long? = when (e) {
        is ContentEnvelope.Text -> Expiry.expiresAt(e.at, e.ttl?.toLong())
        is ContentEnvelope.Photo -> Expiry.expiresAt(e.at, e.ttl?.toLong())
        is ContentEnvelope.Voice -> Expiry.expiresAt(e.at, e.ttl?.toLong())
        is ContentEnvelope.File -> Expiry.expiresAt(e.at, e.ttl?.toLong())
        else -> null
    }

    private fun ContentEnvelope.isPlaceholder(): Boolean = when (this) {
        is ContentEnvelope.Photo -> a.id.isEmpty()
        is ContentEnvelope.Voice -> a.id.isEmpty()
        is ContentEnvelope.File -> a.id.isEmpty()
        else -> false
    }

    /**
     * Sends what is due. Only the oldest queued row of a chat is eligible, so a newer message never overtakes an older
     * one that is waiting or backing off, in this flush or a later one. Throws when the queue cannot be read; an error
     * recording one result is remembered, the other chats go on, and the first such error is rethrown at the end.
     */
    suspend fun flush() {
        if (!flushing.tryLock()) return
        try {
            val blocked = HashSet<String>()
            var firstError: Exception? = null
            var progressed = true
            while (progressed) {
                progressed = false
                for (item in repo.dueOutboxHeads(clock.now())) {
                    if (item.chatId in blocked) continue
                    try {
                        if (process(item)) {
                            queuedAtSync.remove(item.messageId)
                            progressed = true
                        } else blocked += item.chatId
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        blocked += item.chatId
                        if (firstError == null) firstError = e
                    }
                }
            }
            firstError?.let { throw it }
        } finally {
            flushing.unlock()
        }
    }

    /** Returns true when the head left the queue (sent or failed). */
    private suspend fun process(item: OutboxRecord): Boolean {
        // ContentCodec.decode never throws: undecodable bytes give ContentEnvelope.Unknown (at = 0), which the age check
        // below drops.
        val envelope = ContentCodec.decode(item.envelope)
        // A read receipt found with the switch off (also when another device turned it off through sync) is dropped,
        // not held: holding it would send it later and block the chat's queue.
        if (envelope is ContentEnvelope.Receipt && envelope.s == ReceiptKind.Read && !readReceiptsEnabled()) {
            repo.removeOutbox(item.messageId)
            return true
        }
        // A message that has already expired never leaves: the sweep removes its row, and the server would refuse the time.
        if (Expiry.isExpired(expiryOf(envelope), clock.now())) {
            repo.completeSend(item.messageId, "failed") // the row stays until the sweep removes it; the outbox entry goes

            return true
        }
        // A control message has no message row; its envelope time is when it was queued.
        val queuedAt = repo.message(item.messageId)?.receivedAt ?: envelope.at
        val stored = if (item.ciphertext != null && item.cipherEpoch != null && item.cipherConversation != null) StoredCiphertext(item.cipherConversation, item.cipherEpoch, item.ciphertext) else null
        return when (attempt(envelope, item.chatId, item.messageId, stored)) {
            Outcome.Sent -> true.also {
                repo.completeSend(item.messageId, "sent")
                AppLog.ok(LogOp.SendSent, LogField.id(item.messageId), LogField.ms(clock.now() - queuedAt))
            }
            Outcome.Failed -> true.also {
                repo.completeSend(item.messageId, "failed")
                AppLog.fail(LogOp.SendFailed, LogField.id(item.messageId), LogField.attempt(item.attempts + 1))
            }
            Outcome.Waiting -> { // a suspended answer
                suspendedAtSync = syncOk()
                false
            }
            Outcome.WaitingForMode -> {
                // The chat's mode has not arrived: held, but not for ever. It fails by age only when the server has
                // answered an inbox fetch since the row was queued (and since the account was last suspended), so
                // that "the mode message is not there" is something the server said and not a guess; never while
                // the account is suspended, when nothing can arrive.
                val synced = syncOk()
                if (accountSuspended()) {
                    suspendedAtSync = synced
                } else if (clock.now() - queuedAt > MAX_AGE_MS && synced > maxOf(queuedAtSync[item.messageId] ?: 0L, suspendedAtSync)) {
                    repo.completeSend(item.messageId, "failed")
                    AppLog.fail(LogOp.SendGaveUp, LogField.id(item.messageId), LogField.ms(clock.now() - queuedAt))
                    return true
                }
                false
            }
            Outcome.Retry -> {
                // The age limit is applied here, after an attempt that answered with a retryable error that is not a
                // suspended one: a row never fails by age before a request has gone out for it in this run.
                if (item.attempts + 1 >= MAX_ATTEMPTS || clock.now() - queuedAt > MAX_AGE_MS) {
                    repo.completeSend(item.messageId, "failed")
                    AppLog.fail(LogOp.SendGaveUp, LogField.id(item.messageId), LogField.attempt(item.attempts + 1), LogField.ms(clock.now() - queuedAt))
                    return true
                }
                val delaySeconds = minOf(1L shl minOf(item.attempts, 20), 300L)
                repo.bumpOutbox(item.messageId, clock.now() + delaySeconds * 1000)
                AppLog.retry(LogOp.SendRetry, LogField.id(item.messageId), LogField.attempt(item.attempts + 1), LogField.waitMs(delaySeconds * 1000))
                false
            }
        }
    }

    /** Not stored, sent now through the chat's preferred conversation. Throws [OutboxError]. */
    override suspend fun sendControl(chatId: String, make: (id: String, at: Long) -> ContentEnvelope) {
        val envelope = make(UUID.randomUUID().toString().lowercase(), clock.now())
        val conversation = try {
            conversations.preferredConversation(chatId)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            throw retryOrPause(e)
        }
        send(envelope, conversation)
    }

    // Sending

    private enum class Outcome { Sent, Failed, Waiting, WaitingForMode, Retry }

    private suspend fun attempt(envelope: ContentEnvelope, chatId: String, rowId: String, stored: StoredCiphertext?): Outcome = try {
        send(envelope, conversations.preferredConversation(chatId), stored) { conversationId, e -> repo.storeCiphertext(rowId, conversationId, e.epoch, e.ciphertext) }
        Outcome.Sent
    } catch (e: OutboxError) {
        when (e) {
            OutboxError.Retryable -> Outcome.Retry
            OutboxError.WaitingForMode -> Outcome.WaitingForMode
            OutboxError.Suspended -> Outcome.Waiting
            OutboxError.ModeMismatch, OutboxError.EscrowFailed, is OutboxError.Rejected -> Outcome.Failed
        }
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        if (retryOrPause(e) == OutboxError.Suspended) Outcome.Waiting else Outcome.Retry
    }

    private fun retryOrPause(e: Throwable): OutboxError = if (e is ServerException && e.suspended) OutboxError.Suspended else OutboxError.Retryable

    private sealed interface Plan {
        data object Waiting : Plan
        data object Fail : Plan
        data class Send(val escrow: Boolean, val mismatch: Boolean) : Plan
    }

    /** Design 18: the pinned inner mode against the server's mode (docs/protocol/escrow.md). */
    private fun plan(inner: String?, server: String): Plan = when {
        inner == ConversationMode.SERVER_READABLE && server == ConversationMode.SERVER_READABLE -> Plan.Send(escrow = true, mismatch = false)
        inner == ConversationMode.E2EE && server == ConversationMode.E2EE -> Plan.Send(escrow = false, mismatch = false)
        inner == ConversationMode.E2EE -> Plan.Fail
        inner == ConversationMode.SERVER_READABLE -> Plan.Send(escrow = false, mismatch = true)
        server == ConversationMode.E2EE -> Plan.Send(escrow = false, mismatch = false)
        else -> Plan.Waiting
    }

    /**
     * Encrypts, adds the escrow copy when Design 18 says so, and posts. Throws [OutboxError]. The envelope ID is the
     * `clientMsgId`, so calling it again for the same envelope is idempotent on the server.
     *
     * Every encrypt advances this device's MLS generation and a receiver skips at most 1,024 of them, so a ciphertext
     * is made once per conversation and epoch: [stored] (what an earlier attempt made for this same envelope) is posted again while
     * the same conversation is chosen and the group is still in the epoch it was made in (the epoch number alone cannot
     * tell two conversations with one peer apart); otherwise it is dropped and the envelope is
     * encrypted afresh. [onEncrypted] is called with each new ciphertext, under the lock and before the post, to keep
     * it for the next attempt. A caller without a row (`sendControl`) passes neither.
     *
     * A `stale_epoch` reads the inbox and tries once more. `escrow_required` and `escrow_forbidden` refresh the server's
     * mode with `GET /v1/conversations/{id}`, decide again by the table and try once more; that cannot make an
     * `e2ee`-pinned conversation send escrow.
     */
    suspend fun send(
        envelope: ContentEnvelope, start: ConversationRecord, stored: StoredCiphertext? = null, onEncrypted: (conversationId: String, Encrypted) -> Unit = { _, _ -> },
    ) {
        var conversation = start
        var reusable = stored
        var staleRetried = false
        var modeRetried = false
        var peerRetried = false
        val plaintext = try {
            ContentCodec.encode(envelope)
        } catch (_: IllegalArgumentException) {
            throw OutboxError.Rejected("too_large")
        }
        while (true) {
            val escrowWanted = when (val p = plan(conversation.innerMode, conversation.mode)) {
                Plan.Waiting -> throw OutboxError.WaitingForMode
                Plan.Fail -> {
                    noteMismatch(conversation, paused = true)
                    throw OutboxError.ModeMismatch
                }
                is Plan.Send -> {
                    if (p.mismatch) noteMismatch(conversation, paused = false)
                    p.escrow
                }
            }
            // Checked before encrypting, so a missing sealer does not advance the ratchet.
            val sealer = if (escrowWanted) escrow ?: throw OutboxError.EscrowFailed else null

            val group = GroupId(conversation.groupId)
            val encrypted = try {
                withContext(NonCancellable) {
                    lock.withLock {
                        // The epoch is read under the same lock as the encrypt, so a commit cannot slip in between.
                        reusable?.takeIf { it.conversationId == conversation.serverId && it.epoch == mls.epoch(group) }?.let { Encrypted(it.ciphertext, it.epoch) }
                            ?: mls.encrypt(plaintext, group).also { reusable = StoredCiphertext(conversation.serverId, it.epoch, it.ciphertext); onEncrypted(conversation.serverId, it) }
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                AppLog.retry(LogOp.CryptoEncrypt, LogField.err(e))
                throw OutboxError.Retryable
            }
            val escrowCopy = try {
                sealer?.seal(plaintext, envelope.at, conversation.serverId)
            } catch (e: CancellationException) {
                throw e
            } catch (_: SyncException.EscrowKeyUnavailable) {
                throw OutboxError.EscrowFailed
            } catch (_: EscrowException) {
                throw OutboxError.EscrowFailed
            } catch (_: Exception) {
                throw OutboxError.Retryable
            }

            try {
                // The server refuses an expiry over 366 days ahead: a max ttl with an `at` a little ahead is held just under it.
                val expiresAt = expiryOf(envelope)?.let { minOf(it, clock.now() + MAX_EXPIRY_AHEAD_MS) }
                // Without an expiry the five-argument call is used, exactly as before this existed.
                val posted = server.postMessageReport(conversation.serverId, encrypted.epoch, encrypted.ciphertext, escrowCopy, envelope.id, expiresAt)
                val seq = posted.seq
                // The send went through; the server says some devices of members are not in the group yet: fix it now.
                if (posted.missingDevices.isNotEmpty()) {
                    try { onMissingDevices(conversation.serverId) } catch (e: CancellationException) { throw e } catch (_: Exception) { }
                }
                // The server's `delivered` event names this message by conversation and seq. A failed note must not fail a sent message.
                try {
                    SentSeqs.record(repo, conversation.serverId, seq, envelope.id)
                } catch (e: CancellationException) {
                    throw e
                } catch (_: Exception) {
                    // The event's client message ID is the fallback.
                }
                return
            } catch (e: CancellationException) {
                throw e
            } catch (e: ServerException) {
                when {
                    e.code == "stale_epoch" && !staleRetried -> {
                        staleRetried = true
                        conversation = try {
                            syncOnce()
                            repo.conversation(conversation.serverId) ?: conversation
                        } catch (c: CancellationException) {
                            throw c
                        } catch (x: Exception) {
                            throw retryOrPause(x)
                        }
                    }
                    e.code == "stale_epoch" -> throw OutboxError.Retryable
                    // The peer has no device left in this 1:1 conversation: it is dead for sending. Mark it inactive and
                    // go once through the normal choice, which creates a new conversation when none is left. A second
                    // refusal falls to the `else` branch below (409 is not transient: the message fails).
                    e.code == "no_peer_device" && !peerRetried && !ChatID.isGroup(conversation.chatId) -> {
                        peerRetried = true
                        conversation = try {
                            repo.deactivateConversation(conversation.serverId)
                            conversations.preferredConversation(conversation.chatId)
                        } catch (c: CancellationException) {
                            throw c
                        } catch (x: Exception) {
                            throw retryOrPause(x)
                        }
                    }
                    e.code == "escrow_required" || e.code == "escrow_forbidden" -> {
                        if (modeRetried) {
                            noteMismatch(conversation, paused = false)
                            throw OutboxError.Rejected(e.code)
                        }
                        modeRetried = true
                        onEscrowRejected()
                        conversation = try {
                            val fresh = server.conversation(conversation.serverId)
                            repo.setServerMode(conversation.serverId, fresh.mode)
                            repo.conversation(conversation.serverId) ?: conversation
                        } catch (c: CancellationException) {
                            throw c
                        } catch (x: Exception) {
                            throw retryOrPause(x)
                        }
                    }
                    else -> {
                        if (e.suspended) throw OutboxError.Suspended
                        val transient = e.status == 0 || e.status >= 500 || e.status == 429 || e.status == 408 || e.status == 401
                        if (transient) AppLog.retry(LogOp.SendRetry, LogField.id(envelope.id), LogField.code(e.status)) else AppLog.fail(LogOp.SendFailed, LogField.id(envelope.id), LogField.code(e.status))
                        throw if (transient) OutboxError.Retryable else OutboxError.Rejected(e.code)
                    }
                }
            } catch (_: Exception) {
                throw OutboxError.Retryable
            }
        }
    }

    /**
     * Flags the conversation once; logs the conversation ID only. [paused] adds the one "messages paused" line (the
     * only case that stops sending is a pinned `e2ee` against a server that says `server_readable`).
     */
    private fun noteMismatch(conversation: ConversationRecord, paused: Boolean) {
        val current = repo.conversation(conversation.serverId) ?: conversation
        if (!current.modeMismatch) {
            repo.flagModeMismatch(current.serverId)
            AppLog.retry(LogOp.SyncParked, LogField.reason(LogKind.ModeMismatch))
            log("mode_mismatch conversation=${current.serverId}")
        }
        if (paused) ModePin.addPausedLine(repo, current, clock.now())
    }

    companion object {
        /** A queued message that failed this many attempts, or sat in the queue this long, is marked `failed`. */
        const val MAX_ATTEMPTS = 10
        const val MAX_AGE_MS = 24L * 3600 * 1000
        /** 366 days less a minute: the server's limit with room for clock drift. */
        const val MAX_EXPIRY_AHEAD_MS = 366L * 86_400_000 - 60_000
    }
}
