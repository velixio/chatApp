package org.example.app.store

import org.example.app.core.log.AppLog
import org.example.app.core.log.LogField
import org.example.app.core.log.LogOp
import androidx.sqlite.db.SimpleSQLiteQuery
import org.example.app.messaging.ports.AttachmentRecord
import org.example.app.messaging.ports.AttachmentState
import org.example.app.messaging.ports.CallRecord
import org.example.app.messaging.ports.ChatKind
import org.example.app.messaging.ports.ChatRecord
import org.example.app.messaging.ports.GroupMemberRecord
import org.example.app.messaging.ports.GroupStoreRules
import org.example.app.messaging.ports.MyState
import org.example.app.messaging.ports.ReceiptRecord
import org.example.app.messaging.ports.ContactRecord
import org.example.app.messaging.ports.ConversationMode
import org.example.app.messaging.ports.ConversationRecord
import org.example.app.messaging.ports.FolderRecord
import org.example.app.messaging.ports.MemberRecord
import org.example.app.messaging.ports.MessageRecord
import org.example.app.messaging.ports.OutboxRecord
import org.example.app.messaging.ports.RawInboxRecord
import org.example.app.core.people.ProfileMerge
import org.example.app.messaging.ports.ProfileRecord
import org.example.app.messaging.ports.PollVoteRecord
import org.example.app.messaging.ports.ReactionRecord
import org.example.app.messaging.ports.Repository
import org.example.app.messaging.ports.SafetyRecord
import org.example.app.messaging.ports.SearchHit

/** [Repository] on Room. Blocking calls; callers run them on an I/O dispatcher. */
/**
 * [clock] is the time reads use to hide a message whose `expires_at` has passed before the sweep removes it.
 */
