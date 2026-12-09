package org.example.app.messaging.sync

import org.example.app.core.log.AppLog
import org.example.app.core.log.LogField
import org.example.app.core.log.LogKind
import org.example.app.core.log.LogOp
import kotlin.random.Random
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.example.app.contracts.DeliveryApi
import org.example.app.contracts.GroupId
import org.example.app.contracts.MlsEngine
import org.example.app.messaging.ports.Clock
import org.example.app.messaging.ports.ConversationRecord
import org.example.app.messaging.ports.MlsLock
import org.example.app.messaging.ports.Repository

/**
 * Every active device of every member gets the chat (spec 2026-12-08 "contact device reconcile", Apps part).
 * A conversation is reconciled when `devices.changed` names it, a send answer lists `missingDevices`, the app starts
 * (all conversations, at most once an hour) and before a call is placed.
 *
 * Reconcile = fetch the conversation; claim one KeyPackage for each missing device and commit an add (with Welcome);
 * commit a remove for each stale device. A device with no KeyPackage is skipped and retried at the next trigger.
 * The commits go through [ConversationManager.postCommitWithRetry]: on `409 stale_epoch` it reads the inbox and
 * rebuilds, at most [ConversationManager.MAX_STALE_RETRIES] times; when the rebuild finds nothing left to do (the other
 * side fixed it), nothing is posted. Before committing, [jitter] waits a random 0 to 3 s so two members do not race.
 *
 * Add and remove are two commits (the engine makes one change per commit). Engine reads run under the [MlsLock]; no
 * network call does. Never call these from inside `InboxProcessor.drain`.
 *
 * @param jitter the wait before a reconcile commits; tests pass a no-op.
 */
