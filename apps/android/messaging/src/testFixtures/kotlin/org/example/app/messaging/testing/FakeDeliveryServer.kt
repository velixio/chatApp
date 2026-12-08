package org.example.app.messaging.testing

import java.io.InputStream
import java.time.Instant
import org.example.app.contracts.AttachmentRef
import org.example.app.contracts.ConversationInfo
import org.example.app.contracts.DeliveryApi
import org.example.app.contracts.DeviceRecord
import org.example.app.contracts.GroupMemberInfo
import org.example.app.contracts.InboxItem
import org.example.app.contracts.InboxPage
import org.example.app.contracts.MembersChange
import org.example.app.contracts.PostedMessage
import org.example.app.contracts.ReceivedRef
import org.example.app.contracts.ServerException

/**
 * The delivery part of the Go server in memory, shared by several devices. [api] gives one device's view.
 *
 * Fan-out follows the server design: a commit goes to every member device before the change, the sender
 * included (the echo, Design 17), and to removed devices; its Welcome goes to the added devices; a message goes
 * to every member device but the sender. Conversation IDs are `conv-0001`, `conv-0002`, ... so string order is
 * creation order.
 */
class FakeDeliveryServer(var defaultMode: String = "e2ee") {
    /**
     * [members] are device identities. A group has [kind] `group`, its accounts with their roles in [accounts] (the
     * creator is `owner`) and a member list version in [membersVersion].
     */
    class Conversation(
        val id: String, var mode: String, var epoch: Long, val members: java.util.TreeSet<String>,
        val kind: String = "direct", val accounts: java.util.TreeMap<String, String> = java.util.TreeMap(), var membersVersion: Long = 0,
    )

    class Posted(val conversationId: String, val epoch: Long, val payload: ByteArray, val escrow: ByteArray?, val clientMsgId: String, val sender: String, val expiresAtMs: Long? = null)

    private val lock = Any()
    private val keyPackages = HashMap<String, LinkedHashMap<String, ArrayDeque<ByteArray>>>() // account -> device -> packages
    private val conversations = LinkedHashMap<String, Conversation>()
    private val inboxes = HashMap<String, MutableList<InboxItem>>() // identity -> items
    private val lastWelcome = HashMap<String, ByteArray>()
    private var cursor = 0L
    private var conversationCounter = 0

    /** Every application message the server accepted, in order. */
    val messages = mutableListOf<Posted>()
    /** Every `postMessage` call that reached the server, also the ones answered with an error. */
    val postAttempts = mutableListOf<Posted>()

    /** Every commit post that reached the server (accepted or not), as `(identity, conversationId, epoch)`. */
    val commitPosts = mutableListOf<Triple<String, String, Long>>()

    /** The `addDevices` of every commit post, in order (also refused ones). */
    val commitAdds = mutableListOf<List<String>>()
    /** The `removeDevices` of every commit post, in order. */
    val commitRemoves = mutableListOf<List<String>>()

    /** Calls in order, as `"<identity> <call>"`. */
    val calls = mutableListOf<String>()

    /** What each `received` call reported, as `(identity, [(conversationId, seq)])`, also the calls that were answered with an error. */
    val receivedReports = mutableListOf<Pair<String, List<Pair<String, Long>>>>()
    private val receivedOnce = HashSet<String>()

    /** The next `received` calls fail with a server error, after they are recorded. */
    var failNextReceived = 0

    var rejectNextCommits = 0
    var loseNextCommitResponses = 0

    /**
     * The next commit requests time out on the client before they reach the server: the client gets a network
     * error and nothing is applied. They stay in flight until [releaseHeldCommits] lands them (a request that
     * arrives after the client gave up), or for ever.
     */
    var holdNextCommitRequests = 0

    /** The next commit post is refused with this error before anything is applied. */
    var failNextCommitPost: ServerException? = null

    private class HeldCommit(val identity: String, val id: String, val epoch: Long, val commit: ByteArray, val welcome: ByteArray?, val add: List<String>, val remove: List<String>)
    private val held = mutableListOf<HeldCommit>()

    /** Runs right after a commit is applied, before the reply leaves (a test throws here to model a kill). */
    var afterCommitApplied: (() -> Unit)? = null
    var failNextMessages = 0

