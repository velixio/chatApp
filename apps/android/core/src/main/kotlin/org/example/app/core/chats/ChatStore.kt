package org.example.app.core.chats

import kotlinx.coroutines.flow.StateFlow
import org.example.app.core.settings.MediaKind

enum class IncomingCallDecision {
    /** Show the call screen. */
    Ring,
    /** Don't ring; record a missed call in the message request. */
    SilentMissed,
}

/** Chats, contacts and message requests. `SampleChatStore` now; the real MLS-backed store later. */
interface ChatStore {
    val me: Contact
    /** [me] as it changes: the person's own name shows from here, so a new name appears without a restart. */
    val meState: StateFlow<Contact>
    /** Puts the person's own display name in the store (and on disk); the server call is the caller's. */
    fun setMyDisplayName(name: String)
    /** The name stored for the person's own account, or "" when none is known (then [me] shows the fallback "You"). */
    val myStoredName: String
    val contacts: StateFlow<List<Contact>>
    val folders: StateFlow<List<ChatFolder>>
    /** Every chat, requests (a first message from a non-contact) included; pinned first, then newest first. Archived chats are included: see [ChatListOrder.visible]. */
    val chats: StateFlow<List<Chat>>
    /** The chats of [chats] that are still message requests (not in the contacts); they also show in [chats]. */
    val requests: StateFlow<List<Chat>>
    /** Account IDs this device has blocked. */
    val blockedIds: StateFlow<Set<String>>
    val reportedChatIds: StateFlow<Set<String>>
    /** Chats muted on this device (requests included): notifications stay quiet and the launcher badge skips them. */
    val mutedChatIds: StateFlow<Set<String>>

    /** The chats a folder shows: archived chats are in the archive, not in any folder. */
    fun chats(folder: ChatFolder): List<Chat> = ChatListOrder.visible(chats.value, archive = false).filter { chat ->
        when (folder.kind) {
            ChatFolder.Kind.All -> true
            ChatFolder.Kind.Unread -> chat.isUnread
            ChatFolder.Kind.Custom -> folder.id in chat.folderIds
        }
    }

    /** Number shown on the Unread chip. */
    fun unreadChatCount(): Int = ChatListOrder.visible(chats.value, archive = false).count { it.isUnread }

    /** Pins or unpins. Returns false, changing nothing, when pinning would make more than [ChatListOrder.MAX_PINS]. */
    fun setPinned(chatId: String, pinned: Boolean): Boolean
    fun setMuted(chatId: String, muted: Boolean)
    /** An archived chat still receives, stores and counts messages; it just leaves the main list. */
    fun setArchived(chatId: String, archived: Boolean)
    /** Saves the unsent composer text for the chat; null or blank removes it. */
    fun setDraft(chatId: String, text: String?)

    fun chat(id: String): Chat?
    fun contact(id: String): Contact?
    /** Fills a blank username and name of [accountId] from the server, once per process; a saved name is kept. */
    fun ensureProfile(accountId: String) {}

    /**
     * The name to show for an account: a contact's, or in a group the member's own profile name. Null when nothing is
     * known (the screens then say "Someone").
     */
    fun personName(accountId: String): String? = contact(accountId)?.displayName

    /** Who in a group got and read my message, with the times; empty for a message with no receipt and for a one-to-one chat. Reads storage: call it off the main thread. */
    fun messageReceipts(messageId: String): List<MessageReceipt> = emptyList()

