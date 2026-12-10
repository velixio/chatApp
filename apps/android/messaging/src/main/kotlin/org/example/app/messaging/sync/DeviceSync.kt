package org.example.app.messaging.sync

import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import kotlinx.serialization.SerializationException
import org.example.app.contracts.DeliveryApi
import org.example.app.contracts.GroupId
import org.example.app.contracts.MlsEngine
import org.example.app.contracts.SnapshotSource
import org.example.app.messaging.content.LinkSnapshot
import org.example.app.messaging.ports.ChatRecord
import org.example.app.messaging.ports.Clock
import org.example.app.messaging.ports.ContactRecord
import org.example.app.messaging.ports.ConversationRecord
import org.example.app.messaging.ports.FolderRecord
import org.example.app.messaging.ports.MlsLock
import org.example.app.messaging.ports.Repository

sealed class DeviceSyncException(message: String) : IllegalArgumentException(message) {
    /** `import` got bytes that are not a [LinkSnapshot] of version 1. */
    object InvalidSnapshot : DeviceSyncException("invalidSnapshot")
}

/**
 * Own-device changes (Design 5, 18, 19; mls-profile "Removing a device"): adds new own devices to every conversation,
 * removes revoked ones, wipes this device, and moves the link snapshot. Port of the iPhone `DeviceSync`.
 *
 * Commits go through [ConversationManager.postCommitWithRetry], so the epoch-conflict retry, the pending-commit rule
 * (never discarded, never posted twice) and the lock discipline are the conversation manager's. Engine reads here
 * run under the [MlsLock]; no network call does. Never call these from inside `InboxProcessor.drain`.
 *
 * @param wipeMls deletes the MLS engine's storage. Required in the app: a revoked device must not keep key material.
 * @param deleteSigningKey deletes this account's MLS signing key; runs on every wipe, after the other steps.
 * @param mediaDirectory deleted on a wipe when set.
 */
