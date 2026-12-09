package org.example.app.messaging.sync

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.example.app.contracts.DeliveryApi
import org.example.app.contracts.GroupId
import org.example.app.contracts.InboxItem
import org.example.app.contracts.Incoming
import org.example.app.contracts.MemberKey
import org.example.app.contracts.MembersEvent
import org.example.app.contracts.DevicesChangedEvent
import org.example.app.contracts.devicesChangedEvent
import org.example.app.contracts.membersEvent
import org.example.app.contracts.MlsEngine
import org.example.app.contracts.MlsException
import org.example.app.contracts.ReceivedRef
import org.example.app.contracts.ServerException
import org.example.app.core.log.AppLog
import org.example.app.core.log.LogField
import org.example.app.core.log.LogKind
import org.example.app.core.log.LogOp
import org.example.app.messaging.ports.Clock
import org.example.app.messaging.ports.ConversationMode
import org.example.app.messaging.ports.GroupMemberRecord
import org.example.app.messaging.ports.GroupStoreRules
import org.example.app.messaging.ports.MlsLock
import org.example.app.messaging.ports.PayloadHash
import org.example.app.messaging.ports.RawInboxRecord
import org.example.app.messaging.ports.Repository

/**
 * Raw-first inbox pipeline (Design 11, 12, 17). Port of the iPhone `InboxProcessor`.
 *
 * Fetched items are stored in `inbox_raw` (with the cursor) and acknowledged only after that write. Each raw item is
 * then processed in cursor order: under the [MlsLock], not cancellable, the engine call and one transaction that
 * writes the rows, marks the payload hash processed and deletes the raw row. The lock is never held across a
 * network call. Idempotent: the `processed` table is keyed by the payload's SHA-256 and messages by their ID.
 *
 * MLS M7 seam: today [stage] is `process` (the engine commits its state at once) and [confirm] does nothing, so an
 * accepted result is kept in memory ([accepted]) until its rows are written; a kill in between loses the item (the
 * retry gets a placeholder). With M7 `stage` returns a staged result, the rows are written, then `confirm` merges it;
 * a kill before `confirm` replays the item.
 */
