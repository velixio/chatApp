package org.example.app.messaging.sync

import org.example.app.core.chats.PollRules
import java.util.Locale
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive
import org.example.app.contracts.InboxItem
import org.example.app.contracts.Incoming
import org.example.app.contracts.MemberKey
import org.example.app.core.groups.GroupMerge
import org.example.app.core.groups.GroupRole
import org.example.app.core.people.Expiry
import org.example.app.messaging.ChatMapping
import org.example.app.messaging.content.Att
import org.example.app.messaging.content.ContentCodec
import org.example.app.messaging.content.ContentEnvelope
import org.example.app.messaging.content.EditRule
import org.example.app.messaging.content.ReceiptKind
import org.example.app.messaging.ports.AttachmentRecord
import org.example.app.messaging.ports.AttachmentState
import org.example.app.messaging.ports.ChatKind
import org.example.app.messaging.ports.ChatRecord
import org.example.app.messaging.ports.Clock
import org.example.app.messaging.ports.ConversationRecord
import org.example.app.messaging.ports.MessageRecord
import org.example.app.core.log.AppLog
import org.example.app.core.log.LogField
import org.example.app.core.log.LogKind
import org.example.app.core.log.LogOp
import org.example.app.messaging.ports.RawInboxRecord
import org.example.app.messaging.ports.Repository
import org.example.app.messaging.send.SentSeqs

/**
 * Applies one processed MLS result to the database. Shared by the inbox processor and (D7) the notification
 * processor. Synchronous and database-only, so the caller runs it in the transaction that also marks the item
 * processed and deletes the raw row. Never logs message content.
 *
 * Trust: the sender is the MLS credential (`Incoming.Application.sender`), never the server's
 * `senderAccountId`; the conversation is the one stored for the MLS group, never the server's `conversationId`.
 *
 * @param fold search folding for the `folded` column. The app passes `:store`'s `TextFold::fold`.
 */