class RoomRepository(
    private val db: AppDatabase,
    allowLikeFallback: Boolean = false,
    private val clock: () -> Long = System::currentTimeMillis,
    /** Attachment files are deleted only from inside these folders (media, open copies, outgoing); empty deletes none. */
    private val mediaRoots: List<java.io.File> = emptyList(),
) : Repository {
    private val contacts = db.contacts()
    private val chats = db.chats()
    private val conversations = db.conversations()
    private val safety = db.safety()
    private val messages = db.messages()
    private val outbox = db.outbox()
    private val misc = db.misc()

    /** False only when the database was made without FTS5, which is allowed solely for JVM tests. */
    private val hasFts: Boolean =
        db.openHelper.readableDatabase.query("SELECT 1 FROM sqlite_master WHERE name = 'messages_fts'").use { it.moveToFirst() }

    init {
        check(hasFts || allowLikeFallback) { "The search index is missing; refusing to fall back to LIKE" }
    }

    override fun <T> transaction(body: () -> T): T = try {
        db.runInTransaction<T>(body)
    } catch (e: android.database.SQLException) {
        AppLog.fail(LogOp.DbWrite, LogField.err(e))
        throw e
    }

    // contacts
    override fun upsertContact(c: ContactRecord) =
        contacts.upsert(ContactEntity(c.accountId, c.username, c.displayName, c.isContact, c.addedAt))
    override fun contact(id: String) = contacts.get(id)?.toRecord()
    override fun contacts() = contacts.all().map { it.toRecord() }

    // chats
    override fun upsertChat(c: ChatRecord) = chats.upsert(
        ChatEntity(
            c.id, c.isRequest, c.unread, c.muted, c.lastActivity, c.pinnedAt, c.archived, c.timerSeconds,
            c.kind, c.conversationId, c.title, c.photo, c.groupVer, c.membersVersion, c.myState, c.markedUnread, c.hidden,
        ),
    )
    override fun chat(id: String) = chats.get(id)?.toRecord()
    override fun chats() = chats.all().map { it.toRecord() }
    override fun setUnread(chatId: String, n: Int) = chats.setUnread(chatId, n)
    override fun setRequest(chatId: String, value: Boolean) = chats.setRequest(chatId, value)
    override fun bumpActivity(chatId: String, at: Long) = chats.bumpActivity(chatId, at)
    override fun reduceUnread(chatId: String, n: Int) = chats.reduceUnread(chatId, n)
    override fun bumpChat(chatId: String, unreadDelta: Int, at: Long) = chats.bumpChat(chatId, unreadDelta, at)
    override fun setPinnedAt(chatId: String, at: Long?) = chats.setPinnedAt(chatId, at)
    override fun setMuted(chatId: String, muted: Boolean) = chats.setMuted(chatId, muted)
    override fun setArchived(chatId: String, archived: Boolean) = chats.setArchived(chatId, archived)
    override fun setMarkedUnread(chatId: String, marked: Boolean) = chats.setMarkedUnread(chatId, marked)
    override fun unhideChat(chatId: String) = chats.unhide(chatId)
    override fun clearChat(chatId: String) {
        val paths = ArrayList<String>()
        transaction {
            val ids = messages.idsInChat(chatId)
            ids.chunked(500).forEach { chunk ->
                paths += messages.pathsFor(chunk)
                outbox.removeAll(chunk)
                messages.deleteByIds(chunk)
            }
            chats.deleteOutbox(chatId)
            chats.deletePollVotes(chatId)
            chats.clearDraft(chatId)
            chats.setUnread(chatId, 0)
            chats.setMarkedUnread(chatId, false)
            chats.setHidden(chatId, true)
        }
        // Files go after the commit, and only from inside the app's media folders.
        paths.forEach { p -> runCatching { java.io.File(p).takeIf(::insideMediaRoots)?.delete() } }
    }
    override fun draft(chatId: String) = chats.draft(chatId)
    override fun drafts() = chats.drafts().associate { it.chatId to it.text }
    override fun setDraft(chatId: String, text: String?, at: Long) =
        if (text.isNullOrBlank()) chats.deleteDraft(chatId) else chats.putDraft(chatId, text, at)
    override fun setTimer(chatId: String, seconds: Int) = chats.setTimer(chatId, seconds)
    override fun timerSeconds(chatId: String) = chats.timerSeconds(chatId) ?: 0
    override fun expiredUnread(now: Long, ownAccount: String): Map<String, Int> =
        messages.expiredUnread(now, ownAccount).associate { it.chatId to it.n }
    override fun expiredMessageIds(now: Long): List<String> = messages.expiredIds(now)
    override fun sweepExpired(now: Long, ownAccount: String): List<String> {
        val paths = ArrayList<String>()
        val removed = transaction {
            val ids = messages.expiredIds(now)
            // 500 at a time: SQLite caps the number of variables in one statement.
            ids.chunked(500).forEach { chunk ->
                paths += messages.pathsFor(chunk)
                messages.unreadAmong(chunk, ownAccount).forEach { chats.reduceUnread(it.chatId, it.n) }
                outbox.removeAll(chunk)
                messages.deleteByIds(chunk)
            }
            ids
        }
        // Files go after the commit: a rolled-back sweep must not leave rows pointing at deleted files.
        // A stored path is only ever deleted when it is inside the app's media folders (after resolving "..").
        paths.forEach { p -> runCatching { java.io.File(p).takeIf(::insideMediaRoots)?.delete() } }
        return removed
    }

    private fun insideMediaRoots(file: java.io.File): Boolean {
        val path = file.canonicalFile.toPath()
        return mediaRoots.any { path.startsWith(it.canonicalFile.toPath()) }
    }

    // profiles
    override fun profile(accountId: String) = messages.profile(accountId)?.let { ProfileRecord(it.accountId, it.name, it.photo, it.ver) }
    override fun saveProfile(accountId: String, name: String, photo: ByteArray?, ver: Int): Boolean = transaction {
        if (!ProfileMerge.accept(messages.profileVer(accountId), ver)) return@transaction false
        messages.putProfile(ProfileEntity(accountId, name, photo, ver))
        true
    }

    override fun deleteChat(id: String) = transaction {
        chats.deleteOutbox(id)
        chats.delete(id)
    }

    // groups
    override fun upsertGroup(chatId: String, conversationId: String, title: String?, now: Long) {
        GroupStoreRules.requireGroup(conversationId, title)
        try {
            upsertGroupChecked(chatId, conversationId, title, now)
        } catch (e: android.database.sqlite.SQLiteConstraintException) {
            // The unique index on `conversation_id`: another chat already holds this conversation.
            throw IllegalArgumentException("conversation already has a chat", e)
        }
    }

    private fun upsertGroupChecked(chatId: String, conversationId: String, title: String?, now: Long) = transaction {
        val existing = chats.get(chatId)
        if (existing == null) {
            chats.insertNew(
                ChatEntity(chatId, false, 0, false, now, kind = ChatKind.GROUP, conversationId = conversationId, title = title),
            )
        } else {
            require(existing.kind == ChatKind.GROUP) { "Not a group chat" }
            chats.setConversationId(chatId, conversationId)
        }
    }

    override fun setGroupMembers(chatId: String, members: List<GroupMemberRecord>, version: Long): List<GroupMemberRecord>? {
        GroupStoreRules.requireMembers(members, version)
        return transaction {
            val chat = chats.get(chatId)
            if (chat == null || chat.kind != ChatKind.GROUP || (chat.membersVersion != null && version <= chat.membersVersion)) {
                return@transaction null
            }
            val old = chats.members(chatId).map { GroupMemberRecord(it.accountId, it.role) }
            chats.clearMembers(chatId)
            chats.insertMembers(members.sortedBy { it.accountId }.map { GroupMemberEntity(chatId, it.accountId, it.role) })
            chats.setMembersVersion(chatId, version)
            old
        }
    }

    override fun groupMembers(chatId: String) = chats.members(chatId).map { GroupMemberRecord(it.accountId, it.role) }

    override fun setGroupInfo(chatId: String, title: String, photo: ByteArray?, ver: Int, sameVerReplaces: Boolean): Boolean {
        GroupStoreRules.requireInfo(title, photo)
        return transaction {
            val chat = chats.get(chatId)
            if (chat == null || chat.kind != ChatKind.GROUP || ver < 1 || (chat.groupVer != null && (if (sameVerReplaces) ver < chat.groupVer else ver <= chat.groupVer))) {
                return@transaction false
            }
            chats.setInfo(chatId, title, photo, ver)
            true
        }
    }

    override fun setMyState(chatId: String, state: String) {
        require(state in MyState.all) { "Unknown group state" }
        chats.setMyState(chatId, state)
    }

    override fun addReceipt(messageId: String, accountId: String, kind: String, at: Long): Boolean {
        require(kind in GroupStoreRules.receiptKinds) { "Unknown receipt kind" }
        return transaction {
            if (chats.messageCount(messageId) == 0 || chats.receiptCount(messageId, accountId, kind) > 0) return@transaction false
            chats.insertReceipt(ReceiptEntity(messageId, accountId, kind, at))
            true
        }
    }

    override fun receiptsFor(messageIds: List<String>): List<ReceiptRecord> =
        // Chunked under SQLite's variable limit.
        messageIds.distinct().chunked(500).flatMap { chunk -> chats.receiptsForMessages(chunk) }
            .map { ReceiptRecord(it.messageId, it.accountId, it.kind, it.at) }

    override fun receipts(messageId: String) = chats.receipts(messageId).map { ReceiptRecord(it.messageId, it.accountId, it.kind, it.at) }

    // conversations
    override fun upsertConversation(c: ConversationRecord) {
        requireMode(c.mode)
        c.innerMode?.let(::requireMode)
        conversations.upsert(
        ConversationEntity(c.serverId, c.chatId, c.groupId, c.mode, c.innerMode, c.modeMismatch, c.epoch, c.active, c.createdAt),
        )
    }
    override fun deleteConversation(serverId: String) = conversations.delete(serverId)
    override fun conversations(chatId: String) = conversations.forChat(chatId).map { it.toRecord() }
    override fun conversation(serverId: String) = conversations.get(serverId)?.toRecord()
    override fun conversationByGroup(groupId: ByteArray) = conversations.byGroup(groupId)?.toRecord()
    override fun preferredConversation(chatId: String) = conversations.preferred(chatId)?.toRecord()
    override fun deactivateConversation(serverId: String) = conversations.deactivate(serverId)
    override fun setEpoch(serverId: String, epoch: Long) = conversations.setEpoch(serverId, epoch)
    override fun pinInnerMode(serverId: String, mode: String): Boolean {
        requireMode(mode)
        return pin(serverId, mode)
    }
    private fun pin(serverId: String, mode: String): Boolean = transaction {
        val current = conversations.get(serverId)?.innerMode
        when {
            current == mode -> true
            current != null -> {
                conversations.flagMismatch(serverId)
                false
            }
            else -> {
                conversations.setInnerMode(serverId, mode)
                true
            }
        }
    }
    override fun setServerMode(serverId: String, mode: String) {
        requireMode(mode)
        conversations.setMode(serverId, mode)
    }
    override fun flagModeMismatch(serverId: String) = conversations.flagMismatch(serverId)

    // members and safety
    override fun members(conversationId: String) =
        conversations.members(conversationId).map { MemberRecord(it.identity, it.signatureKey) }
    override fun replaceMembers(conversationId: String, members: List<MemberRecord>) = transaction {
        conversations.clearMembers(conversationId)
        conversations.insertMembers(members.map { MemberEntity(conversationId, it.identity, it.signatureKey) })
    }
    override fun safety(chatId: String) = safety.get(chatId)?.let { SafetyRecord(it.current, it.verified) }
    override fun setSafetyCurrent(chatId: String, current: String) = safety.setCurrent(chatId, current)
    override fun setVerified(chatId: String, verified: String?) = safety.setVerified(chatId, verified)

    // messages
    override fun insertMessage(m: MessageRecord): Boolean {
        // A message deleted for me is never stored again, whatever delivers it.
        if (messages.isHidden(m.id)) return false
        val inserted = messages.insert(m.toEntity()) != -1L
        // A message stored for a removed one-to-one chat brings it back into the list.
        if (inserted) chats.unhide(m.chatId)
        return inserted
    }
    override fun message(id: String) = messages.get(id)?.toRecord()
    override fun messages(chatId: String, before: MessageRecord?, limit: Int): List<MessageRecord> {
        val rows = if (before == null) messages.newest(chatId, clock(), limit) else messages.olderThan(chatId, before.sentAt, before.id, clock(), limit)
        return rows.map { it.toRecord() }.reversed()
    }
    override fun updateStatus(ids: List<String>, status: String) {
        if (ids.isEmpty()) return
        transaction {
            // SQLite allows 32766 variables; chunk well below it.
            ids.chunked(500).forEach { chunk ->
                val rank = STATUS_RANK[status]
                if (rank != null) messages.raiseStatus(chunk, status, rank) else messages.forceStatus(chunk, status)
            }
        }
    }
    override fun deleteUnsentMessage(id: String, sender: String): Boolean = transaction {
        val removed = messages.deleteUnsent(id, sender) > 0
        if (removed) outbox.remove(id)
        removed
    }
    override fun replaceUnsentEnvelope(id: String, sender: String, envelope: ByteArray, folded: String, receivedAt: Long) = transaction {
        val replaced = messages.replaceUnsentEnvelope(id, sender, envelope, folded, receivedAt) > 0
        // A ciphertext made for the old envelope must never go out for the new one.
        if (replaced) outbox.clearCiphertext(id)
        replaced
    }
    override fun applyEdit(id: String, sender: String, envelope: ByteArray, folded: String, at: Long, caption: String?, linkPreview: String?) =
        messages.applyEdit(id, sender, envelope, folded, at, caption, linkPreview) > 0
    override fun markDeleted(id: String, sender: String): Boolean {
        val paths = ArrayList<String>()
        val marked = transaction {
            val done = messages.markDeleted(id, sender) > 0
            if (done) {
                paths += messages.pathsFor(listOf(id))
                messages.deleteAttachmentsFor(id)
            }
            done
        }
        // Files go after the commit, and only from inside the app's media folders.
        paths.forEach { p -> runCatching { java.io.File(p).takeIf(::insideMediaRoots)?.delete() } }
        return marked
    }
    override fun hideMessage(id: String, ownAccount: String): Boolean {
        val paths = ArrayList<String>()
        val hidden = transaction {
            val m = messages.get(id) ?: return@transaction false
            paths += messages.pathsFor(listOf(id))
            messages.unreadAmong(listOf(id), ownAccount).forEach { chats.reduceUnread(it.chatId, it.n) }
            outbox.removeAll(listOf(id))
            messages.deletePollVotesFor(id)
            // Reactions and attachment rows go with the message row (cascade).
            messages.deleteByIds(listOf(id))
            messages.hide(HiddenMessageEntity(id, m.chatId))
            true
        }
        paths.forEach { p -> runCatching { java.io.File(p).takeIf(::insideMediaRoots)?.delete() } }
        return hidden
    }
    override fun isHidden(id: String) = messages.isHidden(id)
    override fun setReaction(messageId: String, accountId: String, emoji: String) {
        if (emoji.isEmpty()) messages.removeReaction(messageId, accountId)
        else messages.setReaction(ReactionEntity(messageId, accountId, emoji))
    }
    override fun setPollVote(pollId: String, accountId: String, chatId: String, optionIds: List<String>, at: Long) {
        transaction {
            val old = chats.pollVoteAt(pollId, accountId)
            if (old == null || old < at) chats.putPollVote(PollVoteEntity(pollId, accountId, chatId, optionIds.joinToString("\u001F"), at))
        }
    }

    override fun pollVotes(pollId: String) = chats.pollVotes(pollId).map {
        PollVoteRecord(it.pollId, it.accountId, it.chatId, if (it.optionIds.isEmpty()) emptyList() else it.optionIds.split('\u001F'), it.at)
    }

    override fun reactions(messageId: String) = messages.reactions(messageId).map { ReactionRecord(it.messageId, it.accountId, it.emoji) }

    override fun search(query: String, limit: Int): List<SearchHit> {
        val q = TextFold.fold(query)
        if (q.isEmpty()) return emptyList()
        if (q.codePointCount(0, q.length) < 3 || !hasFts) {
            val escaped = q.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")
            return messages.searchLike("%$escaped%", clock(), limit).map { SearchHit(it.chatId, it.id) }
        }
        // The trigram tokenizer matches a quoted phrase as a substring of 3 or more characters.
        val phrase = "\"" + q.replace("\"", "\"\"") + "\""
        val sql = "SELECT m.chat_id, m.id FROM messages_fts JOIN messages m ON m.rowid = messages_fts.rowid " +
            "WHERE messages_fts MATCH ? AND m.deleted = 0 AND (m.expires_at IS NULL OR m.expires_at > ?) ORDER BY m.sent_at DESC LIMIT ?"
        db.openHelper.readableDatabase.query(SimpleSQLiteQuery(sql, arrayOf<Any?>(phrase, clock(), limit))).use { c ->
            val hits = ArrayList<SearchHit>()
            while (c.moveToNext()) hits.add(SearchHit(c.getString(0), c.getString(1)))
            return hits
        }
    }

    // attachments
    override fun upsertAttachment(a: AttachmentRecord) {
        requireState(a.state)
        messages.upsertAttachment(
            AttachmentEntity(a.id, a.messageId, a.kind, a.key, a.digest, a.size, a.cipherSize, a.state, a.downloaded, a.localPath),
        )
    }
    override fun attachment(id: String) = messages.attachment(id, clock())?.toRecord()
    override fun attachmentOwner(id: String): String? = messages.attachmentOwner(id)
    override fun attachmentForMessage(messageId: String) = messages.attachmentForMessage(messageId, clock())?.toRecord()
    override fun setAttachmentState(id: String, state: String, downloaded: Long, localPath: String?) {
        requireState(state)
        messages.setAttachmentState(id, state, downloaded, localPath)
    }

    // outbox
    override fun enqueue(o: OutboxRecord) = outbox.enqueue(o.toEntity())
    override fun enqueueSend(message: MessageRecord, outbox: OutboxRecord) = transaction {
        insertMessage(message)
        enqueue(outbox)
    }
    override fun dueOutbox(at: Long) = outbox.due(at).map { it.toRecord() }
    override fun dueOutboxHeads(at: Long) = outbox.dueHeads(at).map { it.toRecord() }
    override fun completeSend(id: String, status: String) = transaction {
        updateStatus(listOf(id), status)
        outbox.remove(id)
    }
    override fun requeueSend(id: String, now: Long): Boolean = transaction {
        val m = messages.get(id) ?: return@transaction false
        // Only a message that is still failed goes back in the queue: a second quick tap changes no row and enqueues nothing.
        if (messages.resetForRetry(id, now) == 0) return@transaction false
        enqueue(OutboxRecord(id, m.chatId, m.envelope, 0, now))
        true
    }
    override fun bumpOutbox(id: String, nextAttemptAt: Long) = outbox.bump(id, nextAttemptAt)
    override fun removeOutbox(id: String) = outbox.remove(id)
    override fun storeCiphertext(id: String, conversationId: String, epoch: Long, ciphertext: ByteArray) = outbox.storeCiphertext(id, conversationId, epoch, ciphertext)

    // raw inbox and processed hashes
    override fun insertRaw(items: List<RawInboxRecord>) = outbox.insertRaw(items.map { it.toEntity() })
    override fun rawItems(limit: Int) = outbox.raw(limit).map { it.toRecord() }
    override fun deleteRaw(cursor: Long) = outbox.deleteRaw(cursor)
    override fun markProcessed(hash: ByteArray, at: Long): Boolean = outbox.markProcessed(ProcessedEntity(hash, at)) != -1L
    override fun isProcessed(hash: ByteArray) = outbox.processedCount(hash) > 0
    override fun pruneProcessed(olderThan: Long) = outbox.pruneProcessed(olderThan)

    // folders
    override fun folders() = misc.folders().map { FolderRecord(it.id, it.name, it.position) }
    override fun addFolder(f: FolderRecord) = misc.addFolder(FolderEntity(f.id, f.name, f.position))
    override fun renameFolder(id: String, name: String) = misc.renameFolder(id, name)
    override fun deleteFolder(id: String) = misc.deleteFolder(id)
    override fun moveFolder(id: String, to: Int): Unit = transaction {
        val ids = misc.folders().map { it.id }.toMutableList()
        if (ids.remove(id)) {
            ids.add(to.coerceIn(0, ids.size), id)
            ids.forEachIndexed { i, fid -> misc.setPosition(fid, i) }
        }
        Unit
    }
    override fun setFolderChats(folderId: String, chatIds: List<String>) = transaction {
        misc.clearFolderChats(folderId)
        misc.addFolderChats(chatIds.map { FolderChatEntity(folderId, it) })
    }
    override fun folderChats(folderId: String) = misc.folderChats(folderId)

    // blocked
    override fun block(accountId: String, at: Long) = misc.block(BlockedEntity(accountId, at))
    override fun unblock(accountId: String) = misc.unblock(accountId)
    override fun isBlocked(accountId: String) = misc.blockedCount(accountId) > 0
    override fun blockedIds() = misc.blockedIds()

    // calls
    override fun insertCall(c: CallRecord) =
        misc.insertCall(CallEntity(c.id, c.chatId, c.video, c.outgoing, c.outcome, c.startedAt, c.durationSeconds))
    override fun calls(limit: Int) =
        misc.calls(limit).map { CallRecord(it.id, it.chatId, it.video, it.outgoing, it.outcome, it.startedAt, it.duration) }

    // key-value
    override fun get(key: String) = misc.kv(key)?.value
    override fun set(key: String, value: ByteArray) = misc.setKv(KvEntity(key, value))
    override fun entries(prefix: String): Map<String, ByteArray> =
        misc.kvPrefix(prefix, prefix.length).associate { it.key to it.value }

    override fun wipe() {
        transaction {
            // Children go with their chats, folders and messages by cascade.
            db.openHelper.writableDatabase.execSQL("DELETE FROM outbox")
            db.openHelper.writableDatabase.let { w ->
                listOf("profiles", "drafts", "messages", "chats", "contacts", "inbox_raw", "processed", "folders", "blocked", "kv", "calls").forEach {
                    w.execSQL("DELETE FROM $it")
                }
            }
        }
        // Drop deleted content from the write-ahead log file as well.
        db.openHelper.writableDatabase.query("PRAGMA wal_checkpoint(TRUNCATE)").close()
    }

    private fun requireMode(mode: String) = require(mode in ConversationMode.all) { "Unknown conversation mode" }
    private fun requireState(state: String) = require(state in AttachmentState.all) { "Unknown attachment state" }

    private companion object {
        val STATUS_RANK = mapOf("sending" to 0, "sent" to 1, "delivered" to 2, "read" to 3)
    }
}