    /** Up to `limit` messages before `messageId` (the newest if null), oldest first. */
    fun messages(chatId: String, before: String?, limit: Int): List<Message>
    fun searchMessages(query: String, limit: Int): List<MessageHit>
    fun send(content: MessageContent, chatId: String, replyTo: String? = null)
    fun sendAttachment(path: String, kind: MediaKind, chatId: String)
    /** Like [sendAttachment] with a caption (null or blank: none). A store that keeps no captions ignores it. */
    fun sendAttachment(path: String, kind: MediaKind, chatId: String, caption: String?) = sendAttachment(path, kind, chatId)
    /** The largest attachment the server takes, in bytes: a video above it is refused before anything is staged. */
    val attachmentLimitBytes: Long get() = 104_857_600L
    /**
     * Sends a preview's plan ([SendPlan.plan]) in order: each attachment, the caption in the first one's message. The
     * default does them one after the other; a store that creates attachments asynchronously keeps the order.
     */
    fun sendBatch(sends: List<SendPlan.Send>, chatId: String) {
        for (item in sends) sendAttachment(item.picked.path, item.picked.kind, chatId, item.caption)
    }
    /**
     * The fraction (0.0 to 1.0) uploaded of each outgoing attachment that is still uploading, by message id. A message
     * is in the map from the moment it shows as sending until it is queued, failed or cancelled.
     */
    val uploadProgress: StateFlow<Map<String, Double>> get() = NO_UPLOADS
    /**
     * Cancel on an outgoing attachment: while it is queued or uploading it stops, and the message, its staged files and
     * any encrypted copy are removed (the other side never sees it). Once it is sent this does nothing.
     */
    fun cancelUpload(messageId: String) {}
    /**
     * The last attachment in [chatId] that was dropped (too big, unreadable) and not yet shown, or null. It is kept until
     * the chat screen has shown it and calls [takeSendProblem], so leaving the chat early loses nothing. A message that
     * failed but is kept shows as [DeliveryStatus.Failed] instead.
     */
    fun sendProblem(chatId: String): kotlinx.coroutines.flow.Flow<SendProblem.Reason?> = kotlinx.coroutines.flow.flowOf(null)
    /** Forgets the problem of [chatId] once it has been shown. */
    fun takeSendProblem(chatId: String) {}
    fun react(emoji: String, messageId: String, chatId: String)
    /** Sends a poll ([PollRules.build] made [question] and [options]). A store that has no polls ignores it. */
    fun sendPoll(question: String, options: List<PollOption>, multi: Boolean, chatId: String) {}
    /** Sets my answer to a poll: [optionIds] replaces my earlier one, empty takes it back. */
    fun vote(pollId: String, chatId: String, optionIds: List<String>) {}
    fun edit(messageId: String, chatId: String, text: String)
    /** Delete for everyone: my own message, as it was. The caller checked [DeleteRules]; a receiver checks it again. */
    fun delete(messageId: String, chatId: String)
    /** Delete for me: removes any message from this device only, with its media. Nothing is sent. */
    fun deleteForMe(messageId: String, chatId: String)
    fun download(messageId: String, chatId: String)
    /** Puts a message that failed to send back in the queue (`DeliveryStatus.Failed`). Same message, same wire format. */
    fun retrySend(messageId: String) {}
    /** Suspends until every write (react, edit, delete, retry) started so far has landed in the database. Default: nothing to wait for. */
    suspend fun awaitWrites() {}
    fun recordCall(summary: CallSummary, contactId: String, outgoing: Boolean, at: java.time.Instant)

    /** False while the engine cannot give real member keys: the Verify screen and the Verified seal stay hidden. */
    val supportsSafetyNumbers: Boolean
    /** Null until the chat exists. */
    fun safetyNumber(chatId: String): SafetyNumber?
    /** True when one of the chat's groups could not be read; chat info then says so and hides Verify. */
    fun membersUnreadable(chatId: String): Boolean = false
    /** Local only. */
    fun setVerified(verified: Boolean, chatId: String)

    fun receive(content: MessageContent, from: Contact)
    fun accept(requestId: String)
    fun block(contactId: String)
    /** Lifts a block. The contact does not come back by itself; the chat starts again when either side writes. */
    fun unblock(contactId: String)
    fun report(chatId: String)
    /** Opening or reading the chat also clears a [markUnread]. */
    fun markRead(chatId: String)
    /** Marks the chat unread by hand (local only): it shows the unread dot until [markRead], which opening the chat does. */
    fun markUnread(chatId: String) {}
    /**
     * Removes the chat's messages and media from this device only (nobody else is told). A one-to-one chat leaves the list
     * and comes back, empty, when either side writes again; a group the person has left or was removed from goes with
     * its history. A group the person is still in is left alone: leave it first. See [canRemoveChat].
     */
    fun removeChat(chatId: String) {}
    fun incomingCall(fromAccountId: String, video: Boolean = false): IncomingCallDecision
    suspend fun addContact(username: String): Contact?
    /** Adds someone the server already named (a redeemed one-time link), without a username lookup. The default looks them up. */
    suspend fun addKnownContact(accountId: String, username: String, displayName: String): Contact? = addContact(username)

    /** The chat with this contact, created empty if there is none yet. */
    fun ensureChat(contactId: String): String

    /**
     * A new group chat with [contactIds] (2 to 99 contacts), [name] (1 to 50 characters) and an optional JPEG [photo].
     * @throws GroupCreateFailed when it could not be made.
     */
    suspend fun createGroup(contactIds: List<String>, name: String, photo: ByteArray?): GroupCreated =
        throw GroupCreateFailed(GroupCreateFailed.Reason.Other)

    // Group membership. Each throws [GroupChangeFailed] and changes nothing on this device when it fails.