class InboxProcessor(
    private val mls: MlsEngine,
    private val server: DeliveryApi,
    private val repo: Repository,
    private val lock: MlsLock,
    private val clock: Clock,
    private val conversations: ConversationManager,
    private val handler: IncomingHandler,
    private val membership: Membership,
    /** Posts "New device added" after a drain (D5). Null in the notification processor, which shows its own notice. */
    private val notices: OwnDeviceNotices? = null,
) {
    private val fetchSection = Mutex()
    private val drainSection = Mutex()

    /** Results the engine accepted whose rows are not written yet, by cursor (guarded by [drainSection]). */
    private val accepted = HashMap<Long, Incoming>()

    /** Counts for the drain's one summary log line (guarded by [drainSection]). */
    private var batchStored = 0
    private var batchDuplicates = 0

    /** Receives every applied result after its transaction (D5 receipts, D7 call signals and notices). */
    var onApplied: (suspend (AppliedResult) -> Unit)? = null

    /**
     * Receives each `members` item (a group's member list changed) when it is fetched. Such an item has no payload to
     * decrypt: it is never stored raw and never becomes a message. Null drops it. A failing listener loses nothing the
     * server cannot give again: the list and its version are read from `GET /v1/conversations/{id}`.
     */
    var onMembers: (suspend (MembersEvent) -> Unit)? = null

    /**
     * Receives each `devices.changed` item (an account got a new device) when it is fetched. No payload, never stored
     * raw. It must not block: the app starts the contact-device reconcile in its own coroutine. A failing listener loses
     * nothing: the app start and every send ask the server again.
     */
    var onDevicesChanged: (suspend (DevicesChangedEvent) -> Unit)? = null

    /** Receives each drain's results as one batch, before [onApplied] (the delivered receipts: one per chat per batch). */
    var onBatch: (suspend (List<AppliedResult>) -> Unit)? = null

    /** Runs at the start of every drain, outside the locks (the delivered receipts the push path left). Must not throw. */
    var onDrainStart: (suspend () -> Unit)? = null

    /**
     * How many fetches in this process read to the end of the inbox, with everything they brought processed. A message
     * that waits for something the inbox should bring (the chat's mode) may only be given up on after one of these has
     * come after it was queued.
     */
    @Volatile var okSyncs: Long = 0L
        private set

    private sealed interface Step {
        data class Done(val applied: AppliedResult?) : Step
        /** Not processed and not dropped (a busy engine, a failed write, a network error): the raw row stays. */
        data object Stop : Step
        /**
         * Not processed and not dropped, and waiting for something that failed (the list of my own devices): the raw row stays, and
         * so do the later items of the same conversation (they may depend on it); other conversations go on.
         */
        data object Hold : Step
    }

    /**
     * Fetches the inbox from the stored cursor, stores and acknowledges it, then drains. Returns the number of items
     * fetched. [maxItems] stops fetching after exactly that many. Items stored before a failure are still drained.
     */
    suspend fun sync(maxItems: Int = Int.MAX_VALUE): Int {
        val outcome = syncCollecting(maxItems)
        outcome.failure?.let { throw it }
        return outcome.fetched
    }

    /** What one [syncCollecting] did: the items fetched, the results of the drain, and the fetch failure if there was one. */
    class SyncOutcome(val fetched: Int, val results: List<AppliedResult>, val failure: Exception?) {
        /** This run's fetch failed before it stored anything. [results] may still hold rows an earlier run left. */
        val failedOutright: Boolean get() = failure != null && fetched == 0
    }

    /**
     * [sync] that returns the drain's results (for the notification fetch, which shows what is new) instead of
     * throwing a fetch failure: items stored before the failure are still drained and reported.
     */
    suspend fun syncCollecting(maxItems: Int = Int.MAX_VALUE): SyncOutcome {
        var fetched = 0
        var failure: Exception? = null
        var reachedEnd = false
        val startedAt = System.currentTimeMillis()
        fetchSection.withLock {
            try {
                reachedEnd = fetch(maxItems) { fetched = it }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                failure = e
            }
        }
        val fetchFailure = failure
        val fetchMs = LogField.ms(System.currentTimeMillis() - startedAt)
        if (fetchFailure == null) {
            if (fetched > 0) AppLog.ok(LogOp.SyncInboxFetch, LogField.n(fetched), fetchMs)
        } else if (fetchFailure is ServerException) {
            AppLog.fail(LogOp.SyncInboxFetch, LogField.n(fetched), LogField.code(fetchFailure.status), fetchMs)
        } else {
            AppLog.fail(LogOp.SyncInboxFetch, LogField.n(fetched), LogField.err(fetchFailure), fetchMs)
        }
        val results = drain()
        // An answer that says "there is nothing more for this device": the fetch read to the end of the inbox (it was
        // not stopped by its own limit and did not fail), and everything it brought is processed.
        if (failure == null && reachedEnd && repo.rawItems(1).isEmpty()) okSyncs += 1
        return SyncOutcome(fetched, results, failure)
    }

    /** True when the fetch read to the end of the inbox, false when [maxItems] stopped it first. */
    private suspend fun fetch(maxItems: Int, progress: (Int) -> Unit = {}): Boolean {
        var fetched = 0
        while (fetched < maxItems) {
            val page = server.inbox(storedCursor(), minOf(PAGE_SIZE, maxItems - fetched))
            val last = page.items.maxOfOrNull { it.cursor } ?: return true
            // Only an MLS item becomes a raw row. A `members` or `delivered` item has nothing to decrypt: it is an event,
            // and the `delivered` one is applied in the same write as the cursor. Any other kind (one a newer server
            // may send) is acknowledged and ignored, never shown as undecryptable.
            repo.transaction {
                repo.insertRaw(page.items.filter { it.kind in RAW_KINDS }.map(::raw))
                for (item in page.items) if (item.kind == "delivered") handler.applyDelivered(item, repo)
                repo.set(CURSOR_KEY, last.toString().encodeToByteArray())
            }
            // The server counts a message as held only while it is in this device's inbox: report before the ack.
            reportReceived(page.items)
            server.ack(last)
            AppLog.ok(LogOp.SyncAck, LogField.n(page.items.size))
            for (event in page.items.mapNotNull { it.membersEvent() }) {
                try {
                    onMembers?.invoke(event)
                } catch (e: CancellationException) {
                    throw e
                } catch (_: Exception) {
                    // The list is read again from the server by its version; nothing else depends on this item.
                }
            }
            for (event in page.items.mapNotNull { it.devicesChangedEvent() }) {
                try {
                    onDevicesChanged?.invoke(event)
                } catch (e: CancellationException) {
                    throw e
                } catch (_: Exception) {
                }
            }
            fetched += page.items.size
            progress(fetched)
            if (!page.more) return true
        }
        return false
    }

    /**
     * `POST /v1/inbox/received` for the messages from other accounts in [items], at most 100 a call. Best effort: a
     * failure only delays the sender's tick and never holds back the ack.
     */
    private suspend fun reportReceived(items: List<InboxItem>) {
        val refs = items.filter { it.kind == "message" && it.seq != null && it.senderAccountId != conversations.localAccountId }
            .map { ReceivedRef(it.conversationId, it.seq!!) }
        for (batch in refs.chunked(RECEIVED_BATCH)) {
            try {
                server.received(batch)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                // The sender still gets the encrypted receipt.
            }
        }
    }

    /**
     * For the push path, which stores a message from the push itself and leaves it in the server's inbox (the next fetch
     * acks it): reads the waiting items, without storing or acking, and reports the messages from others this device has
     * already stored. Must run outside `MlsGate`. Best effort, never throws.
     */
    suspend fun reportStored() {
        try {
            fetchSection.withLock {
                val page = server.inbox(storedCursor(), PAGE_SIZE)
                reportReceived(page.items.filter { repo.isProcessed(PayloadHash.of(it.payload)) })
            }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            // The next fetch reports them before it acks.
        }
    }

    private fun storedCursor(): Long? = repo.get(CURSOR_KEY)?.decodeToString()?.toLongOrNull()

    /** Processes the raw rows in cursor order. Stops at the first row that fails for a temporary reason. */
    suspend fun drain(): List<AppliedResult> {
        val results = mutableListOf<AppliedResult>()
        val drainStartedAt = System.currentTimeMillis()
        onDrainStart?.invoke()
        releaseHeldOwn()?.let { results += it }
        drainSection.withLock {
            ownDevicesFailed = false
            // Conversations with an item held back this drain: nothing later from them is processed (a later message or commit may
            // depend on the held one), while every other conversation goes on.
            val held = HashSet<String>()
            scan@ while (true) {
                val items = repo.rawItems(PAGE_SIZE)
                if (items.isEmpty()) break
                var progressed = false
                for (raw in items) {
                    if (raw.conversationId in held) continue
                    when (val step = process(raw)) {
                        Step.Stop -> break@scan
                        Step.Hold -> held += raw.conversationId
                        is Step.Done -> { progressed = true; step.applied?.let { results += it } }
                    }
                }
                // Only held rows are left in this page: they wait for the next drain.
                if (!progressed) break
            }
            // One summary line for the whole drain: successes are never logged per message (failures are).
            if (batchStored > 0 || batchDuplicates > 0) {
                AppLog.ok(LogOp.ReceiveBatch, LogField.n(batchStored), LogField.dup(batchDuplicates), LogField.ms(System.currentTimeMillis() - drainStartedAt))
            }
            batchStored = 0
            batchDuplicates = 0
        }
        // Network calls (receipts, the device names) go after the lock and the mutexes are released.
        try {
            notices?.post()
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            // The markers stay; the next drain posts them.
        }
        if (results.isNotEmpty()) onBatch?.invoke(results)
        onApplied?.let { callback -> results.forEach { callback(it) } }
        return results
    }

    private suspend fun process(raw: RawInboxRecord): Step {
        try {
            val hash = PayloadHash.of(raw.payload)
            if (repo.isProcessed(hash)) {
                batchDuplicates += 1
                accepted.remove(raw.cursor)
                repo.deleteRaw(raw.cursor)
                return Step.Done(null)
            }
            if (handler.isEchoedOwnCommit(raw, repo)) {
                accepted.remove(raw.cursor)
                drop(raw, hash)
                return Step.Done(null)
            }
            // A group this account left or was removed from: its later messages and commits are dropped before the
            // engine sees them (a Welcome, which may add this account again, is not).
            if (raw.kind != "welcome" && GroupState.droppedForGone(repo, raw.conversationId)) {
                accepted.remove(raw.cursor)
                drop(raw, hash)
                return Step.Done(null)
            }

            // A Welcome needs the server's mode, fetched before the lock. A failed lookup can be retried while the
            // Welcome is unprocessed; one the server will never answer drops it.
            var serverMode: String? = null
            var group: ConversationManager.GroupJoin? = null
            if (raw.kind == "welcome") {
                try {
                    val info = server.conversation(raw.conversationId)
                    serverMode = info.mode
                    if (info.kind == "group") {
                        when (val decision = GroupJoinCheck.decide(info, conversations.localAccountId, raw.senderAccount, repo)) {
                            is GroupJoinCheck.Decision.Join -> group = decision.join
                            is GroupJoinCheck.Decision.Drop -> {
                                // Not a group this account is in, already joined, or a list that cannot be true: no chat, no placeholder.
                                accepted.remove(raw.cursor)
                                repo.transaction {
                                    if (decision.park != null) handler.park(raw, repo, decision.park)
                                    markAndDelete(raw, hash)
                                }
                                return Step.Done(null)
                            }
                        }
                    }
                } catch (e: ServerException) {
                    if (!ConversationManager.isDefiniteRejection(e.status)) return Step.Stop
                    accepted.remove(raw.cursor)
                    // The server says this account has no such conversation: kept (parked) for the owner, never a "couldn't join" chat.
                    repo.transaction { handler.park(raw, repo, "welcome_lookup_${e.status}"); markAndDelete(raw, hash) }
                    return Step.Done(null)
                }
                // A value outside the allowed set would fail the conversation write on every retry: never guess.
                // Kept and logged, not processed (the owner decides what a newer mode should do).
                if (serverMode !in ConversationMode.all) {
                    repo.transaction { handler.park(raw, repo, "unknown_mode"); markAndDelete(raw, hash) }
                    return Step.Done(null)
                }
            }

            val applied = try {
                lock.withLock { withContext(NonCancellable) { processLocked(raw, hash, serverMode, group) } }
            } catch (need: ListNeeded) {
                // A group message from a sender the stored list does not have: ask the server for the list, once, with the
                // lock released. The decrypted result is kept in [accepted]; a failed lookup leaves the raw row for the next drain.
                if (!fetchList(need.conversationId)) return Step.Stop
                listChecked += raw.cursor
                lock.withLock { withContext(NonCancellable) { processLocked(raw, hash, serverMode, group) } }
            } catch (_: OwnDevicesNeeded) {
                // A message from a leaf of my own account that is not on the stored list of my devices: read the list once, with the
                // lock released. If that fails the raw row stays and the item is tried again by the next drain (nothing is dropped
                // on a stale list); once the list was read, a device still not on it is dropped.
                if (ownDevicesFailed || !fetchOwnDevices()) {
                    ownDevicesFailed = true
                    return Step.Hold
                }
                ownChecked += raw.cursor
                lock.withLock { withContext(NonCancellable) { processLocked(raw, hash, serverMode, group) } }
            }
            listChecked.remove(raw.cursor)
            ownChecked.remove(raw.cursor)
            return Step.Done(applied)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            return Step.Stop
        }
    }

    /** The engine call and its rows. Runs under the lock and is not cancellable. */
    private suspend fun processLocked(raw: RawInboxRecord, hash: ByteArray, serverMode: String?, group: ConversationManager.GroupJoin? = null): AppliedResult? {
        // Another path (the notification processor) may have handled this payload since the check above.
        if (repo.isProcessed(hash)) {
            batchDuplicates += 1
            accepted.remove(raw.cursor)
            repo.deleteRaw(raw.cursor)
            return null
        }
        if (handler.isEchoedOwnCommit(raw, repo)) {
            accepted.remove(raw.cursor)
            drop(raw, hash)
            return null
        }
        val incoming = accepted[raw.cursor] ?: try {
            stage(raw.payload)
        } catch (e: MlsException.Storage) {
            logMlsFailure(raw, e, retry = true)
            throw e // possibly temporary (disk): the raw row stays
        } catch (e: MlsException) {
            logMlsFailure(raw, e, retry = false)
            // Anything else the engine rejects is permanent for this payload. A group's Welcome is only parked: there is no
            // one-to-one chat with its sender to show "couldn't open".
            repo.transaction {
                if (raw.kind == "welcome" && group != null) handler.park(raw, repo, "mls_error") else placeholderOrPark(raw, "mls_error")
                markAndDelete(raw, hash)
            }
            return null
        }
        accepted[raw.cursor] = incoming
        if (raw.cursor !in listChecked) handler.unlistedGroupConversation(incoming, repo)?.let { throw ListNeeded(it) }
        if (raw.cursor !in ownChecked && handler.ownDeviceUnknown(incoming, repo)) throw OwnDevicesNeeded()

        val result: AppliedResult?
        if (incoming is Incoming.Joined) {
            // Never guess the mode (Design 18). A Welcome the server labelled otherwise has no server mode.
            // A failure that will not go away (see [isPermanentJoinFailure]) must not hold up every other chat: the
            // item is parked with a "couldn't open this chat" placeholder and the queue moves on. Anything else (a
            // storage or database error, an unknown error) may be temporary: the raw row stays, the accepted result
            // is kept, and the next drain retries.
            var failure: String? = if (serverMode == null) "not_welcome" else null
            val plan = if (serverMode == null) null else try {
                conversations.planJoin(incoming.group, raw.conversationId, serverMode, raw.senderAccount, group)
            } catch (e: Exception) {
                val name = e.javaClass.simpleName.ifEmpty { "error" }
                if (isPermanentJoinFailure(e)) AppLog.fail(LogOp.CryptoGroupJoin, LogField.err(e)) else AppLog.retry(LogOp.CryptoGroupJoin, LogField.err(e))
                if (isPermanentJoinFailure(e)) {
                    failure = name
                } else {
                    // Temporary as far as we can tell: retried, but not forever. The count is stored, so it survives
                    // a restart; the fifth failed drain of the same item parks it like a permanent failure.
                    val tries = failCount(raw.cursor) + 1
                    if (tries < MAX_JOIN_TRIES) {
                        repo.set(failKey(raw.cursor), tries.toString().encodeToByteArray())
                        throw e
                    }
                    failure = "retries_exhausted:$name"
                }
                null
            }
            result = repo.transaction {
                if (!repo.markProcessed(hash, clock.now())) return@transaction null.also { repo.deleteRaw(raw.cursor) }
                repo.deleteRaw(raw.cursor)
                if (plan == null) {
                    handler.park(raw, repo, "join_failed:$failure")
                    if (group == null) handler.storeJoinFailed(raw, repo)
                    return@transaction null
                }
                if (failCount(raw.cursor) != 0) repo.set(failKey(raw.cursor), "0".encodeToByteArray())
                plan.store(repo)
                AppLog.ok(LogOp.CryptoGroupJoin)
                handler.apply(incoming, raw, repo, plan.keys)
            }
        } else {
            // The members after a commit. The MLS state has advanced, so the item must not be processed again: a
            // failure flags the conversation instead (no safety number until a read works).
            var unreadable: GroupId? = null
            val keys: List<MemberKey>? = if (incoming is Incoming.Commit && !incoming.removedMe) {
                try { membership.keys(incoming.group) } catch (e: CancellationException) { throw e } catch (_: Exception) { unreadable = incoming.group; null }
            } else null
            result = repo.transaction {
                if (!repo.markProcessed(hash, clock.now())) return@transaction null.also { repo.deleteRaw(raw.cursor) }
                repo.deleteRaw(raw.cursor)
                unreadable?.let { g -> repo.conversationByGroup(g.raw) }?.let { Membership.markUnreadable(it.serverId, repo) }
                handler.apply(incoming, raw, repo, keys)
            }
            if (incoming is Incoming.Commit) AppLog.ok(LogOp.CryptoCommit)
        }
        if (result != null) batchStored += 1
        accepted.remove(raw.cursor)
        confirm(incoming)
        return result
    }

    private fun kindOf(raw: RawInboxRecord): LogKind = when (raw.kind) {
        "message" -> LogKind.Message
        "welcome" -> LogKind.Welcome
        "commit" -> LogKind.Commit
        else -> LogKind.Other
    }

    /** Error kind only (the type name), never key material or message text. */
    private fun logMlsFailure(raw: RawInboxRecord, e: MlsException, retry: Boolean) {
        val op = when {
            e === MlsException.EpochGap -> LogOp.CryptoEpochMismatch
            raw.kind == "welcome" -> LogOp.CryptoGroupJoin
            raw.kind == "commit" -> LogOp.CryptoCommit
            else -> LogOp.ReceiveDecrypt
        }
        if (retry) AppLog.retry(op, LogField.err(e), LogField.kind(kindOf(raw))) else AppLog.fail(op, LogField.err(e), LogField.kind(kindOf(raw)))
    }

    /** Thrown before any row is written: the sender of a group message is not in the stored list. */
    private class ListNeeded(val conversationId: String) : Exception()

    /** Thrown before any row is written: the sender is a leaf of my own account on no device of the stored list. */
    private class OwnDevicesNeeded : Exception()

    /** The list of my devices could not be read in this drain: later items that need it are held without asking again (guarded by [drainSection]). */
    private var ownDevicesFailed = false

    /**
     * Applies the messages the call path held (see [HeldOwn]) once the device list is read; they stay when it cannot be read.
     * Never throws. Returns the stored result of the last one, for the callbacks.
     */
    private suspend fun releaseHeldOwn(): AppliedResult? {
        val held = try { HeldOwn.all(repo) } catch (e: CancellationException) { throw e } catch (_: Exception) { return null }
        if (held.isEmpty()) return null
        if (!fetchOwnDevices()) return null
        var last: AppliedResult? = null
        try {
            lock.withLock {
                repo.transaction {
                    for (h in held) {
                        val raw = RawInboxRecord(
                            cursor = 0, kind = "message", conversationId = repo.conversationByGroup(h.incoming.group.raw)?.serverId.orEmpty(),
                            seq = null, epoch = h.incoming.epoch, senderAccount = MlsIdentity.accountOf(h.incoming.sender).orEmpty(),
                            senderDevice = MlsIdentity.deviceOf(h.incoming.sender).orEmpty(), payload = ByteArray(0), sentAt = clock.now(),
                        )
                        val applied = handler.apply(h.incoming, raw, repo)
                        if (applied is AppliedResult.Stored) last = applied
                        HeldOwn.clear(repo, h)
                    }
                }
            }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            // The held entries stay for the next drain.
        }
        return last
    }

    /** Cursors whose own-device list was read for them (guarded by [drainSection]). */
    private val ownChecked = HashSet<Long>()

    /**
     * `GET /v1/devices`, stored as the list of my devices when it contains this device (a wrong or partial answer is never
     * stored). False only when the call failed for a reason that may pass: the item is then left for the next drain.
     */
    private suspend fun fetchOwnDevices(): Boolean {
        try {
            val ids = server.devices().map { it.id }.toSet()
            if (conversations.localDeviceId in ids) OwnDevices.store(repo, ids)
            return true
        } catch (e: CancellationException) {
            throw e
        } catch (e: ServerException) {
            return ConversationManager.isDefiniteRejection(e.status)
        } catch (_: Exception) {
            return false
        }
    }

    /** Cursors whose sender lookup is done (guarded by [drainSection]); a sender still unlisted after it is dropped. */
    private val listChecked = HashSet<Long>()

    /**
     * `GET /v1/conversations/{id}` for the members of a group, handed to the handler for a minute (not stored: the group
     * sync writes the list, and the system lines from its difference). False only when the lookup failed for a reason
     * that may pass (the item is tried again); a list that cannot be true, or a refusal, counts as an answer.
     */
    private suspend fun fetchList(conversationId: String): Boolean {
        try {
            val info = server.conversation(conversationId)
            if (info.kind == "group") {
                val members = info.members.map { GroupMemberRecord(it.account, it.role) }
                try {
                    GroupStoreRules.requireMembers(members, info.membersVersion ?: -1)
                    handler.noteFetchedMembers(conversationId, members.map { it.accountId }.toSet(), clock.now())
                } catch (_: IllegalArgumentException) {
                    // A list that cannot be true is no answer: the sender stays unlisted.
                }
            }
            return true
        } catch (e: CancellationException) {
            throw e
        } catch (e: ServerException) {
            return ConversationManager.isDefiniteRejection(e.status)
        } catch (_: Exception) {
            return false
        }
    }

    private fun failKey(cursor: Long) = "$FAIL_PREFIX$cursor"

    private fun failCount(cursor: Long): Int = repo.get(failKey(cursor))?.decodeToString()?.toIntOrNull() ?: 0

    /** M7: `stageIncoming`. Today the engine's `process`, which commits its state at once. */
    private suspend fun stage(payload: ByteArray): Incoming = mls.process(payload)

    /** M7: `confirmIncoming`, after the rows are written. Nothing to do today. */
    @Suppress("UNUSED_PARAMETER")
    private suspend fun confirm(incoming: Incoming) = Unit

    /**
     * A Welcome that cannot be joined is parked with a `joinFailed` placeholder ("Couldn't open this chat"), so the
     * user sees the chat the peer believes exists. Any other item gets an undecryptable placeholder in its
     * conversation, or is parked when that conversation is not known.
     */
    private fun placeholderOrPark(raw: RawInboxRecord, reason: String) {
        if (raw.kind == "welcome") {
            handler.park(raw, repo, reason)
            handler.storeJoinFailed(raw, repo)
            return
        }
        if (!handler.storePlaceholder(raw, repo)) handler.park(raw, repo, reason)
    }

    private fun drop(raw: RawInboxRecord, hash: ByteArray) = repo.transaction { markAndDelete(raw, hash) }

    private fun markAndDelete(raw: RawInboxRecord, hash: ByteArray) {
        repo.markProcessed(hash, clock.now())
        repo.deleteRaw(raw.cursor)
    }

    companion object {
        const val CURSOR_KEY = "inbox.cursor"

        /**
         * The `planJoin` failures retrying cannot fix: no peer, a server ID or group bound to another conversation, and anything the
         * engine rejects (unreadable credentials included) except a storage error. Everything else is temporary.
         */
        internal fun isPermanentJoinFailure(e: Exception): Boolean = when (e) {
            is SyncException.NoPeer, is SyncException.ConversationRebound -> true
            is MlsException.Storage -> false
            is MlsException -> true
            else -> false
        }
        const val PAGE_SIZE = 100
        private const val RECEIVED_BATCH = 100

        /** The inbox kinds that carry an MLS payload. */
        private val RAW_KINDS = setOf("message", "commit", "welcome")

        /** Failed drains of one item (an unknown error while planning a join) before it is parked. */
        const val MAX_JOIN_TRIES = 5
        private const val FAIL_PREFIX = "inbox.fail."

        fun raw(item: InboxItem) = RawInboxRecord(
            cursor = item.cursor, kind = item.kind, conversationId = item.conversationId, seq = item.seq, epoch = item.epoch,
            senderAccount = item.senderAccountId, senderDevice = item.senderDeviceId, payload = item.payload,
            sentAt = item.sentAt.toEpochMilli(),
        )
    }
}