class IncomingHandler(
    val me: LocalDevice,
    private val clock: Clock,
    private val fold: (String) -> String = { it.lowercase(Locale.ROOT) },
    private val log: (String) -> Unit = {},
    /** True when the bytes of a received profile photo decode as an image. The app passes its image decoder; the default accepts. */
    private val photoDecodable: (ByteArray) -> Boolean = { true },
    /** Where the full-size profile photos are cached: an older version's file goes when a newer profile arrives. */
    private val fullPhotoCache: org.example.app.messaging.media.FullPhotoCache? = null,
) {
    /**
     * Design 17: my own accepted commit comes back as an inbox item. When the stored epoch is already past it there
     * is nothing to merge and the item is skipped; otherwise (a crash between the server's 200 and `commitAccepted`)
     * it goes to the engine, which merges the pending commit.
     */
    fun isEchoedOwnCommit(raw: RawInboxRecord, repo: Repository): Boolean {
        if (raw.kind != "commit" || raw.senderAccount != me.accountId || raw.senderDevice != me.deviceId) return false
        val conversation = repo.conversation(raw.conversationId) ?: return false
        return conversation.epoch >= raw.epoch + 1
    }

    /**
     * @param memberKeys the group's members after a commit or Welcome (`Membership.keys`, read under the MLS lock
     *   before the transaction). Null skips the members and the safety number; the next update catches up.
     */
    fun apply(incoming: Incoming, raw: RawInboxRecord, repo: Repository, memberKeys: List<MemberKey>? = null): AppliedResult =
        when (incoming) {
            is Incoming.Joined -> {
                repo.conversationByGroup(incoming.group.raw)?.let { c -> memberKeys?.let { noteOwnDevices(Membership.write(me, it, c, repo, clock.now()), repo) } }
                AppliedResult.Joined(incoming.group, incoming.epoch)
            }
            is Incoming.Commit -> {
                val conversation = repo.conversationByGroup(incoming.group.raw)
                when {
                    // A group this account was removed from or left: late commits are dropped, never shown, never kept.
                    conversation == null && GroupState.droppedForGone(repo, raw.conversationId) -> AppliedResult.Ignored
                    conversation != null && GroupState.isGone(repo, conversation.chatId) -> AppliedResult.Ignored
                    conversation == null -> AppliedResult.Ignored.also { park(raw, repo, "unknown_group") }
                    incoming.removedMe -> {
                        val chat = repo.chat(conversation.chatId)
                        if (chat?.kind == ChatKind.GROUP) {
                            // Read-only from now on: "You were removed", the old conversation row gone.
                            GroupState.markGone(repo, clock, chat, org.example.app.messaging.ports.MyState.REMOVED, line = true)
                        } else {
                            repo.upsertConversation(conversation.copy(active = false))
                        }
                        AppliedResult.RemovedMe(conversation.serverId)
                    }
                    else -> {
                        repo.setEpoch(conversation.serverId, incoming.newEpoch)
                        // The echo of my own add commit for a conversation I created: it is settled, so it becomes usable.
                        if (PendingCreate.isPending(repo, conversation.serverId)) {
                            repo.upsertConversation(conversation.copy(epoch = incoming.newEpoch, active = true))
                            PendingCreate.clear(repo, conversation.serverId)
                        }
                        memberKeys?.let { noteOwnDevices(Membership.write(me, it, conversation, repo, clock.now()), repo) }
                        AppliedResult.Commit(conversation.serverId, incoming.newEpoch)
                    }
                }
            }
            is Incoming.Application -> {
                val conversation = repo.conversationByGroup(incoming.group.raw)
                // Never dropped silently: a placeholder where the server says it belongs, else kept. Except for a group this
                // account left or was removed from: nothing more is shown from it.
                if (conversation == null && GroupState.droppedForGone(repo, raw.conversationId)) AppliedResult.Ignored
                else if (conversation != null && GroupState.isGone(repo, conversation.chatId)) AppliedResult.Ignored
                else if (conversation == null) AppliedResult.Ignored.also { if (!storePlaceholder(raw, repo)) park(raw, repo, "unknown_group") }
                else applyApplication(incoming.sender, incoming.plaintext, raw, conversation, repo)
            }
        }

    /**
     * One pending-notice marker (`notice.pending.<deviceId>`) per new own device, written in the caller's transaction
     * with the new members and the deleted raw item, so the notice survives a kill before it is shown.
     * `OwnDeviceNotices` posts it and clears the marker.
     */
    private fun noteOwnDevices(change: MembershipChange, repo: Repository) {
        for (id in change.ownDevicesAdded) repo.set(OwnDeviceNotices.pendingKey(id), byteArrayOf(1))
    }

    /**
     * An MLS failure: one placeholder row (`undecryptable`, ID `undecryptable-<cursor>`) in the chat the server named.
     * Returns false when that conversation is not known; the caller then [park]s the item.
     */
    fun storePlaceholder(raw: RawInboxRecord, repo: Repository): Boolean {
        val conversation = repo.conversation(raw.conversationId) ?: return false
        insertPlaceholder("undecryptable-${raw.cursor}", "undecryptable", conversation.chatId, conversation.serverId, raw, repo)
        return true
    }

    /**
     * A Welcome whose chat could not be set up (a permanent failure): one placeholder row (`joinFailed`, ID
     * `join-failed-<cursor>`, shown as "Couldn't open this chat") in the chat of the account the server names as
     * the sender, created as a request when it is not a contact. Nothing for a Welcome the server says I sent.
     * The item itself is [park]ed by the caller.
     */
    fun storeJoinFailed(raw: RawInboxRecord, repo: Repository) {
        val chatId = raw.senderAccount
        if (chatId == me.accountId || chatId.isEmpty()) return
        if (repo.chat(chatId) == null) {
            val isContact = repo.contact(chatId)?.isContact ?: false
            repo.upsertChat(ChatRecord(chatId, isRequest = !isContact, unread = 0, muted = false, lastActivity = clock.now()))
        }
        insertPlaceholder("join-failed-${raw.cursor}", "joinFailed", chatId, null, raw, repo)
    }

    /** Keeps an item that cannot be applied (see [Parked]) and logs its IDs, never its content. */
    fun park(raw: RawInboxRecord, repo: Repository, reason: String) {
        Parked.save(repo, raw, reason)
        AppLog.retry(LogOp.SyncParked, LogField.kind(if (raw.kind == "welcome") LogKind.Welcome else LogKind.Parked))
        log("${if (raw.kind == "welcome") "join_parked" else "item_parked"} reason=$reason conversation=${raw.conversationId} cursor=${raw.cursor}")
    }

    private fun insertPlaceholder(id: String, kind: String, chatId: String, conversationId: String?, raw: RawInboxRecord, repo: Repository) {
        val envelope = """{"at":${raw.sentAt},"id":"$id","k":"$kind","v":1}""".encodeToByteArray()
        val record = MessageRecord(
            id = id, chatId = chatId, conversationId = conversationId, senderAccount = raw.senderAccount,
            senderDevice = raw.senderDevice, sentAt = raw.sentAt, receivedAt = clock.now(), envelope = envelope,
            status = "delivered", undecryptable = true,
        )
        if (repo.insertMessage(record)) bumpChat(record, repo)
    }

    /** The member accounts of a group as its server just listed them, kept for a minute and never written to the store (see [noteFetchedMembers]). */
    private class FetchedList(val at: Long, val accounts: Set<String>)

    private val fetched = java.util.concurrent.ConcurrentHashMap<String, FetchedList>()

    /**
     * A message from a member the stored list has not got yet (a group that changed while this device was away): the inbox
     * processor asks the server for the list once and gives the accounts it names here. They count as listed for
     * [FETCHED_LIST_MS]. The stored list and its version stay the group sync's to write, so its system lines are not lost.
     */
    fun noteFetchedMembers(serverId: String, accounts: Set<String>, now: Long) {
        fetched[serverId] = FetchedList(now, accounts)
    }

    /** The conversation ID of a group message whose MLS sender is not in the group's member list (stored, or just fetched); null for any other item. */
    fun unlistedGroupConversation(incoming: Incoming, repo: Repository): String? {
        if (incoming !is Incoming.Application) return null
        val conversation = repo.conversationByGroup(incoming.group.raw) ?: return null
        // An invalid identity is dropped by applyApplication; it needs no list.
        val account = MlsIdentity.accountOf(incoming.sender) ?: return null
        return conversation.serverId.takeIf { unlisted(account, conversation, repo) }
    }

    /**
     * True when a stored inbox row is a group message whose server-reported sender is not in the stored list. The push path
     * checks this before decrypting: it must not decrypt and then drop, so it leaves the row for the app's sync, which
     * fetches the list once.
     */
    fun rawSenderUnlisted(raw: RawInboxRecord, repo: Repository): Boolean {
        if (raw.kind != "message") return false
        val conversation = repo.conversation(raw.conversationId) ?: return false
        return unlisted(raw.senderAccount, conversation, repo)
    }

    private fun unlisted(account: String, conversation: ConversationRecord, repo: Repository): Boolean {
        if (repo.chat(conversation.chatId)?.kind != ChatKind.GROUP) return false
        if (repo.groupMembers(conversation.chatId).any { it.accountId == account }) return false
        val recent = fetched[conversation.serverId]?.takeIf { clock.now() - it.at in 0 until FETCHED_LIST_MS }
        return recent == null || account !in recent.accounts
    }

    private fun isUnknownOwnDevice(account: String, device: String, repo: Repository) =
        account == me.accountId && device != me.deviceId && device !in OwnDevices.known(repo)

    /**
     * True for an application message from a leaf of my own account whose device is not on the stored list of my devices
     * (a newly linked device, or a fake one): the inbox processor reads the list once, then decides. Nothing is dropped before that.
     */
    fun ownDeviceUnknown(incoming: Incoming, repo: Repository): Boolean {
        if (incoming !is Incoming.Application) return false
        val id = MlsIdentity.parse(incoming.sender) ?: return false
        return isUnknownOwnDevice(id.accountId, id.deviceId, repo)
    }

    /** True when any of these MLS identities is a leaf of my own account on no device of the stored list (push path: no decrypt, no network). */
    fun hasUnknownOwnDevice(identities: List<String>, repo: Repository): Boolean =
        identities.any { identity -> MlsIdentity.parse(identity)?.let { isUnknownOwnDevice(it.accountId, it.deviceId, repo) } == true }

    private fun isGroupChat(chatId: String, repo: Repository) = repo.chat(chatId)?.kind == ChatKind.GROUP

    private fun applyApplication(
        sender: String, plaintext: ByteArray, raw: RawInboxRecord, conversation: ConversationRecord, repo: Repository,
    ): AppliedResult {
        // The sender is the MLS identity, read strictly: anything but `<account>/<device>` is dropped with no effect.
        val id = MlsIdentity.parse(sender)
        if (id == null) {
            log("item_dropped reason=bad_sender_identity conversation=${conversation.serverId} cursor=${raw.cursor}")
            return AppliedResult.Ignored
        }
        val account = id.accountId
        val device: String? = id.deviceId
        val chatId = conversation.chatId
        // The server's list is the authority for who is in a group: nothing from anyone else is shown, counted or applied.
        if (unlisted(account, conversation, repo)) {
            AppLog.retry(LogOp.SyncParked, LogField.reason(LogKind.SenderNotListed))
            log("item_dropped reason=sender_not_listed conversation=${conversation.serverId} cursor=${raw.cursor}")
            return AppliedResult.Ignored
        }
        // A one-to-one chat takes application messages only from its peer (its chat ID is the peer's account) and from my own
        // other devices. Any other member of the underlying MLS group is dropped before anything is stored, answered or shown.
        if (!isGroupChat(chatId, repo) && account != chatId && account != me.accountId) {
            log("item_dropped reason=sender_not_peer conversation=${conversation.serverId} cursor=${raw.cursor}")
            return AppliedResult.Ignored
        }
        // A leaf of my own account is one of my devices only when the server's list says so: a peer (or any member) can name a
        // leaf `<myAccount>/fake`, whose messages would show as sent by me and whose receipts would clear my unread count.
        if (account == me.accountId && isUnknownOwnDevice(account, id.deviceId, repo)) {
            log("item_dropped reason=own_device_unknown conversation=${conversation.serverId} cursor=${raw.cursor}")
            return AppliedResult.Ignored
        }
        val envelope = ContentCodec.decode(plaintext)

        // A message whose `at + ttl` has passed (the device was offline) is dropped before anything is stored or downloaded.
        // Counted from the earlier of the claimed send time and now, so a sender's future `at` cannot lengthen a message's life.
        fun expiry(ttl: Int?): Long? = Expiry.expiresAt(minOf(envelope.at, clock.now()), ttl?.toLong())
        fun expired(ttl: Int?) = Expiry.isExpired(expiry(ttl), clock.now())

        fun store(
            replyTo: String? = null, folded: String = "", ttl: Int? = null, caption: String? = null, linkPreview: String? = null,
        ): AppliedResult {
            if (expired(ttl)) return AppliedResult.Ignored
            // IDs with a local meaning (`call-…`, `join-failed-…`) are never taken from a peer: a peer could forge a
            // call line or a placeholder in its own chat.
            if (ChatMapping.isReservedId(envelope.id)) return AppliedResult.Ignored
            val record = MessageRecord(
                id = envelope.id.ifEmpty { "unsupported-${raw.cursor}" }, chatId = chatId, conversationId = conversation.serverId,
                senderAccount = account, senderDevice = device, sentAt = envelope.at, receivedAt = clock.now(), envelope = plaintext,
                status = if (account == me.accountId) "sent" else "delivered", replyTo = replyTo, folded = folded,
                expiresAt = expiry(ttl), caption = caption, linkPreview = linkPreview,
            )
            if (!repo.insertMessage(record)) return AppliedResult.Ignored
            bumpChat(record, repo)
            return AppliedResult.Stored(record)
        }

        fun media(att: Att, kind: String, reply: String?, folded: String = "", ttl: Int? = null, caption: String? = null): AppliedResult {
            val result = store(reply, folded, ttl, caption)
            // The attachment ID is the sender's choice: one that already belongs to another message is never taken over
            // (that would replace the row and later delete the file of a message that is not this one). The message is kept
            // without an attachment, like one whose attachment cannot be used. The same message again keeps its own row.
            // Looked up without the expiry filter: an ID held by a disappearing message that has expired still belongs to it
            // (the expiry sweep deletes that file), so it is not free.
            val taken = result is AppliedResult.Stored && repo.attachmentOwner(att.id)?.let { it != result.message.id } == true
            if (taken) log("attachment_id_taken conversation=${conversation.serverId} cursor=${raw.cursor}")
            if (result is AppliedResult.Stored && !taken) {
                repo.upsertAttachment(
                    AttachmentRecord(att.id, result.message.id, kind, att.key, att.dg, att.sz, att.csz, AttachmentState.REMOTE, 0, null),
                )
            }
            return result
        }

        return when (envelope) {
            is ContentEnvelope.Text ->
                store(envelope.r, fold(envelope.t), envelope.ttl, linkPreview = envelope.lp?.let(ContentCodec::linkPreviewJson))
            is ContentEnvelope.Photo -> media(envelope.a, "photo", envelope.r, envelope.c?.let(fold).orEmpty(), envelope.ttl, envelope.c)
            is ContentEnvelope.Voice -> media(envelope.a, "voice", envelope.r, ttl = envelope.ttl)
            is ContentEnvelope.File ->
                media(envelope.a, "file", envelope.r, fold(listOfNotNull(envelope.name, envelope.c).joinToString(" ")), envelope.ttl, envelope.c)
            // The people kinds are never stored as messages: a bad one (it decodes as Unknown with its own kind) is dropped too.
            is ContentEnvelope.Unknown -> if (envelope.kind in PEOPLE_KINDS) AppliedResult.Ignored else store()
            is ContentEnvelope.Edit -> {
                val message = repo.message(envelope.target)
                val old = message?.let { ContentCodec.decode(it.envelope) }
                val result = if (message != null && message.chatId == chatId && !message.deleted && old != null) EditRule.apply(old, envelope.t, fold) else null
                if (result != null) {
                    // The sender check is in the query: an edit by anyone else changes nothing.
                    repo.applyEdit(envelope.target, account, ContentCodec.encode(result.envelope), result.folded, envelope.at, result.caption, result.linkPreview)
                }
                AppliedResult.Ignored
            }
            is ContentEnvelope.Delete -> {
                val message = repo.message(envelope.target)
                // R3: the sender check is in the query (markDeleted). A delete outside the 2-day window (plus 5 minutes of clock
                // skew) of the message's own time, or for a message received longer ago than the window plus the 30 days the
                // server keeps an inbox, is ignored. An absent target is ignored too.
                if (message != null && message.chatId == chatId && !ChatMapping.isReservedId(envelope.target) &&
                    deleteAllowed(envelope.at, message.sentAt, message.receivedAt, clock.now())
                ) repo.markDeleted(envelope.target, account)
                AppliedResult.Ignored
            }
            is ContentEnvelope.React -> {
                val message = repo.message(envelope.target)
                if (message != null && message.chatId == chatId && !message.deleted && !ChatMapping.isReservedId(envelope.target)) repo.setReaction(message.id, account, envelope.e)
                AppliedResult.Ignored
            }
            is ContentEnvelope.Poll -> store(folded = fold((listOf(envelope.question) + envelope.options.map { it.text }).joinToString(" ")))
            is ContentEnvelope.PollVote -> {
                // The poll may not have arrived yet: the vote waits for it. One for a poll of another chat counts for nothing.
                val poll = repo.message(envelope.pollId)
                if ((poll == null || poll.chatId == chatId) && !ChatMapping.isReservedId(envelope.pollId)) {
                    val ids = envelope.optionIds.filter { it.length in 1..PollRules.OPTION_ID_MAX && '\u001F' !in it }.distinct().take(PollRules.MAX_OPTIONS)
                    repo.setPollVote(envelope.pollId, account, chatId, ids, envelope.at)
                }
                AppliedResult.Ignored
            }
            is ContentEnvelope.Receipt -> {
                applyReceipt(envelope.s, envelope.ids, account, minOf(envelope.at, clock.now()), chatId, repo)
                AppliedResult.Ignored
            }
            // Typing and presence travel only in the ephemeral frame. One that arrives as a stored message is dropped.
            is ContentEnvelope.Typing, is ContentEnvelope.Presence -> AppliedResult.Ignored
            is ContentEnvelope.Profile -> {
                // The sender is the MLS credential, never a field of the message. A photo is checked (JPEG, size, declared
                // pixel size from the frame header, then the platform decoder) before anything is stored; whole or not at all.
                val photoOk = envelope.photo.let { it == null || (org.example.app.core.people.ProfilePhotoRule.isAcceptable(it) && photoDecodable(it)) }
                if (photoOk) {
                    if (account == me.accountId) {
                        // From another device of my own account: a higher version replaces my stored profile.
                        if (org.example.app.messaging.send.ProfileSender.adopt(repo, me.accountId, envelope.name, envelope.photo, envelope.ver, envelope.full)) {
                            fullPhotoCache?.remove(me.accountId)
                        }
                    } else if ((account == chatId || isGroupChat(chatId, repo)) && !repo.isBlocked(account)) {
                        // Applied only for the chat's own peer (in a group, a listed member: the sender was checked above), and never for a blocked account.
                        if (repo.saveProfile(account, envelope.name, envelope.photo, envelope.ver)) {
                            // The full-size copy belongs to this version only; a version without one clears the old pointer.
                            org.example.app.messaging.media.FullPhotoStore.setContact(repo, account, envelope.ver, if (envelope.photo == null) null else envelope.full)
                            fullPhotoCache?.remove(account)
                        }
                    }
                }
                AppliedResult.Ignored
            }
            // Never a chat row, valid or not. Name and photo are kept only from an owner or admin of this group, by the
            // server's member list and the MLS sender (never a field of the message), and only with a higher `ver`.
            is ContentEnvelope.Group -> {
                applyGroupInfo(envelope, account, chatId, repo)
                AppliedResult.Ignored
            }
            is ContentEnvelope.Timer -> {
                applyTimer(envelope, account, chatId, repo)
                AppliedResult.Ignored
            }
            is ContentEnvelope.CallSig -> AppliedResult.CallSignal(envelope.p, sender)
            is ContentEnvelope.Mode -> {
                ModePin.pin(repo, conversation, envelope.m, clock.now())
                AppliedResult.Ignored
            }
        }
    }

    private fun applyGroupInfo(group: ContentEnvelope.Group, account: String, chatId: String, repo: Repository) {
        val chat = repo.chat(chatId)?.takeIf { it.kind == ChatKind.GROUP } ?: return
        val role = repo.groupMembers(chatId).firstOrNull { it.accountId == account }?.let { GroupRole.from(it.role) }
        // Equal versions (two admins at once): the greater (name, photo) wins, so every device converges.
        val currentTitle = chat.title
        val tie = chat.groupVer == group.ver && role?.canEditInfo == true && currentTitle != null &&
            GroupMerge.beats(currentTitle, chat.photo, group.name, group.photo)
        if (!tie && !GroupMerge.accept(chat.groupVer, group.ver, role)) return
        // The decoder already checked the name and photo; a store that refuses them must not stall the inbox.
        val kept = runCatching { repo.setGroupInfo(chatId, group.name, group.photo, group.ver, sameVerReplaces = tie) }.getOrDefault(false)
        // The first name and photo a device learns (a new member, the creator's own) are not a change.
        if (!kept || chat.groupVer == null) return
        val by = account.takeIf { it != me.accountId }
        val now = clock.now()
        if (chat.title != group.name) {
            GroupState.insertLine(repo, chatId, chat.conversationId, "sys-group-$chatId-${group.ver}-name", now, GroupState.envelope("groupRenamed", mapOf("by" to by, "name" to group.name)))
        }
        if (!(chat.photo contentEquals group.photo)) {
            GroupState.insertLine(repo, chatId, chat.conversationId, "sys-group-$chatId-${group.ver}-photo", now + 1, GroupState.envelope("groupPhoto", mapOf("by" to by)))
        }
    }

    /**
     * Sets the chat's timer and adds one system line when it changed. A timer older than the last one applied is
     * ignored, so a late message cannot undo a newer choice. The line is a `system` row, never unread.
     */
    private fun applyTimer(timer: ContentEnvelope.Timer, account: String, chatId: String, repo: Repository) {
        // In a group only an owner or admin sets the timer: the role is the server list's, the sender the MLS credential.
        if (isGroupChat(chatId, repo)) {
            val role = repo.groupMembers(chatId).firstOrNull { it.accountId == account }?.let { GroupRole.from(it.role) }
            if (role == null || !role.canSetTimer) return
        }
        val key = "timer-at:$chatId"
        // The sender controls `at`: a far-future one would otherwise win every later comparison for ever.
        val effectiveAt = minOf(timer.at, clock.now() + MAX_TIMER_SKEW_MS)
        val idKey = "timer-id:$chatId"
        val last = repo.get(key)?.decodeToString()?.toLongOrNull()
        val lastId = repo.get(idKey)?.decodeToString()?.takeIf { it.isNotEmpty() }
        if (last != null) {
            if (effectiveAt < last) return
            // The same millisecond: the greater envelope id wins (plain string order), so both devices end on one value.
            if (effectiveAt == last && lastId != null && timer.id <= lastId) return
        }
        repo.set(key, effectiveAt.toString().encodeToByteArray())
        repo.set(idKey, timer.id.encodeToByteArray())
        if (repo.timerSeconds(chatId) == timer.seconds) return
        repo.setTimer(chatId, timer.seconds)
        val nameField = if (account == me.accountId) "" else ",\"name\":" + kotlinx.serialization.json.JsonPrimitive(account).toString()
        val body = "{\"timer\":{\"seconds\":${timer.seconds}$nameField}}"
        repo.insertMessage(
            MessageRecord(
                id = "sys-timer-${timer.id}", chatId = chatId, conversationId = null, senderAccount = ChatMapping.SYSTEM_SENDER,
                senderDevice = null, sentAt = effectiveAt, receivedAt = clock.now(), envelope = body.encodeToByteArray(), status = "sent",
            ),
        )
    }

    /**
     * The server's `delivered` event: [item].senderAccountId is the recipient account that now holds the message. The
     * message is found by conversation and seq (what the post call returned), else by the client message ID in the
     * payload. Counts like an encrypted delivered receipt: it never lowers `read`, and a group keeps it per member.
     * Database only; the caller runs it in a transaction. Nothing here is decrypted.
     */
    fun applyDelivered(item: InboxItem, repo: Repository) {
        val from = item.senderAccountId
        if (from.isEmpty() || from == me.accountId) return
        val bySeq = item.seq?.let { SentSeqs.messageId(repo, item.conversationId, it) }?.takeIf { repo.message(it) != null }
        val id = bySeq ?: clientMsgId(item.payload) ?: return
        val message = repo.message(id) ?: return
        if (message.senderAccount != me.accountId) return
        val postedIn = message.conversationId ?: SentSeqs.conversationOf(repo, id)
        if (postedIn != null && postedIn != item.conversationId) return
        applyReceipt(ReceiptKind.Delivered, listOf(id), from, clock.now(), message.chatId, repo)
    }

    private fun clientMsgId(payload: ByteArray): String? = try {
        (Json.parseToJsonElement(payload.decodeToString()) as? JsonObject)?.get("clientMsgID")?.jsonPrimitive?.contentOrNull?.takeIf { it.isNotEmpty() }
    } catch (_: Exception) {
        null
    }

    /** A receipt counts when it is about my own messages (from the peer), or comes from one of my own devices. */
    private fun applyReceipt(kind: ReceiptKind, ids: List<String>, from: String, at: Long, chatId: String, repo: Repository) {
        val fromMe = from == me.accountId
        // In a group a receipt is kept per member, for my messages only; the tick is worked out from them (`GroupTicks`).
        if (!fromMe && isGroupChat(chatId, repo)) {
            for (id in ids) {
                val message = repo.message(id) ?: continue
                if (message.chatId == chatId && message.senderAccount == me.accountId) repo.addReceipt(id, from, kind.wire, at)
            }
            return
        }
        val valid = mutableListOf<String>()
        var unreadCleared = 0
        for (id in ids) {
            val message = repo.message(id) ?: continue
            if (message.chatId != chatId) continue
            if (message.senderAccount != me.accountId && !fromMe) continue
            valid += id
            if (fromMe && kind == ReceiptKind.Read && message.senderAccount != me.accountId && message.status != "read") unreadCleared += 1
        }
        repo.updateStatus(valid, kind.wire)
        if (unreadCleared > 0) repo.reduceUnread(chatId, unreadCleared)
    }

    /** An incoming message from someone else counts as unread and moves the chat up. */
    private fun bumpChat(message: MessageRecord, repo: Repository) {
        // One statement: reading the row and writing it back could undo a pin, mute or archive made in between.
        // A blocked member's message in a group is kept (its bubble is collapsed) but never counted unread.
        val counts = message.senderAccount != me.accountId && !(isGroupChat(message.chatId, repo) && repo.isBlocked(message.senderAccount))
        repo.bumpChat(message.chatId, if (counts) 1 else 0, minOf(message.sentAt, clock.now()))
    }
}