    /** Adds people to the group. Returns the accounts that are not in it yet (no device ready, or the server skipped them). */
    suspend fun addMembers(chatId: String, accounts: List<String>): List<String> = throw GroupChangeFailed(GroupChangeFailed.Reason.Other)
    suspend fun removeMember(chatId: String, account: String): Unit = throw GroupChangeFailed(GroupChangeFailed.Reason.Other)
    /** The owner must first hand the group over ([setRole] with the owner role): [GroupChangeFailed.Reason.OwnerMustTransfer]. */
    suspend fun leaveGroup(chatId: String): Unit = throw GroupChangeFailed(GroupChangeFailed.Reason.Other)
    /** Owner only. Setting someone else to owner makes this account an admin. */
    suspend fun setRole(chatId: String, account: String, role: org.example.app.core.groups.GroupRole): Unit =
        throw GroupChangeFailed(GroupChangeFailed.Reason.Other)
    /** Owner and admins. */
    suspend fun renameGroup(chatId: String, name: String): Unit = throw GroupChangeFailed(GroupChangeFailed.Reason.Other)
    /** Owner and admins; a JPEG that passes `ProfilePhotoRule`, or null for no photo. */
    suspend fun setGroupPhoto(chatId: String, photo: ByteArray?): Unit = throw GroupChangeFailed(GroupChangeFailed.Reason.Other)
    /** Whether [removeChat] does something: any chat except a group this account is still in. */
    fun canRemoveChat(chatId: String): Boolean = chat(chatId)?.let { it.group?.myState?.let { s -> s != org.example.app.core.groups.MyGroupState.Member } ?: true } ?: false
    /** Removes a group chat this account is no longer in (left or removed), with its history. Anything else does nothing. */
    fun deleteChat(chatId: String) {}

    // People base (disappearing messages and profiles). Defaults suit stores that keep none of it.

    /** The chat's disappearing-message timer in seconds; 0 is off. */
    fun timerSeconds(chatId: String): Int = 0
    /** Sets the chat's timer on this device. Later messages sent here carry it as `ttl`. Sending the `timer` message is the caller's. */
    fun setTimer(chatId: String, seconds: Int) {}
    /** Removes every message that expired by [now] (rows, files, search entries) and returns their IDs, to cancel their notifications. */
    fun sweepExpired(now: Long): List<String> = emptyList()
    /** The newest profile a contact sent, or null. */
    fun profile(accountId: String): org.example.app.core.people.Profile? = null
    /** Keeps the profile only when [ver] is higher than the stored one; returns whether it was kept. */
    fun saveProfile(accountId: String, name: String, photo: ByteArray?, ver: Int): Boolean = false

    /**
     * Every profile this device shows, by account ID: each contact's newest, and the person's own photo (name as stored).
     * One helper reads it for tiles; a screen never reads the profile table itself.
     */
    val profiles: StateFlow<Map<String, org.example.app.core.people.Profile>> get() = NO_PROFILES
    /** Sets or removes (null) the person's own photo, a JPEG that passes `ProfilePhotoRule`, and tells the contacts. */
    fun setMyPhoto(photo: ByteArray?) {}
    /**
     * Like [setMyPhoto], with [fullJpeg], the full-size copy (longest side 1,600 px, at most 1,000,000 bytes), which is
     * uploaded first; when the upload fails the profile still goes out with the small photo only.
     */
    suspend fun setMyPhoto(photo: ByteArray?, fullJpeg: ByteArray?) { setMyPhoto(photo) }
    /** Where the full-size copy of this person's current photo is (the own one for the signed-in account), or null. */
    fun fullPhotoSource(accountId: String): org.example.app.core.profile.FullPhotoSource? = null
    /** The full-size photo when it is already on the device, else null; never touches the network. */
    fun cachedFullPhoto(source: org.example.app.core.profile.FullPhotoSource): ByteArray? = null
    /** The cached full-size photo, or the downloaded (and verified) one, stored for next time; null when it could not be loaded. */
    suspend fun loadFullPhoto(source: org.example.app.core.profile.FullPhotoSource): ByteArray? = null
    /** Tells the contacts the person's name and photo when they differ from what was last announced. */
    fun announceProfile() {}

    /** Custom folders only; All and Unread are fixed. */
    fun addFolder(name: String, chatIds: Set<String>): ChatFolder
    fun renameFolder(id: String, name: String)
    fun deleteFolder(id: String)
    fun moveFolder(id: String, toCustomIndex: Int)
}

private val NO_UPLOADS: StateFlow<Map<String, Double>> = kotlinx.coroutines.flow.MutableStateFlow(emptyMap())
private val NO_PROFILES: StateFlow<Map<String, org.example.app.core.people.Profile>> = kotlinx.coroutines.flow.MutableStateFlow(emptyMap())

/** An attachment in [chatId] that was dropped, and why. */
data class SendProblem(val chatId: String, val reason: Reason) {
    enum class Reason { TooBig, Unreadable }
}
