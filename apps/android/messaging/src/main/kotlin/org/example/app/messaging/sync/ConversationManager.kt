package org.example.app.messaging.sync

import org.example.app.core.log.AppLog
import org.example.app.core.log.LogField
import org.example.app.core.log.LogKind
import org.example.app.core.log.LogOp
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.example.app.contracts.CommitBundle
import org.example.app.contracts.DeliveryApi
import org.example.app.contracts.Encrypted
import org.example.app.contracts.GroupId
import org.example.app.contracts.MemberKey
import org.example.app.contracts.MlsEngine
import org.example.app.contracts.MlsException
import org.example.app.contracts.ServerException
import org.example.app.core.groups.ChatID
import org.example.app.messaging.content.ContentCodec
import org.example.app.messaging.content.ContentEnvelope
import org.example.app.messaging.ports.ChatRecord
import org.example.app.messaging.ports.Clock
import org.example.app.messaging.ports.ConversationMode
import org.example.app.messaging.ports.ConversationRecord
import org.example.app.messaging.ports.GroupMemberRecord
import org.example.app.messaging.ports.MessageRecord
import org.example.app.messaging.ports.MlsLock
import org.example.app.messaging.ports.Repository

/**
 * Creates and joins 1:1 conversations (Design 1, 18), and posts commits with the epoch-conflict retry.
 * Port of the iPhone `ConversationManager`.
 *
 * Locking (Design 12): every step that changes MLS state or group rows runs in [critical]: under the [MlsLock] and
 * not cancellable, so an engine change is never left without its rows. The lock is never held across a network call.
 *
 * @param syncOnce `InboxProcessor.sync`, run after a rejected or unknown commit so the next attempt starts from the
 *   current epoch. It takes the lock itself, so it is never called from inside [critical]. It also takes the inbox
 *   processor's own (non-re-entrant) mutexes, so [postCommitWithRetry] and [create] must never be called from inside
 *   `InboxProcessor.drain` (D5, D7).
 * @param log Logs IDs only, never content.
 */
