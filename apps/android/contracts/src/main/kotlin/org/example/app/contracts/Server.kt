package org.example.app.contracts

import java.io.InputStream
import java.time.Instant
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.serialization.json.JsonObject

// Server wire types used across lanes (server design section 7).

/**
 * [suspended] marks the "not now" answer of a suspended account: it is status `0` and code `network` like being offline, so
 * every caller retries it as it retries a lost connection, and nobody reads it as a refusal. Only a queue that counts
 * attempts (the outbox) looks at the flag, to not use the attempts up.
 */
class ServerException(val status: Int, val code: String, val retryAfter: Int?, val details: Map<String, Long>?, val suspended: Boolean = false) : Exception(code)

/**
 * [kind] is `message`, `commit`, `welcome` or `members`. A `members` item has an empty payload and carries
 * [membersVersion] only; the client then reads the conversation.
 */
class InboxItem(
    val cursor: Long,
    val kind: String,
    val conversationId: String,
    val seq: Long?,
    val epoch: Long,
    val senderAccountId: String,
    val senderDeviceId: String,
    val payload: ByteArray,
    val sentAt: Instant,
    val membersVersion: Long? = null,
    /** Kind `devices.changed` only: the account that got a new device, and the conversations shared with it. */
    val devicesAccountId: String? = null,
    val devicesConversations: List<String> = emptyList(),
)

/** A contact (or own) account got a new device: these conversations may need it added. An unsigned hint; the server is asked. */
class DevicesChangedEvent(val accountId: String, val conversations: List<String>)

/** The `devices.changed` event of an inbox item; null for any other kind. */
fun InboxItem.devicesChangedEvent(): DevicesChangedEvent? =
    if (kind == "devices.changed") DevicesChangedEvent(devicesAccountId.orEmpty(), devicesConversations.ifEmpty { listOf(conversationId).filter { it.isNotEmpty() } }) else null

/** A group's member list changed: fetch it. [membersVersion] is the server's version after the change. */
class MembersEvent(val conversationId: String, val membersVersion: Long, val actor: String? = null)

/** The `members` event of an inbox item; null for any other kind or a `members` item without a version. */
fun InboxItem.membersEvent(): MembersEvent? =
    if (kind == "members" && membersVersion != null) MembersEvent(conversationId, membersVersion, senderAccountId.takeIf { it.isNotEmpty() }) else null

sealed interface ServerEvent {
    class Inbox(val item: InboxItem) : ServerEvent
    class DeviceRevoked(val deviceId: String) : ServerEvent
    class CallRing(val callId: String, val fromAccountId: String, val fromDeviceId: String, val video: Boolean, val payload: ByteArray) : ServerEvent
    class CallAnswered(val callId: String, val deviceId: String, val payload: ByteArray) : ServerEvent
    class CallSignal(val callId: String, val fromDeviceId: String, val payload: ByteArray) : ServerEvent
    class CallRinging(val callId: String) : ServerEvent
    class CallEnded(val callId: String, val reason: String) : ServerEvent
    /** A typing or presence signal: an MLS application message the server cannot read, never stored. */
    class ConvEphemeral(
        val conversationId: String, val epoch: Long, val fromAccountId: String, val fromDeviceId: String, val ciphertext: ByteArray,
    ) : ServerEvent
}

enum class ConnectionState { Connecting, Connected, Disconnected, Revoked, Replaced }

interface LiveSocket {
    val events: Flow<ServerEvent>
    val states: StateFlow<ConnectionState>

    /** Returns the ack data. */
    suspend fun send(type: String, data: JsonObject): JsonObject?
}

/**
 * Sends a `conv.ephemeral` frame (design 7.3): [ciphertext] is base64url without padding, at most 4 KiB decoded. The
 * server answers with an ack, or `bad_request`, or `not_found` for a conversation the sender is not a member of.
 */
suspend fun LiveSocket.sendEphemeral(conversationId: String, epoch: Long, ciphertext: ByteArray) {
    send(
        "conv.ephemeral",
        kotlinx.serialization.json.buildJsonObject {
            put("conversationID", kotlinx.serialization.json.JsonPrimitive(conversationId))
            put("epoch", kotlinx.serialization.json.JsonPrimitive(epoch))
            put("ciphertext", kotlinx.serialization.json.JsonPrimitive(java.util.Base64.getUrlEncoder().withoutPadding().encodeToString(ciphertext)))
        },
    )
}

/** Implemented by `:net`, used by `:messaging`. */
interface DeliveryApi {
    suspend fun uploadKeyPackages(keyPackages: List<ByteArray>): Int
    suspend fun keyPackageCount(): Int