private fun ContactEntity.toRecord() = ContactRecord(accountId, username, displayName, isContact, addedAt)
private fun ChatEntity.toRecord() = ChatRecord(
    id, isRequest, unread, muted, lastActivity, pinnedAt, archived, timerSeconds, kind, conversationId, title, photo, groupVer, membersVersion, myState, markedUnread, hidden,
)
private fun ConversationEntity.toRecord() = ConversationRecord(serverId, chatId, groupId, mode, innerMode, modeMismatch, epoch, active, createdAt)
private fun MessageRecord.toEntity() = MessageEntity(
    id, chatId, conversationId, senderAccount, senderDevice, sentAt, receivedAt, envelope, status, replyTo, editedAt,
    deleted, undecryptable, folded, expiresAt, caption, linkPreview,
)
private fun MessageEntity.toRecord() = MessageRecord(
    id, chatId, conversationId, senderAccount, senderDevice, sentAt, receivedAt, envelope, status, replyTo, editedAt,
    deleted, undecryptable, folded, expiresAt, caption, linkPreview,
)
private fun AttachmentEntity.toRecord() = AttachmentRecord(id, messageId, kind, key, digest, size, cipherSize, state, downloaded, localPath)
private fun OutboxRecord.toEntity() = OutboxEntity(messageId, chatId, envelope, attempts, nextAttemptAt, ciphertext, cipherEpoch, cipherConversation)
private fun OutboxEntity.toRecord() = OutboxRecord(messageId, chatId, envelope, attempts, nextAttemptAt, ciphertext, cipherEpoch, cipherConversation)
private fun RawInboxRecord.toEntity() = InboxRawEntity(cursor, kind, conversationId, seq, epoch, senderAccount, senderDevice, payload, sentAt)
private fun InboxRawEntity.toRecord() = RawInboxRecord(cursor, kind, conversationId, seq, epoch, senderAccount, senderDevice, payload, sentAt)