    /** The account is suspended: the client answers every signed-in call with the "not now" failure (status 0, `network`, suspended). */
    @Volatile var suspended = false

    /** Runs right after a message is accepted, before the reply leaves (a test throws here to model a kill). */
    var afterMessageApplied: (() -> Unit)? = null

    /** The server's escrow check (`400 escrow_required` / `400 escrow_forbidden`), as in the Go server. */
    var enforceEscrow = true

    private val revoked = mutableSetOf<String>()
    private val stale = mutableSetOf<String>()

    /** A device not seen for 30 days (spec: stale): it is no longer active, and a member device that is stale is listed in `staleDevices`. */
    fun markStale(accountId: String, deviceId: String) = synchronized(lock) { stale += "$accountId/$deviceId"; Unit }

    /** `(missingDevices, staleDevices)` of a conversation as the server computes them. Call with [lock] held. */
    private fun deviceLists(c: Conversation): Pair<List<String>, List<String>> {
        val accounts = (if (c.kind == "group") c.accounts.keys else c.members.map { it.substringBefore('/') }.toSet())
        fun inactive(identity: String) = identity in revoked || identity in stale
        val missing = accounts.flatMap { a -> keyPackages[a].orEmpty().keys.map { "$a/$it" } }
            .filter { it !in c.members && !inactive(it) }.map { it.substringAfter('/') }.sorted()
        val staleMembers = c.members.filter { inactive(it) }.map { it.substringAfter('/') }.sorted()
        return missing to staleMembers
    }

    /** Devices the next message answer reports as missing, instead of the computed list (null: computed). */
    var missingDevicesOverride: List<String>? = null

    /** Removes a device from `GET /v1/devices` (a revoked device). Its group membership is the clients' business. */
    fun revokeDevice(accountId: String, deviceId: String) = synchronized(lock) { revoked += "$accountId/$deviceId"; Unit }
    /** Rewrites what `GET /v1/devices` answers (an empty, partial or recent list), for one account's view. */
    var deviceListOverride: ((List<DeviceRecord>) -> List<DeviceRecord>)? = null
    var failNextInboxReads = 0
    var failConversationLookup: ServerException? = null

    /** Rewrites what `GET /v1/conversations/{id}` answers for a group (a server that lies about the list). */
    var groupInfoOverride: ((ConversationInfo) -> ConversationInfo)? = null

    /** Runs on every call, before it is served (lock checks, blocking). */
    var onCall: (suspend (identity: String, call: String) -> Unit)? = null

    fun conversation(id: String): Conversation? = synchronized(lock) { conversations[id] }

    /** Accounts the server skips silently when a group is created (they blocked the creator). */
    var groupSkipAccounts: Set<String> = emptySet()

    /** The server's member list of a group changes (an account leaves or is removed): the version rises by one. */
    fun removeGroupAccount(id: String, account: String) = synchronized(lock) {
        val c = conversations.getValue(id)
        c.accounts.remove(account)
        c.members.removeAll { it.startsWith("$account/") }
        c.membersVersion += 1
    }

    /** Raises a group's member list version without changing it (a change another client made; the list is what it was). */
    fun touchGroupVersion(id: String, by: Long = 1) = synchronized(lock) { conversations.getValue(id).membersVersion += by }

    fun conversationIds(): List<String> = synchronized(lock) { conversations.keys.sorted() }

    fun pending(identity: String): List<InboxItem> = synchronized(lock) { inboxes[identity].orEmpty().toList() }

    /** Empties a device's inbox without delivering it (the server answers an empty inbox). */
    fun dropPending(identity: String) = synchronized(lock) { inboxes[identity]?.clear(); Unit }

    /** Puts an item into a device's inbox directly (a server that lies about the sender, a re-delivery). */
    fun inject(identity: String, make: (cursor: Long) -> InboxItem): InboxItem = synchronized(lock) {
        cursor += 1
        make(cursor).also { inboxes.getOrPut(identity) { mutableListOf() }.add(it) }
    }

    /** Rewrites a device's waiting items (a server that lies about the sender or the conversation). */
    fun rewrite(identity: String, transform: (InboxItem) -> InboxItem) = synchronized(lock) {
        inboxes[identity]?.replaceAll(transform)
    }