/** Envelope kinds that are never a chat row, valid or not. */
private val PEOPLE_KINDS = setOf("typing", "presence", "timer", "profile", "group")

/** How long a member list fetched for an unlisted sender counts. */
private const val FETCHED_LIST_MS = 60_000L

/** How far ahead of this device's clock a timer message's own time may claim to be. */
private const val MAX_TIMER_SKEW_MS = 5 * 60_000L

/**
 * R3: whether a received delete (stamped [deleteAt]) may erase a message sent at [sentAt] and received at [receivedAt], at
 * [now] (all epoch ms). `deleteAt - sentAt` must be 0 to the 2-day window plus 5 minutes of clock skew, and [receivedAt]
 * no more than the window plus 30 days (the server's inbox retention) ago.
 */
internal fun deleteAllowed(deleteAt: Long, sentAt: Long, receivedAt: Long, now: Long): Boolean {
    val windowMs = org.example.app.core.chats.DeleteRules.everyoneWindow * 1000
    val gap = deleteAt - sentAt
    if (gap < 0 || gap > windowMs + MAX_TIMER_SKEW_MS) return false
    return now - receivedAt <= windowMs + INBOX_RETENTION_MS
}

/** How long the server keeps an undelivered inbox item. */
private const val INBOX_RETENTION_MS = 30L * 24 * 60 * 60 * 1000