class DeviceSync(
    private val me: LocalDevice,
    private val mls: MlsEngine,
    private val server: DeliveryApi,
    private val repo: Repository,
    private val lock: MlsLock,
    private val clock: Clock,
    private val conversations: ConversationManager,
    private val keyPackages: KeyPackagePool,
    private val wipeMls: suspend () -> Unit = {},
    private val deleteSigningKey: suspend () -> Unit = {},
    private val mediaDirectory: File? = null,
) : SnapshotSource {
    /** The group already has (or already lacks) the member by the time the commit is rebuilt after a stale epoch. */
    private class AlreadyDone : Exception()

    private fun activeConversations(): List<ConversationRecord> =
        repo.chats().flatMap { repo.conversations(it.id) }.filter { it.active }

    /** A failed read flags the group's conversation (`Membership.markUnreadable`) and still throws. */
    private suspend fun membersOf(group: GroupId): Set<String> = lock.withLock { membersHoldingLock(group) }

    /** [membersOf] for a caller that already holds the lock (a commit's build step). */
    private suspend fun membersHoldingLock(group: GroupId): Set<String> =
        try {
            mls.members(group).toSet()
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            repo.conversationByGroup(group.raw)?.let { Membership.markUnreadable(it.serverId, repo) }
            throw e
        }

    // Own devices

    /**
     * Brings every active conversation in line with `GET /v1/devices`:
     * - an own device that is listed and not in the group is added, then the `mode` envelope is sent again so the new
     *   device learns it (Design 18);
     * - an own device that is in the group and no longer listed is removed (a device that missed `device.revoked`
     *   catches up here; the profile allows 24 hours from coming online), but only when the list contains this device, and only when the device was missing from two lists at least ten minutes apart (the
     *   first time is stored; the injected clock is used) and was not listed within those ten minutes. A bad list or
     *   a device linked during the run cannot remove anyone.
     * Each conversation, and each of the two steps in it, is tried even when another fails; the first error is thrown
     * at the end.
     */
    suspend fun reconcileOwnDevices() {
        val records = server.devices()
        val listed = records.map { it.id }.toSet()
        val others = listed - me.deviceId
        // A wrong, empty or partial answer must never remove anything: the list has to contain this device.
        // It never wipes either: only a 401 or close code 4003 proves this device was revoked.
        val trustworthy = me.deviceId in listed
        if (trustworthy) OwnDevices.store(repo, listed)
        val now = clock.now()
        if (trustworthy) {
            for (record in records) {
                repo.set(SEEN_PREFIX + record.id, now.toString().encodeToByteArray())
                repo.set(MISSING_PREFIX + record.id, ByteArray(0))
            }
        }
        val stillStale = HashSet<String>()
        var failure: Exception? = null
        var removeFailed = false
        for (conversation in activeConversations()) {
            // Adding and removing are separate steps: a failed add (no KeyPackages) never skips a removal.
            try {
                if (others.isNotEmpty()) addMissing(others, conversation)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                failure = failure ?: e
            }
            try {
                if (trustworthy) removeUnlisted(listed, conversation, now, stillStale)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                failure = failure ?: e
                removeFailed = true
            }
        }
        if (trustworthy && !removeFailed) {
            // A device that is no longer in any group needs no mark.
            for ((key, value) in repo.entries(MISSING_PREFIX)) {
                if (value.isNotEmpty() && key.removePrefix(MISSING_PREFIX) !in stillStale) repo.set(key, ByteArray(0))
            }
        }
        failure?.let { throw it }
    }

    private fun stamp(key: String): Long? = repo.get(key)?.takeIf { it.isNotEmpty() }?.decodeToString()?.toLongOrNull()

    private suspend fun addMissing(own: Set<String>, conversation: ConversationRecord) {
        val group = GroupId(conversation.groupId)
        suspend fun missing(members: Set<String>) = own.filter { "${me.accountId}/$it" !in members }.sorted()
        val todo = missing(membersOf(group))
        if (todo.isEmpty()) return

        // Only the missing devices (never this one, never one already in the group).
        val claimed = KeyPackageCheck.usable(mls, me.accountId, server.claimKeyPackages(me.accountId, todo).filterKeys { it in todo })
        if (claimed.isEmpty()) throw SyncException.NoKeyPackages

        // The committer sends the mode again (Design 18). The marker is set before the commit, so a write that fails
        // after the commit merged cannot lose the send: the next reconcile sees the device added and would not send.
        // The marker also makes a failed send retry on the next send.
        val modeKnown = repo.conversation(conversation.serverId)?.innerMode != null
        val wasPending = ModePin.isPending(repo, conversation.serverId)
        if (modeKnown) ModePin.setPending(repo, conversation.serverId, true)
        var failure: Exception? = null
        try {
            conversations.postCommitWithRetry(conversation.serverId, group, claimed.keys.toList(), emptyList()) {
                // Under the lock. After a stale epoch the inbox has been read: another own device may have added them.
                val use = claimed.filterKeys { it in missing(membersHoldingLock(group)) }
                if (use.isEmpty()) throw AlreadyDone()
                mls.add(use.values.toList(), group)
            }
        } catch (_: AlreadyDone) {
            // The device that added them sends the mode.
            if (modeKnown && !wasPending) ModePin.setPending(repo, conversation.serverId, false)
            return
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            failure = e // the commit may have merged (a write after it failed): the mode is still sent below
        }
        val fresh = repo.conversation(conversation.serverId)?.takeIf { it.innerMode != null }
        if (fresh != null) {
            try {
                // A new member is being told: nothing saved for an earlier announce (the ID the server already holds) is reused.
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

    private suspend fun removeUnlisted(listed: Set<String>, conversation: ConversationRecord, now: Long, stillStale: MutableSet<String>) {
        // Only leaves that are exactly `<myAccount>/<device>`: a leaf like `<myAccount>/x/y` is nobody's and is left alone.
        val stale = membersOf(GroupId(conversation.groupId))
            .mapNotNull(MlsIdentity::parse).filter { it.accountId == me.accountId }.map { it.deviceId }
            .filter { it != me.deviceId && it !in listed }.sorted()
        for (deviceId in stale) {
            stillStale += deviceId
            // Only a device missing from two lists at least ten minutes apart, and not seen or linked in that time.
            val firstMissing = stamp(MISSING_PREFIX + deviceId)
            if (firstMissing == null) {
                repo.set(MISSING_PREFIX + deviceId, now.toString().encodeToByteArray())
                continue
            }
            val lastSeen = stamp(SEEN_PREFIX + deviceId)
            if (now - firstMissing < MISSING_FOR_MS || (lastSeen != null && now - lastSeen < MISSING_FOR_MS)) continue
            remove(deviceId, conversation)
        }
    }

    /**
     * `device.revoked` is not signed, so it is only a hint: it starts [reconcileOwnDevices], and removal still needs
     * two lists ten minutes apart. An event naming this device is ignored: the server never sends it to the revoked
     * device, and only a 401 or close code 4003 on an authenticated call can prove it.
     */
    suspend fun handleRevoked(deviceId: String) {
        if (deviceId == me.deviceId) return
        reconcileOwnDevices()
    }

    private suspend fun remove(deviceId: String, conversation: ConversationRecord) {
        val identity = "${me.accountId}/$deviceId"
        val group = GroupId(conversation.groupId)
        if (identity !in membersOf(group)) return
        try {
            conversations.postCommitWithRetry(conversation.serverId, group, emptyList(), listOf(deviceId)) {
                if (identity !in membersHoldingLock(group)) throw AlreadyDone()
                mls.remove(listOf(identity), group)
            }
        } catch (_: AlreadyDone) {
            return
        }
    }

    // KeyPackages

    suspend fun replenishKeyPackages() = keyPackages.refillIfDue()

    // Wipe

    /**
     * Deletes the database rows, the media directory, the MLS storage and the signing key. Every step runs; the first
     * error is thrown at the end. One locked step with no network inside, so nothing processes an item into a
     * half-deleted store.
     */
    suspend fun wipeLocalData() {
        withContext(NonCancellable) {
            lock.withLock {
                var failure: Exception? = null
                fun step(body: () -> Unit) = try { body() } catch (e: Exception) { failure = failure ?: e }
                step { repo.wipe() }
                step { mediaDirectory?.let { if (it.exists() && !it.deleteRecursively()) error("media not deleted") } }
                try { wipeMls() } catch (e: Exception) { failure = failure ?: e }
                try { deleteSigningKey() } catch (e: Exception) { failure = failure ?: e }
                failure?.let { throw it }
            }
        }
    }

    // Link snapshot

    override suspend fun export(): ByteArray {
        val contacts = repo.contacts().map { LinkSnapshot.Contact(it.accountId, it.username, it.displayName, it.isContact, it.addedAt) }
        val chats = repo.chats().map { LinkSnapshot.Chat(it.id, it.isRequest, it.muted) }
        val folders = repo.folders().map { LinkSnapshot.Folder(it.id, it.name, it.position, repo.folderChats(it.id)) }
        return LinkSnapshot(
            v = 1, contacts = contacts, chats = chats, folders = folders, blocked = repo.blockedIds().sorted(),
            settings = repo.entries(SETTINGS_PREFIX).toSortedMap(),
        ).encode()
    }

    /**
     * Applies a snapshot in one transaction. Existing rows are kept as they are (chats and folders by ID).
     * @throws DeviceSyncException.InvalidSnapshot for bytes that are not a version 1 snapshot; nothing changes.
     */
    override suspend fun import(bytes: ByteArray) {
        val snapshot = try {
            LinkSnapshot.decode(bytes)
        } catch (_: SerializationException) {
            throw DeviceSyncException.InvalidSnapshot
        } catch (_: IllegalArgumentException) {
            throw DeviceSyncException.InvalidSnapshot
        }
        if (snapshot.v != 1) throw DeviceSyncException.InvalidSnapshot
        val now = clock.now()
        repo.transaction {
            for (c in snapshot.contacts) repo.upsertContact(ContactRecord(c.accountID, c.username, c.displayName, c.isContact, c.addedAt))
            for (c in snapshot.chats) if (repo.chat(c.id) == null) repo.upsertChat(ChatRecord(c.id, c.isRequest, 0, c.muted, now))
            val existing = repo.folders().map { it.id }.toSet()
            for (f in snapshot.folders) {
                if (f.id in existing) continue
                repo.addFolder(FolderRecord(f.id, f.name, f.position))
                repo.setFolderChats(f.id, f.chatIDs)
            }
            for (id in snapshot.blocked) if (!repo.isBlocked(id)) repo.block(id, now)
            for ((key, value) in snapshot.settings) if (key.startsWith(SETTINGS_PREFIX)) repo.set(key, value)
        }
    }

    companion object {
        /** Settings that travel in the snapshot live in `kv` under this prefix. */
        const val SETTINGS_PREFIX = "setting."

        /** `kv` keys: when an own device was first missing from `GET /v1/devices`, and when it was last listed. */
        private const val MISSING_PREFIX = "ownDevice.missingSince."
        private const val SEEN_PREFIX = "ownDevice.seenAt."

        /** How long a device must have been missing (and unseen) before this device removes it. */
        private const val MISSING_FOR_MS = 10 * 60_000L
    }
}