    private fun deliver(to: String, kind: String, conversationId: String, epoch: Long, from: String, payload: ByteArray, seq: Long? = null) {
        cursor += 1
        val (account, device) = from.split("/", limit = 2)
        inboxes.getOrPut(to) { mutableListOf() }
            .add(InboxItem(cursor, kind, conversationId, seq, epoch, account, device, payload, Instant.ofEpochMilli(1_700_000_000_000)))
    }

    /** A stored `members` item: empty payload, only the new member list version (a group's membership changed). */
    fun deliverMembers(to: String, conversationId: String, membersVersion: Long, from: String = "acc-ana/ana1") = synchronized(lock) {
        cursor += 1
        val (account, device) = from.split("/", limit = 2)
        inboxes.getOrPut(to) { mutableListOf() }.add(
            InboxItem(
                cursor, "members", conversationId, null, 0, account, device, ByteArray(0), Instant.ofEpochMilli(1_700_000_000_000), membersVersion,
            ),
        )
    }

    private fun deliverMembersLocked(to: String, conversationId: String, membersVersion: Long, from: String) {
        cursor += 1
        val (account, device) = from.split("/", limit = 2)
        inboxes.getOrPut(to) { mutableListOf() }.add(
            InboxItem(cursor, "members", conversationId, null, 0, account, device, ByteArray(0), Instant.ofEpochMilli(1_700_000_000_000), membersVersion),
        )
    }

    /** A second, different welcome for [conversationId] (the last one with a byte appended) to [to]. */
    fun deliverWelcomeCopy(to: String, conversationId: String, from: String = "acc-ana/ana1") = synchronized(lock) {
        val c = conversations.getValue(conversationId)
        deliver(to, "welcome", conversationId, c.epoch, from, (lastWelcome[conversationId] ?: ByteArray(0)) + byteArrayOf(0))
    }

    fun api(accountId: String, deviceId: String): DeliveryApi = Api(accountId, deviceId)

    /** Lands every held commit request, in order. Returns each one's outcome: the new epoch, or the error. */
    fun releaseHeldCommits(): List<Result<Long>> = synchronized(lock) {
        val out = held.map { h -> runCatching { applyCommit(h.identity, h.id, h.epoch, h.commit, h.welcome, h.add, h.remove) } }
        held.clear()
        out
    }

    private fun accountOf(deviceId: String): String =
        keyPackages.entries.firstOrNull { deviceId in it.value }?.key ?: error("unknown device $deviceId")

    /** The server's commit handling. Call with [lock] held. */
    private fun applyCommit(
        identity: String, id: String, epoch: Long, commit: ByteArray, welcome: ByteArray?, addDevices: List<String>, removeDevices: List<String>,
    ): Long {
        commitPosts += Triple(identity, id, epoch)
        commitAdds += addDevices
        commitRemoves += removeDevices
        val c = conversations[id] ?: throw ServerException(404, "not_found", null, null)
        if (rejectNextCommits > 0) {
            rejectNextCommits -= 1
            throw ServerException(409, "stale_epoch", null, null)
        }
        if (epoch != c.epoch) throw ServerException(409, "stale_epoch", null, null)
        val before = c.members.toList()
        val added = addDevices.map { "${accountOf(it)}/$it" }
        // A group: devices of current member accounts only.
        if (c.kind == "group" && added.any { it.substringBefore('/') !in c.accounts }) throw ServerException(403, "forbidden", null, null)
        val removed = c.members.filter { m -> removeDevices.any { m.endsWith("/$it") } }
        // A group: only the sender's own devices, or devices of accounts that are no longer members; anything else (an unknown ID too) is refused.
        if (c.kind == "group") {
            val sender = identity.substringBefore('/')
            for (d in removeDevices) {
                val holder = c.members.firstOrNull { it.endsWith("/$d") }?.substringBefore('/') ?: throw ServerException(403, "forbidden", null, null)
                val inactive = "$holder/$d" in revoked || "$holder/$d" in stale
                if (holder != sender && holder in c.accounts && !inactive) throw ServerException(403, "forbidden", null, null)
            }
        }
        before.forEach { deliver(it, "commit", id, epoch, identity, commit) }
        c.members.removeAll(removed.toSet())
        c.members.addAll(added)
        c.epoch += 1
        if (welcome != null) { lastWelcome[id] = welcome; added.forEach { deliver(it, "welcome", id, c.epoch, identity, welcome) } }
        return c.epoch
    }