class ContactDeviceSync(
    private val me: LocalDevice,
    private val mls: MlsEngine,
    private val server: DeliveryApi,
    private val repo: Repository,
    private val lock: MlsLock,
    private val clock: Clock,
    private val conversations: ConversationManager,
    private val jitter: suspend () -> Unit = { delay(Random.nextLong(0, MAX_JITTER_MS + 1)) },
    private val log: (String) -> Unit = {},
) {
    private class AlreadyDone : Exception()

    private val work = Mutex()

    /** Conversations with a reconcile running or queued: another trigger for one of them is dropped. */
    private val queued = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()

    /** One conversation, by its server ID (a send answer). Failures are logged, never thrown. */
    suspend fun reconcile(serverId: String) = reconcile(listOf(serverId))

    /** Several conversations after one wait (`devices.changed`). */
    suspend fun reconcile(serverIds: Collection<String>) {
        val mine = serverIds.distinct().filter { queued.add(it) }
        if (mine.isEmpty()) return
        try {
            jitter()
            work.withLock { mine.forEach { attempt(it) } }
        } finally {
            queued.removeAll(mine.toSet())
        }
    }

    /** App start: every active conversation, at most once an hour. */
    suspend fun reconcileAll() {
        val last = repo.get(LAST_ALL_KEY)?.takeIf { it.isNotEmpty() }?.decodeToString()?.toLongOrNull()
        if (last != null && clock.now() - last in 0 until ALL_EVERY_MS) return
        reconcile(repo.chats().flatMap { repo.conversations(it.id) }.filter { it.active }.map { it.serverId })
        repo.set(LAST_ALL_KEY, clock.now().toString().encodeToByteArray())
    }

    /** Before a call to [contactId]: its 1:1 conversations, with no wait (the caller is waiting). */
    suspend fun reconcileForCall(contactId: String) {
        val mine = repo.conversations(contactId).filter { it.active }.map { it.serverId }.filter { queued.add(it) }
        try {
            work.withLock { mine.forEach { attempt(it) } }
        } finally {
            queued.removeAll(mine.toSet())
        }
    }

    private suspend fun attempt(serverId: String) {
        try {
            run(serverId)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            AppLog.fail(LogOp.SyncContactDevices, LogField.err(e))
            log("contact devices failed: ${e.javaClass.simpleName}")
        }
    }

    private suspend fun membersOf(group: GroupId): Set<String> = lock.withLock { membersHoldingLock(group) }

    private suspend fun membersHoldingLock(group: GroupId): Set<String> = mls.members(group).toSet()

    private suspend fun run(serverId: String) {
        val conversation = repo.conversation(serverId)?.takeIf { it.active } ?: return
        val info = server.conversation(serverId)
        val group = GroupId(conversation.groupId)
        var failure: Exception? = null
        // A leaf that is not exactly `<account>/<device>` is nobody's and is removed whatever the server's lists say.
        try {
            removeInvalid(conversation, group)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            failure = e
        }
        if (info.missingDevices.isEmpty() && info.staleDevices.isEmpty()) {
            failure?.let { throw it }
            return
        }
        try {
            if (info.missingDevices.isNotEmpty()) add(conversation, group, info.missingDevices.filter { it != me.deviceId }.toSet())
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            failure = e
        }
        // A failed add (a conflict, a lost reply) never skips a removal.
        try {
            if (info.staleDevices.isNotEmpty()) remove(conversation, group, info.staleDevices.filter { it != me.deviceId }.toSet())
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            val first = failure
            if (first != null) first.addSuppressed(e) else failure = e
        }
        failure?.let { throw it }
    }

    private fun deviceOf(identity: String) = MlsIdentity.deviceOf(identity)

    private suspend fun add(conversation: ConversationRecord, group: GroupId, missing: Set<String>) {
        fun todo(members: Set<String>) = missing - members.mapNotNull(::deviceOf).toSet()
        val members = membersOf(group)
        if (todo(members).isEmpty()) return
        // Only member accounts are asked, and only for the devices the server named.
        val claimed = LinkedHashMap<String, ByteArray>()
        // The user's own devices are DeviceSync's (two lists ten minutes apart): never touched here.
        for (account in members.mapNotNull(MlsIdentity::accountOf).distinct().filter { it != me.accountId }) {
            val want = todo(members).filter { it !in claimed }.sorted()
            if (want.isEmpty()) break
            claimed += KeyPackageCheck.usable(mls, account, server.claimKeyPackages(account, want).filterKeys { it in want })
        }
        if (claimed.isEmpty()) return // no KeyPackage yet: skipped, tried again at the next trigger

        val modeKnown = conversation.innerMode != null
        val wasPending = ModePin.isPending(repo, conversation.serverId)
        if (modeKnown) ModePin.setPending(repo, conversation.serverId, true)
        var failure: Exception? = null
        var used: List<String> = claimed.keys.toList()
        try {
            conversations.postCommitWithRetry(conversation.serverId, group, used, emptyList(), addedBy = { used }) {
                // Under the lock. After a stale epoch the inbox has been read: the other side may have added them.
                val use = claimed.filterKeys { it in todo(membersHoldingLock(group)) }
                if (use.isEmpty()) throw AlreadyDone()
                used = use.keys.toList()
                mls.add(use.values.toList(), group)
            }
        } catch (_: AlreadyDone) {
            if (modeKnown && !wasPending) ModePin.setPending(repo, conversation.serverId, false)
            return
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            failure = e // the commit may have merged: the mode is still sent below
        }
        // The committer tells the new devices the mode, as `DeviceSync` does for own devices.
        val fresh = repo.conversation(conversation.serverId)?.takeIf { it.innerMode != null }
        if (fresh != null) {
            try {
                ModePin.clearAnnounce(repo, fresh.serverId)
                conversations.announceMode(fresh)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                failure?.addSuppressed(e) ?: throw e
            }
        }
        failure?.let { throw it }
    }

    private suspend fun removeInvalid(conversation: ConversationRecord, group: GroupId) {
        fun bad(members: Set<String>) = members.filter { MlsIdentity.parse(it) == null }.sorted()
        val first = bad(membersOf(group))
        if (first.isEmpty()) return
        AppLog.retry(LogOp.SyncContactDevices, LogField.reason(LogKind.BadIdentity), LogField.n(first.size))
        try {
            // The server knows no device for such a leaf: `removeDevices` stays empty, the commit itself removes it from MLS.
            conversations.postCommitWithRetry(conversation.serverId, group, emptyList(), emptyList()) {
                val now = bad(membersHoldingLock(group))
                if (now.isEmpty()) throw AlreadyDone()
                mls.remove(now, group)
            }
        } catch (_: AlreadyDone) {
        }
    }

    private suspend fun remove(conversation: ConversationRecord, group: GroupId, stale: Set<String>) {
        fun victims(members: Set<String>) =
            members.filter { deviceOf(it) in stale && MlsIdentity.accountOf(it) != me.accountId }.sorted()
        val first = victims(membersOf(group))
        if (first.isEmpty()) return
        var removed = first.mapNotNull(::deviceOf)
        try {
            conversations.postCommitWithRetry(conversation.serverId, group, emptyList(), removed, removedBy = { removed }) {
                val now = victims(membersHoldingLock(group))
                if (now.isEmpty()) throw AlreadyDone()
                removed = now.mapNotNull(::deviceOf)
                mls.remove(now, group)
            }
        } catch (_: AlreadyDone) {
        }
    }

    companion object {
        const val MAX_JITTER_MS = 3_000L
        const val ALL_EVERY_MS = 60 * 60_000L
        private const val LAST_ALL_KEY = "contactDevices.lastAll"
    }
}