class ConversationManager(
    private val me: LocalDevice,
    internal val mls: MlsEngine,
    internal val server: DeliveryApi,
    private val repo: Repository,
    private val lock: MlsLock,
    internal val clock: Clock,
    private val membership: Membership,
    private val escrow: EscrowSealer? = null,
    private val syncOnce: suspend () -> Unit,
    private val log: (String) -> Unit = {},
) {
    /** This device's account. */
    val localAccountId: String get() = me.accountId
    val localDeviceId: String get() = me.deviceId

    /** Serialises creates (and their recovery) for all contacts, not only per contact: creates are rare. */
    internal val creating = Mutex()

    internal suspend fun <T> critical(block: suspend () -> T): T = lock.withLock { withContext(NonCancellable) { block() } }

    /** The newest active conversation (smallest server ID on a tie), created when there is none. Sends a pending `mode` envelope first. */
    suspend fun preferredConversation(contactId: String): ConversationRecord {
        // A group chat has no peer to make a one-to-one conversation with: only its own active conversation is used.
        if (ChatID.isGroup(contactId)) {
            val own = repo.preferredConversation(contactId) ?: throw SyncException.NoPeer
            ensureModeAnnounced(own)
            return own
        }
        repo.preferredConversation(contactId)?.let { ensureModeAnnounced(it); return it }
        // A second caller waits for the first create instead of starting another.
        return creating.withLock {
            repo.preferredConversation(contactId)?.let { ensureModeAnnounced(it); return@withLock it }
            create(contactId)
        }
    }

    suspend fun ensureModeAnnounced(conversation: ConversationRecord) {
        if (ModePin.isPending(repo, conversation.serverId)) announceMode(conversation)
    }

    // Create

    /**
     * Claim, create, add; store the conversation (inactive, bound to its group) with the exact commit; post it;
     * activate; then the `mode` envelope, before anything else can be sent.
     *
     * A pending create for [contactId] (an earlier lost reply, timeout or kill) is finished instead: never a second
     * group for the same peer. See [finishCreate].
     */
    suspend fun create(contactId: String): ConversationRecord {
        if (ChatID.isGroup(contactId)) throw SyncException.NoPeer
        pendingCreate(contactId)?.let { serverId ->
            try {
                return finishCreate(serverId, resumed = true)
            } catch (e: Exception) {
                if (e !is ServerException && e !is SyncException.CreateLost) throw e
                // Start a new one below only when that conversation was abandoned (the server refused it for good, or
                // the engine lost its commit): neither pending nor active. An active one (a later step failed, such
                // as the `mode` post) is kept: a new group would leave the peer holding the first Welcome.
                if (PendingCreate.isPending(repo, serverId) || activeOrNull(serverId) != null) throw e
            }
        }

        // 1. KeyPackages for the peer and for my other devices.
        val theirs = KeyPackageCheck.usable(mls, contactId, server.claimKeyPackages(contactId))
        if (theirs.isEmpty()) throw SyncException.NoKeyPackages
        val mine = KeyPackageCheck.usable(mls, me.accountId, server.claimKeyPackages(me.accountId)).filterKeys { it != me.deviceId }
        val claimed = LinkedHashMap(theirs).apply { putAll(mine) }

        // 2. The server conversation.
        val created = server.createConversation(contactId)

        // 3. The group and its add commit at epoch 0, then, before anything is posted, the conversation row
        //    (inactive) and the commit itself. I started the chat, so it is never a request.
        val record = critical {
            val group = mls.createGroup()
            val bundle = mls.add(claimed.values.toList(), group)
            val record = ConversationRecord(
                serverId = created.conversationId, chatId = contactId, groupId = group.raw, mode = created.mode,
                innerMode = created.mode, modeMismatch = false, epoch = 0, active = false, createdAt = clock.now(),
            )
            repo.transaction {
                if (repo.chat(contactId) == null) repo.upsertChat(ChatRecord(contactId, false, 0, false, clock.now()))
                ModePin.setPending(repo, record.serverId, true)
                repo.upsertConversation(record)
                PendingCreate.save(repo, record.serverId, PendingCreate(bundle.commit, bundle.welcome, claimed.keys.toList()))
            }
            record
        }

        // 4. Post, activate, announce.
        return finishCreate(record.serverId, resumed = false)
    }

    /** Finishes every pending create (run at start-up, after the first inbox sync). Failures stay pending. */
    suspend fun resumePendingCreates() = creating.withLock {
        for (serverId in PendingCreate.all(repo)) {
            try {
                finishCreate(serverId, resumed = true)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                // Still pending: the next call (or the next send to this contact) tries again.
            }
        }
    }

    private fun pendingCreate(contactId: String): String? =
        repo.conversations(contactId).map { it.serverId }.sorted().firstOrNull { PendingCreate.isPending(repo, it) }

    /**
     * Settles the add commit of a pending create. At epoch 0 this device is the conversation's only member, so it
     * is the only one that can move the server's epoch: an epoch past 0, or a `stale_epoch`, means the server
     * applied this very commit (the engine never builds another while it is pending), and an epoch of 0 means it
     * did not, so posting the same commit again cannot apply it twice.
     *
     * - [resumed]: read the inbox first (the echo activates the row), then ask the server's epoch.
     * - `200`, or the server past epoch 0: merge and activate.
     * - A definite rejection of the post (4xx other than 408, 429, `stale_epoch`): not applied, so no Welcome went
     *   out; abandoned (`commitRejected`; the row stays inactive and is never used). On the epoch check only a `404`
     *   abandons.
     * - The engine lost the commit although the server applied it: logged and abandoned (`CreateLost`).
     * - An unknown outcome: read the inbox; still pending means the error is thrown and the create stays pending.
     */
    internal suspend fun finishCreate(serverId: String, resumed: Boolean): ConversationRecord {
        if (resumed) {
            readInboxAfterUnknownOutcome()
            activeOrNull(serverId)?.let { return announced(it) }
            if (serverEpoch(serverId) > 0) return announced(acceptCreate(serverId))
        }
        val pending = PendingCreate.load(repo, serverId) ?: return announced(activeOrNull(serverId) ?: throw SyncException.CommitInFlight)
        try {
            server.postCommit(serverId, 0, pending.commit, pending.welcome, pending.addDevices, emptyList())
        } catch (e: ServerException) {
            if (e.status == 409 && e.code == "stale_epoch") {
                readInboxAfterUnknownOutcome()
                activeOrNull(serverId)?.let { return announced(it) }
                if (serverEpoch(serverId) > 0) return announced(acceptCreate(serverId))
                throw e
            }
            if (isDefiniteRejection(e.status)) {
                abandonCreate(serverId)
                throw e
            }
            readInboxAfterUnknownOutcome()
            activeOrNull(serverId)?.let { return announced(it) }
            throw e
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            readInboxAfterUnknownOutcome()
            activeOrNull(serverId)?.let { return announced(it) }
            throw e
        }
        return announced(acceptCreate(serverId))
    }

    /**
     * The server's epoch. Only a `404` (the conversation is gone) abandons the create: the commit may already be
     * applied, so any other refusal (a `403` included) keeps it pending.
     */
    private suspend fun serverEpoch(serverId: String): Long = try {
        server.conversation(serverId).epoch
    } catch (e: ServerException) {
        if (isGone(e.status)) abandonCreate(serverId)
        throw e
    }

    /** The server refused the create for good: drop the pending commit; the row stays inactive and is never used. */
    private suspend fun abandonCreate(serverId: String) {
        val record = repo.conversation(serverId)
        critical {
            record?.let { runCatching { mls.commitRejected(GroupId(it.groupId)) } }
            PendingCreate.clear(repo, serverId)
        }
    }

    private fun activeOrNull(serverId: String): ConversationRecord? =
        repo.conversation(serverId)?.takeIf { it.active && !PendingCreate.isPending(repo, serverId) }

    /**
     * The server applied the add commit: merge it (a no-op when the echo already did) and activate the row. When the
     * engine lost the commit (still at epoch 0), the create is logged (IDs only) and abandoned: [SyncException.CreateLost].
     */
    private suspend fun acceptCreate(serverId: String): ConversationRecord = try {
        activateCreate(serverId)
    } catch (e: SyncException.CreateLost) {
        // Abandoned outside the lock (`abandonCreate` takes it).
        AppLog.retry(LogOp.SyncParked, LogField.reason(LogKind.CreateLost))
        log("create_lost conversation=$serverId")
        abandonCreate(serverId)
        throw e
    }

    private suspend fun activateCreate(serverId: String): ConversationRecord = critical {
        val record = repo.conversation(serverId) ?: throw SyncException.CommitInFlight
        val group = GroupId(record.groupId)
        mls.commitAccepted(group)
        val epoch = mls.epoch(group)
        // The engine must have merged the add commit; still at epoch 0 means it lost it. Never activated at epoch 0.
        if (epoch <= 0) throw SyncException.CreateLost
        val keys = membership.keys(group)
        repo.transaction {
            val active = (repo.conversation(serverId) ?: record).copy(active = true, epoch = epoch)
            repo.upsertConversation(active)
            PendingCreate.clear(repo, serverId)
            membership.apply(keys, active, repo)
            active
        }
    }

    /** The `mode` envelope, when it is still pending. If the post fails the marker stays and the next send retries it. */
    private suspend fun announced(record: ConversationRecord): ConversationRecord {
        ensureModeAnnounced(record)
        return record
    }

    // Join

    /** Rows a Welcome creates. Built under the lock (engine reads), written by the inbox processor's transaction. */
    /** A group's member list as the server gave it, and who the server says added this device (shown only if listed). */
    class GroupJoin(val members: List<GroupMemberRecord>, val version: Long, val addedBy: String?)

    class JoinPlan(val chat: ChatRecord, val conversation: ConversationRecord, val keys: List<MemberKey>, val group: GroupJoin? = null) {
        /** The chat is created only when it does not exist yet. */
        fun store(repo: Repository) {
            if (group != null) {
                repo.upsertGroup(chat.id, conversation.serverId, null, chat.lastActivity)
                repo.setGroupMembers(chat.id, group.members, group.version)
                // A welcome for a group this account had left or been removed from: it is a member again.
                if (repo.chat(chat.id)?.myState != org.example.app.messaging.ports.MyState.MEMBER) {
                    repo.setMyState(chat.id, org.example.app.messaging.ports.MyState.MEMBER)
                }
            } else if (repo.chat(chat.id) == null) {
                repo.upsertChat(chat)
            }
            repo.upsertConversation(conversation)
            if (group != null) {
                val by = group.addedBy
                repo.insertMessage(
                    MessageRecord(
                        id = "sys-added-${conversation.serverId}-${conversation.epoch}", chatId = chat.id, conversationId = conversation.serverId,
                        senderAccount = "system", senderDevice = null, sentAt = chat.lastActivity, receivedAt = chat.lastActivity,
                        envelope = Membership.lineEnvelope("addedYou", by), status = "sent",
                    ),
                )
            }
        }
    }

    /**
     * Called by the inbox processor under the lock, after `process` returned `Joined`. [serverMode] was fetched before
     * the lock. `innerMode` stays null until the creator's `mode` envelope arrives.
     * @throws SyncException.NoPeer unless exactly one account other than mine is a member and it sent the Welcome (or my own device did).
     * @throws SyncException.ConversationRebound when [serverConversationId] is already bound to another group, or
     *   [group] to another server conversation.
     */
    suspend fun planJoin(group: GroupId, serverConversationId: String, serverMode: String, senderAccount: String, groupJoin: GroupJoin? = null): JoinPlan {
        // A server ID already bound to another group is never rebound (it would move that chat's messages), and a group
        // already bound to another server ID is never bound twice (`group_id` is unique: the write would fail on every
        // retry and stall the inbox). Anyone who shares a chat with me knows its group ID and can build such a Welcome.
        // A group I left or was removed from (its conversation row is inactive and belongs to that group's chat) may be joined
        // again with a new MLS group; an old one-to-one row is never rebound into a group.
        repo.conversation(serverConversationId)?.let {
            if (!it.groupId.contentEquals(group.raw) && !(groupJoin != null && !it.active && it.chatId == org.example.app.core.groups.ChatID.group(serverConversationId))) throw SyncException.ConversationRebound
        }
        repo.conversationByGroup(group.raw)?.let { if (it.serverId != serverConversationId) throw SyncException.ConversationRebound }
        val keys = membership.keys(group)
        if (groupJoin != null) {
            // A group chat: `g:<conversationID>`, never a request, no peer. Its mode pin works as in a one-to-one chat.
            val chatId = ChatID.group(serverConversationId)
            return JoinPlan(
                chat = ChatRecord(chatId, isRequest = false, unread = 0, muted = false, lastActivity = clock.now()),
                conversation = ConversationRecord(
                    serverId = serverConversationId, chatId = chatId, groupId = group.raw, mode = serverMode, innerMode = null,
                    modeMismatch = false, epoch = mls.epoch(group), active = true, createdAt = clock.now(),
                ),
                keys = keys, group = groupJoin,
            )
        }
        // A one-to-one chat has exactly one account besides mine, and it is the one that sent the Welcome (or, when one of my
        // own devices sent it, simply that one account). Anything else is a group in disguise: refused, no chat is made.
        // Here, and only here, an identity that is not exactly `<account>/<device>` refuses the join: a one-to-one chat has two accounts.
        val others = keys.map { MlsIdentity.accountOf(it.identity) ?: throw SyncException.NoPeer }.toSet().minus(me.accountId)
        val peer = others.singleOrNull() ?: throw SyncException.NoPeer
        if (senderAccount != me.accountId && senderAccount != peer) throw SyncException.NoPeer
        val epoch = mls.epoch(group)
        val isContact = repo.contact(peer)?.isContact ?: false
        return JoinPlan(
            chat = ChatRecord(peer, isRequest = !isContact, unread = 0, muted = false, lastActivity = clock.now()),
            conversation = ConversationRecord(
                serverId = serverConversationId, chatId = peer, groupId = group.raw, mode = serverMode, innerMode = null,
                modeMismatch = false, epoch = epoch, active = true, createdAt = clock.now(),
            ),
            keys = keys,
        )
    }

    // Mode envelope

    /** Sends `mode(innerMode)` in [conversation] (after any add commit). */
    suspend fun announceMode(conversation: ConversationRecord) {
        val inner = conversation.innerMode ?: throw SyncException.ModeUnknown
        // Design 18: escrow only when both the creator's mode and the server's say server_readable. Checked before
        // encrypting, so a missing sealer does not advance the ratchet.
        val needsEscrow = inner == ConversationMode.SERVER_READABLE && conversation.mode == ConversationMode.SERVER_READABLE
        val sealer = if (needsEscrow) escrow ?: throw SyncException.EscrowKeyUnavailable else null
        // A post that failed is retried by the next send. Within one epoch the saved ciphertext goes out again (no new
        // generation). In a new epoch the envelope is new too, with a new ID: the server deduplicates on the ID whatever
        // the epoch, so the old ID would be dropped as a duplicate and a member added since would never see the mode.
        // Decided under the lock, next to the epoch check. Encrypting advances the ratchet; the post is not under the lock.
        val group = GroupId(conversation.groupId)
        val saved = loadAnnounce(conversation.serverId)
        var chosen: ContentEnvelope.Mode? = null
        val encrypted = critical {
            val reusable = saved?.takeIf { it.epoch == mls.epoch(group) }
            val mode = ContentEnvelope.Mode(
                reusable?.id ?: UUID.randomUUID().toString().lowercase(), reusable?.at ?: clock.now(), inner,
            )
            chosen = mode
            reusable?.let { Encrypted(it.ciphertext, it.epoch) }
                ?: mls.encrypt(ContentCodec.encode(mode), group).also { saveAnnounce(conversation.serverId, mode, it) }
        }
        val sent = requireNotNull(chosen)
        val escrowCopy = sealer?.seal(ContentCodec.encode(sent), sent.at, conversation.serverId)
        server.postMessage(conversation.serverId, encrypted.epoch, encrypted.ciphertext, escrowCopy, sent.id)
        ModePin.setPending(repo, conversation.serverId, false)
        ModePin.clearAnnounce(repo, conversation.serverId)
    }

    private class SavedAnnounce(val id: String, val at: Long, val epoch: Long, val ciphertext: ByteArray)

    private fun announceKey(serverId: String) = ModePin.announceKey(serverId)

    /** A saved ID is the lowercase UUID this class made; anything else (or over 128 bytes) is not trusted. */
    private fun plausibleId(id: String) = id.length <= 128 && runCatching { UUID.fromString(id) }.isSuccess && id == id.lowercase()

    private fun saveAnnounce(serverId: String, envelope: ContentEnvelope.Mode, encrypted: Encrypted) {
        val bytes = java.io.ByteArrayOutputStream()
        java.io.DataOutputStream(bytes).use {
            it.writeUTF(envelope.id); it.writeLong(envelope.at); it.writeLong(encrypted.epoch)
            it.writeInt(encrypted.ciphertext.size); it.write(encrypted.ciphertext)
        }
        repo.set(announceKey(serverId), bytes.toByteArray())
    }

    /** What an earlier failed announce kept; null when there is none (or it cannot be read, which only costs one encrypt). */
    private fun loadAnnounce(serverId: String): SavedAnnounce? {
        val raw = repo.get(announceKey(serverId))?.takeIf { it.isNotEmpty() } ?: return null
        return try {
            java.io.DataInputStream(raw.inputStream()).use {
                val id = it.readUTF(); val at = it.readLong(); val epoch = it.readLong()
                if (!plausibleId(id)) return null
                val size = it.readInt()
                if (size < 0 || size > raw.size) return null
                SavedAnnounce(id, at, epoch, ByteArray(size).also { b -> it.readFully(b) })
            }
        } catch (_: java.io.IOException) {
            null
        }
    }

    // Commit with the epoch-conflict retry

    /**
     * Builds a commit with [build], posts it at the group's epoch and merges it on success. Returns the new epoch.
     *
     * - `409 stale_epoch`: `commitRejected`, [syncOnce], rebuild; at most [MAX_STALE_RETRIES] retries, then
     *   [SyncException.EpochConflict].
     * - A definite rejection (another 4xx but 408 and 429): `commitRejected`, then the error.
     * - An unknown outcome (transport error, 5xx, 408, 429, a lost reply): the pending commit stays, because the
     *   server may have applied it and its echo merges it (Design 17). The inbox is read right away, then the error.
     *   The same commit is never posted again.
     *
     * [build] and the epoch read run under the lock; the post does not. `commitAccepted` and `setEpoch` are one step.
     */
    suspend fun postCommitWithRetry(
        serverId: String, group: GroupId, addDevices: List<String>, removeDevices: List<String>,
        /** The devices the commit [build] made actually adds, read after each build (a rebuild after a stale epoch may add fewer). Null: [addDevices]. */
        addedBy: (() -> List<String>)? = null,
        /** Like [addedBy] for the devices the rebuilt commit removes. Null: [removeDevices]. */
        removedBy: (() -> List<String>)? = null,
        build: suspend () -> CommitBundle,
    ): Long {
        for (attempt in 0..MAX_STALE_RETRIES) {
            val (bundle, epoch) = buildCommit(group, build)
            val newEpoch = try {
                server.postCommit(serverId, epoch, bundle.commit, bundle.welcome, addedBy?.invoke() ?: addDevices, removedBy?.invoke() ?: removeDevices)
            } catch (e: ServerException) {
                if (e.status == 409 && e.code == "stale_epoch") {
                    critical { mls.commitRejected(group) }
                    if (attempt == MAX_STALE_RETRIES) throw SyncException.EpochConflict
                    syncOnce()
                    continue
                }
                if (isDefiniteRejection(e.status)) {
                    runCatching { critical { mls.commitRejected(group) } }
                } else {
                    readInboxAfterUnknownOutcome()
                }
                throw e
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                readInboxAfterUnknownOutcome()
                throw e
            }
            critical {
                mls.commitAccepted(group)
                repo.setEpoch(serverId, newEpoch)
                // Best effort: the next update compares the whole stored state. A failed read is not silent: it flags
                // the conversation, which hides the safety number until a read works. Database errors (the flag's
                // write included) are thrown, like everywhere else here.
                repo.conversation(serverId)?.let { c ->
                    val keys = try {
                        membership.keys(group)
                    } catch (e: CancellationException) {
                        throw e
                    } catch (_: Exception) {
                        Membership.markUnreadable(c.serverId, repo)
                        null
                    }
                    keys?.let { repo.transaction { membership.apply(it, c, repo) } }
                }
            }
            return newEpoch
        }
        throw SyncException.EpochConflict
    }

    /**
     * [build] plus the epoch, under the lock. A pending commit from an earlier unknown outcome blocks a new one and
     * is never discarded (mls-profile "Commits" step 5): read the inbox, where its echo merges it or another
     * device's commit clears it. If neither has arrived, [SyncException.CommitInFlight]; the caller tries again
     * later, and every try reads the inbox again.
     */
    private suspend fun buildCommit(group: GroupId, build: suspend () -> CommitBundle): Pair<CommitBundle, Long> {
        suspend fun attempt() = critical { build() to mls.epoch(group) }
        try {
            return attempt()
        } catch (e: MlsException) {
            if (e !== MlsException.PendingCommit) throw e
        }
        syncOnce()
        try {
            return attempt()
        } catch (e: MlsException) {
            if (e !== MlsException.PendingCommit) throw e
        }
        throw SyncException.CommitInFlight
    }

    private suspend fun readInboxAfterUnknownOutcome() {
        try {
            syncOnce()
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            // The next attempt reads it again before building.
        }
    }

    companion object {
        /** One try plus this many retries after a `stale_epoch`. */
        const val MAX_STALE_RETRIES = 3

        /** A 4xx that means the server did not apply the request. 408 and 429 may have been applied or retried. */
        fun isDefiniteRejection(status: Int) = status in 400..499 && status != 408 && status != 429

        /** The conversation no longer exists on the server. */
        fun isGone(status: Int) = status == 404
    }
}