    /** Maps device ID to its KeyPackage. */
    suspend fun claimKeyPackages(accountId: String, deviceIds: List<String>? = null): Map<String, ByteArray>
    suspend fun createConversation(peerAccountId: String): ConversationInfo
    /** A group conversation with the [accounts] (1 to 99 others); the caller is its owner. */
    suspend fun createGroup(accounts: List<String>): ConversationInfo = throw UnsupportedOperationException("groups")
    suspend fun conversation(id: String): ConversationInfo
    /** Owner or admin. Accounts already in are skipped. `group_full` over 100 accounts. */
    suspend fun addAccounts(id: String, accounts: List<String>): MembersChange = throw UnsupportedOperationException("groups")
    /** Removes [account], or leaves when it is the caller's own. `forbidden`, `owner_must_transfer`, `not_found`. */
    suspend fun removeAccount(id: String, account: String): MembersChange = throw UnsupportedOperationException("groups")
    /** Owner only; [role] is a [GroupRoleWire] value. */
    suspend fun setRole(id: String, account: String, role: String): MembersChange = throw UnsupportedOperationException("groups")
    suspend fun postCommit(id: String, epoch: Long, commit: ByteArray, welcome: ByteArray?, addDevices: List<String>, removeDevices: List<String>): Long
    suspend fun postMessage(id: String, epoch: Long, ciphertext: ByteArray, escrow: ByteArray?, clientMsgId: String): Long

    /**
     * Like the five-argument form, with the time (epoch milliseconds) after which the server may delete undelivered
     * copies (`expiresAt`, a disappearing message). The default ignores it, for implementations that predate it.
     */
    suspend fun postMessage(
        id: String, epoch: Long, ciphertext: ByteArray, escrow: ByteArray?, clientMsgId: String, expiresAtMs: Long?,
    ): Long = postMessage(id, epoch, ciphertext, escrow, clientMsgId)

    /**
     * Like the six-argument form, with the devices the server says the conversation is missing
     * (`missingDevices` of the send response). The default has none, for implementations that predate it.
     */
    suspend fun postMessageReport(
        id: String, epoch: Long, ciphertext: ByteArray, escrow: ByteArray?, clientMsgId: String, expiresAtMs: Long?,
    ): PostedMessage {
        val seq = if (expiresAtMs == null) postMessage(id, epoch, ciphertext, escrow, clientMsgId)
        else postMessage(id, epoch, ciphertext, escrow, clientMsgId, expiresAtMs)
        return PostedMessage(seq, emptyList())
    }
    suspend fun inbox(after: Long?, limit: Int = 100): InboxPage
    suspend fun ack(upTo: Long)

    /**
     * `POST /v1/inbox/received`: tells the server this device holds these messages (at most 100), so it can tell their
     * senders. Must come before the items are acked. The default does nothing, for implementations that predate it.
     */
    suspend fun received(messages: List<ReceivedRef>) {}
    suspend fun devices(): List<DeviceRecord>
    suspend fun uploadAttachment(bytes: InputStream, length: Long): AttachmentRef
    suspend fun downloadAttachment(id: String, fromByte: Long): InputStream

    /** `POST /v1/attachments?kind=profile`: the full-size profile photo, already encrypted. It does not expire, so `expiresAt` is null. */
    suspend fun uploadProfileAttachment(bytes: InputStream, length: Long): AttachmentRef = throw UnsupportedOperationException()

    /** `GET` with `Range: bytes=from-toInclusive`. The caller closes the stream and refuses a body longer than the range. */
    suspend fun downloadAttachmentRange(id: String, from: Long, toInclusive: Long): InputStream = throw UnsupportedOperationException()

    /** `DELETE /v1/attachments/profile`: removes the account's full-size profile photo on the server. */
    suspend fun deleteProfileAttachment() {}

    /** `PUT /v1/me/photo`: the small profile photo (JPEG), stored unencrypted for the server operator. The default does nothing. */
    suspend fun putMyPhoto(jpeg: ByteArray) {}

    /** `DELETE /v1/me/photo`: removes that copy. The default does nothing. */
    suspend fun deleteMyPhoto() {}
}

/**
 * [mode] is `e2ee` or `server_readable`. [kind] is `direct` (members empty, no version) or `group`, with the server's
 * member list and its [membersVersion] from one snapshot.
 */
class ConversationInfo(
    val conversationId: String, val mode: String, val epoch: Long,
    val kind: String = "direct", val members: List<GroupMemberInfo> = emptyList(), val membersVersion: Long? = null,
    /** Active devices of member accounts that are not in the group yet (empty from an older server). */
    val missingDevices: List<String> = emptyList(),
    /** Devices in the group that are stale, revoked or deleted (empty from an older server). */
    val staleDevices: List<String> = emptyList(),
)

/** The answer of a message post: its [seq] and the [missingDevices] the server reports for the conversation. */
class PostedMessage(val seq: Long, val missingDevices: List<String>)

/** Role names on the wire. */
object GroupRoleWire {
    const val OWNER = "owner"
    const val ADMIN = "admin"
    const val MEMBER = "member"
}

/** One member of a group as the server lists it. [role] is a [GroupRoleWire] value. */
class GroupMemberInfo(val account: String, val role: String)

/** The answer of a membership change: the new member list version, and whether the group is gone (the last member left). */
class MembersChange(val membersVersion: Long, val deleted: Boolean)

class InboxPage(val items: List<InboxItem>, val more: Boolean)

/** A message this device holds, as the server numbers it. */
class ReceivedRef(val conversationId: String, val seq: Long)

class DeviceRecord(
    val id: String,
    val name: String,
    val platform: String,
    val createdAt: Instant,
    val lastSeenAt: Instant?,
    val current: Boolean,
)

/** [expiresAt] is null for a profile photo, which does not expire with message retention. */
class AttachmentRef(val id: String, val expiresAt: Instant?)