    private inner class Api(val account: String, val device: String) : DeliveryApi {
        val identity = "$account/$device"

        private suspend fun call(name: String) {
            synchronized(lock) { calls += "$identity $name" }
            if (this@FakeDeliveryServer.suspended) throw ServerException(0, "network", null, null, suspended = true)
            onCall?.invoke(identity, name)
        }

        override suspend fun uploadKeyPackages(keyPackages: List<ByteArray>): Int {
            call("uploadKeyPackages")
            return synchronized(lock) {
                val q = this@FakeDeliveryServer.keyPackages.getOrPut(account) { linkedMapOf() }.getOrPut(device) { ArrayDeque() }
                q.addAll(keyPackages)
                q.size
            }
        }

        override suspend fun keyPackageCount(): Int {
            call("keyPackageCount")
            return synchronized(lock) { keyPackages[account]?.get(device)?.size ?: 0 }
        }

        override suspend fun claimKeyPackages(accountId: String, deviceIds: List<String>?): Map<String, ByteArray> {
            call("claimKeyPackages")
            return synchronized(lock) {
                val out = linkedMapOf<String, ByteArray>()
                keyPackages[accountId].orEmpty().forEach { (d, q) ->
                    if (deviceIds != null && d !in deviceIds) return@forEach
                    q.removeFirstOrNull()?.let { out[d] = it }
                }
                out
            }
        }

        override suspend fun createConversation(peerAccountId: String): ConversationInfo {
            call("createConversation")
            return synchronized(lock) {
                conversationCounter += 1
                val id = "conv-%04d".format(conversationCounter)
                conversations[id] = Conversation(id, defaultMode, 0, java.util.TreeSet(listOf(identity)))
                ConversationInfo(id, defaultMode, 0)
            }
        }

        override suspend fun createGroup(accounts: List<String>): ConversationInfo {
            call("createGroup")
            return synchronized(lock) {
                if (accounts.isEmpty() || accounts.size > 99 || accounts.toSet().size != accounts.size || account in accounts) {
                    throw ServerException(400, "bad_request", null, null)
                }
                if (accounts.any { it !in keyPackages }) throw ServerException(404, "not_found", null, null)
                conversationCounter += 1
                val id = "conv-%04d".format(conversationCounter)
                val kept = accounts.filter { it !in groupSkipAccounts }
                val roles = java.util.TreeMap<String, String>().apply { put(account, "owner"); kept.forEach { put(it, "member") } }
                conversations[id] = Conversation(id, defaultMode, 0, java.util.TreeSet(listOf(identity)), "group", roles)
                ConversationInfo(id, defaultMode, 0, "group")
            }
        }

        override suspend fun conversation(id: String): ConversationInfo {
            call("conversation")
            failConversationLookup?.let { throw it }
            return synchronized(lock) {
                val c = conversations[id] ?: throw ServerException(404, "not_found", null, null)
                val (missing, staleList) = deviceLists(c)
                if (c.kind != "group") return@synchronized ConversationInfo(c.id, c.mode, c.epoch, missingDevices = missing, staleDevices = staleList)
                if (account !in c.accounts) throw ServerException(404, "not_found", null, null)
                val info = ConversationInfo(c.id, c.mode, c.epoch, "group", c.accounts.map { (a, r) -> GroupMemberInfo(a, r) }, c.membersVersion, missing, staleList)
                groupInfoOverride?.invoke(info) ?: info
            }
        }

        private fun groupFor(id: String): Conversation {
            val c = conversations[id] ?: throw ServerException(404, "not_found", null, null)
            if (account !in c.accounts) throw ServerException(404, "not_found", null, null)
            if (c.kind != "group") throw ServerException(400, "bad_request", null, null)
            return c
        }

        /** The version rises and every member device present before the change gets a `members` item; a removed account's devices leave at once. */
        private fun bumped(c: Conversation, removedAccount: String? = null): Long {
            val before = c.members.toList()
            c.membersVersion += 1
            before.forEach { deliverMembersLocked(it, c.id, c.membersVersion, identity) }
            if (removedAccount != null) c.members.removeAll { it.startsWith("$removedAccount/") }
            return c.membersVersion
        }

        override suspend fun addAccounts(id: String, accounts: List<String>): MembersChange {
            call("addAccounts")
            return synchronized(lock) {
                val c = groupFor(id)
                if (c.accounts[account] == "member") throw ServerException(403, "forbidden", null, null)
                if (accounts.any { it !in keyPackages }) throw ServerException(404, "not_found", null, null)
                val fresh = accounts.filter { it !in c.accounts }.distinct()
                if (c.accounts.size + fresh.size > 100) throw ServerException(409, "group_full", null, null)
                if (fresh.isEmpty()) return@synchronized MembersChange(c.membersVersion, false)
                fresh.forEach { c.accounts[it] = "member" }
                MembersChange(bumped(c), false)
            }
        }

        override suspend fun removeAccount(id: String, account: String): MembersChange {
            call("removeAccount")
            return synchronized(lock) {
                val c = groupFor(id)
                val mine = c.accounts.getValue(this.account)
                val target = c.accounts[account] ?: throw ServerException(404, "not_found", null, null)
                if (account == this.account) {
                    if (mine == "owner" && c.accounts.size > 1) throw ServerException(409, "owner_must_transfer", null, null)
                } else {
                    val allowed = (mine == "owner" && target != "owner") || (mine == "admin" && target == "member")
                    if (!allowed) throw ServerException(403, "forbidden", null, null)
                }
                c.accounts.remove(account)
                val version = bumped(c, account)
                if (c.accounts.isEmpty()) { conversations.remove(id); return@synchronized MembersChange(version, true) }
                MembersChange(version, false)
            }
        }

        override suspend fun setRole(id: String, account: String, role: String): MembersChange {
            call("setRole")
            return synchronized(lock) {
                val c = groupFor(id)
                if (c.accounts[this.account] != "owner") throw ServerException(403, "forbidden", null, null)
                if (account == this.account || role !in setOf("owner", "admin", "member")) throw ServerException(400, "bad_request", null, null)
                val current = c.accounts[account] ?: throw ServerException(404, "not_found", null, null)
                if (current == role) return@synchronized MembersChange(c.membersVersion, false)
                c.accounts[account] = role
                if (role == "owner") c.accounts[this.account] = "admin"
                MembersChange(bumped(c), false)
            }
        }

        override suspend fun postCommit(
            id: String, epoch: Long, commit: ByteArray, welcome: ByteArray?, addDevices: List<String>, removeDevices: List<String>,
        ): Long {
            call("postCommit")
            var lose = false
            val newEpoch = synchronized(lock) {
                failNextCommitPost?.let { failNextCommitPost = null; throw it }
                if (holdNextCommitRequests > 0) {
                    holdNextCommitRequests -= 1
                    held += HeldCommit(identity, id, epoch, commit, welcome, addDevices, removeDevices)
                    throw ServerException(0, "timeout", null, null)
                }
                val e = applyCommit(identity, id, epoch, commit, welcome, addDevices, removeDevices)
                if (loseNextCommitResponses > 0) { loseNextCommitResponses -= 1; lose = true }
                e
            }
            afterCommitApplied?.invoke()
            if (lose) throw ServerException(0, "network", null, null)
            return newEpoch
        }

        override suspend fun postMessage(id: String, epoch: Long, ciphertext: ByteArray, escrow: ByteArray?, clientMsgId: String): Long =
            postMessage(id, epoch, ciphertext, escrow, clientMsgId, null)

        override suspend fun postMessage(id: String, epoch: Long, ciphertext: ByteArray, escrow: ByteArray?, clientMsgId: String, expiresAtMs: Long?): Long =
            postMessageReport(id, epoch, ciphertext, escrow, clientMsgId, expiresAtMs).seq

        override suspend fun postMessageReport(id: String, epoch: Long, ciphertext: ByteArray, escrow: ByteArray?, clientMsgId: String, expiresAtMs: Long?): PostedMessage {
            call("postMessage")
            if (suspended) throw ServerException(0, "network", null, null, suspended = true)
            val seq = synchronized(lock) {
                postAttempts += Posted(id, epoch, ciphertext, escrow, clientMsgId, identity, expiresAtMs)
                if (failNextMessages > 0) {
                    failNextMessages -= 1
                    throw ServerException(503, "unavailable", null, null)
                }
                val c = conversations[id] ?: throw ServerException(404, "not_found", null, null)
                if (enforceEscrow) {
                    if (c.mode == "server_readable" && escrow == null) throw ServerException(400, "escrow_required", null, null)
                    if (c.mode == "e2ee" && escrow != null) throw ServerException(400, "escrow_forbidden", null, null)
                }
                // The client message ID makes a retry idempotent: the same message is stored and delivered once.
                val index = messages.filter { it.conversationId == id }.indexOfFirst { it.clientMsgId == clientMsgId }
                if (index >= 0) return@synchronized (index + 1).toLong()
                if (epoch != c.epoch) throw ServerException(409, "stale_epoch", null, null)
                messages += Posted(id, epoch, ciphertext, escrow, clientMsgId, identity, expiresAtMs)
                val seq = messages.count { it.conversationId == id }.toLong()
                c.members.filter { it != identity }.forEach { deliver(it, "message", id, epoch, identity, ciphertext, seq) }
                seq
            }
            afterMessageApplied?.invoke()
            val missing = missingDevicesOverride ?: synchronized(lock) { conversations[id]?.let { deviceLists(it).first }.orEmpty() }
            return PostedMessage(seq, missing)
        }

        override suspend fun inbox(after: Long?, limit: Int): InboxPage {
            call("inbox")
            return synchronized(lock) {
                if (failNextInboxReads > 0) {
                    failNextInboxReads -= 1
                    throw ServerException(503, "unavailable", null, null)
                }
                val all = inboxes[identity].orEmpty().filter { after == null || it.cursor > after }.sortedBy { it.cursor }
                InboxPage(all.take(limit), all.size > limit)
            }
        }

        override suspend fun ack(upTo: Long) {
            call("ack")
            synchronized(lock) { inboxes[identity]?.removeAll { it.cursor <= upTo } }
        }

        /**
         * Like the real server: an entry counts when this device's inbox holds that message from another account, once per
         * (message, recipient account); the sending device then gets a `delivered` item from this identity.
         */
        override suspend fun received(messages: List<ReceivedRef>) {
            call("received")
            synchronized(lock) {
                receivedReports += identity to messages.map { it.conversationId to it.seq }
                if (failNextReceived > 0) {
                    failNextReceived -= 1
                    throw ServerException(503, "unavailable", null, null)
                }
                for (ref in messages) {
                    val item = inboxes[identity].orEmpty().firstOrNull { it.kind == "message" && it.conversationId == ref.conversationId && it.seq == ref.seq } ?: continue
                    if (item.senderAccountId == account) continue
                    if (!receivedOnce.add("${ref.conversationId}/${ref.seq}/$account")) continue
                    val posted = this@FakeDeliveryServer.messages.filter { it.conversationId == ref.conversationId }.getOrNull((ref.seq - 1).toInt())
                    val payload = if (posted == null) "{}" else """{"clientMsgID":"${posted.clientMsgId}"}"""
                    deliver("${item.senderAccountId}/${item.senderDeviceId}", "delivered", ref.conversationId, 0, identity, payload.encodeToByteArray(), ref.seq)
                }
            }
        }

        override suspend fun devices(): List<DeviceRecord> {
            call("devices")
            val list = synchronized(lock) {
                keyPackages[account].orEmpty().keys.filter { "$account/$it" !in revoked }.map { DeviceRecord(it, it, "android", Instant.EPOCH, null, it == device) }
            }
            return deviceListOverride?.invoke(list) ?: list
        }

        override suspend fun uploadAttachment(bytes: InputStream, length: Long): AttachmentRef = throw UnsupportedOperationException()
        override suspend fun downloadAttachment(id: String, fromByte: Long): InputStream = throw UnsupportedOperationException()
    }
}
