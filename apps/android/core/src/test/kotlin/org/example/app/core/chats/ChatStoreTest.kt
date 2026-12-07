package org.example.app.core.chats

import kotlinx.coroutines.test.runTest
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class ChatStoreTest {
    private val now = Instant.parse("2026-10-28T12:00:00Z")
    private fun store() = SampleChatStore(SampleData.make(now), clock = { now })
    private val stranger2 = Contact("stranger2", "Someone New", "stranger2")

    @Test fun sampleDataMatchesIPhoneContent() {
        val data = SampleData.make(now)
        assertEquals(13, data.chats.size)
        assertEquals(listOf("All", "Unread", "Personal", "Work"), data.folders.map { it.name })
        val names = data.contacts.map { it.displayName }
        assertTrue("مريم" in names)
        assertTrue("प्रिया" in names)
        assertTrue(names.any { it.length >= 30 })
        assertEquals("Dr. Anantharaman Venkatasubramanian", names.first { it.length >= 30 })
        assertEquals(setOf("neha"), data.directory.keys)
        // One direct chat per contact, one counterpart each; the groups have none.
        val direct = data.chats.filter { !it.isGroup }
        assertEquals(direct.size, direct.map { it.contactId }.toSet().size)
        assertEquals(2, data.chats.count { it.isGroup })
        assertEquals(1, data.chats.count { it.isRequest })
        assertEquals(ChatEncryption.ServerReadable, data.chats.first { it.id == "chat-sam" }.encryption)
        assertEquals(2, data.chats.first { it.id == "chat-riya" }.unreadCount)
        assertEquals(6, data.chats.first { it.id == "chat-riya" }.messages.size)
    }

    @Test fun sampleDataShowsEveryRowState() {
        val chats = SampleData.make(now).chats
        assertTrue(chats.any { it.pinnedAt != null }, "a pinned chat")
        assertTrue(chats.any { it.muted && it.unreadCount > 0 }, "a muted chat with unread messages")
        assertTrue(chats.any { it.markedUnread }, "a chat marked unread")
        val groups = chats.filter { it.isGroup }
        assertTrue(groups.all { it.group != null && it.title != null })
        val family = groups.first { it.title == "Family" }
        assertTrue(family.messages.map { it.senderId }.filter { it != "system" }.toSet().size >= 4, "several senders")
        assertTrue(groups.any { it.lastMessage?.senderId == "me" }, "a group whose last message is mine")
        val lastMineStatuses = chats.mapNotNull { c -> c.lastMessage?.takeIf { it.senderId == "me" }?.status }.toSet()
        assertEquals(DeliveryStatus.entries.toSet(), lastMineStatuses, "every tick state as a last message of mine")
        assertTrue(chats.flatMap { it.messages }.any { it.content is MessageContent.Photo && it.media != null }, "a photo that draws itself")
    }

    @Test fun allFolderIsNewestFirstAndIncludesRequests() {
        val s = store()
        val all = s.chats(ChatFolder.All)
        // Pinned chats first (the group, pinned last, then Sam), then the rest newest first.
        assertEquals(listOf("g:sample-family", "chat-sam", "chat-riya"), all.take(3).map { it.id })
        assertEquals(13, all.size)
        assertEquals(listOf("chat-stranger1"), all.filter { it.isRequest }.map { it.id })
        assertEquals(setOf("chat-riya", "chat-dev", "g:sample-family", "chat-meera"), s.chats(ChatFolder.Unread).map { it.id }.toSet())
        assertEquals(4, s.unreadChatCount())
    }

    @Test fun strangersFirstMessageIsAnOrdinaryChatThatStillCarriesTheRequest() {
        val s = store()
        s.receive(MessageContent.Text("hello"), stranger2)
        val request = s.requests.value.first { it.contactId == "stranger2" }
        assertTrue(request.isRequest)
        assertEquals(1, request.unreadCount)
        assertTrue(request.folderIds.isEmpty())
        assertTrue(s.chats(ChatFolder.All).any { it.contactId == "stranger2" })
        assertTrue(s.chats(ChatFolder.Unread).any { it.contactId == "stranger2" })
        assertEquals(5, s.unreadChatCount())
        val requestsBefore = s.requests.value.size
        s.accept(request.id)
        assertFalse(s.chat(request.id)!!.isRequest)
        assertTrue(s.requests.value.none { it.contactId == "stranger2" })
        assertTrue(s.chats(ChatFolder.All).any { it.contactId == "stranger2" })
        // Adding the sender does not mark the chat read; it only ends the request.
        assertTrue(s.chats(ChatFolder.Unread).any { it.contactId == "stranger2" })
        assertEquals(5, s.unreadChatCount())
        assertEquals(requestsBefore - 1, s.requests.value.size)
        assertEquals("Someone New", s.contact("stranger2")?.displayName)
    }

    @Test fun acceptedRequestKeepsItsUnseenMessages() {
        val s = store()
        s.receive(MessageContent.Text("one"), stranger2)
        s.receive(MessageContent.Text("two"), stranger2)
        s.accept("chat-stranger2")
        assertEquals(2, s.chat("chat-stranger2")!!.unreadCount)
        assertTrue(s.chats(ChatFolder.Unread).any { it.id == "chat-stranger2" })
    }

    @Test fun safetyNumberForRiyaMatchesIPhone() {
        val expected = "01362 42799 87429 32984 72403 52061 32693 70749 47126 18555 90264 31133".split(" ")
        assertEquals(expected, store().safetyNumber("chat-riya")!!.groups)
    }

    @Test fun acceptingARequestMovesItToChatsAndAddsTheContact() {
        val s = store()
        s.accept("chat-stranger1")
        assertTrue(s.requests.value.isEmpty())
        assertNotNull(s.chats(ChatFolder.All).firstOrNull { it.id == "chat-stranger1" })
        assertNotNull(s.contacts.value.firstOrNull { it.id == "stranger1" })
    }

    @Test fun blockingRemovesChatAndContact() {
        val s = store()
        s.block("riya")
        assertTrue("riya" in s.blockedIds.value)
        assertNull(s.chat("chat-riya"))
        assertNull(s.contacts.value.firstOrNull { it.id == "riya" })
        s.block("stranger1")
        assertTrue(s.requests.value.isEmpty())
    }

    @Test fun reportRemembersChat() {
        val s = store()
        s.report("chat-stranger1")
        assertTrue("chat-stranger1" in s.reportedChatIds.value)
    }

    @Test fun markReadClearsUnread() {
        val s = store()
        s.markRead("chat-riya")
        assertEquals(0, s.chat("chat-riya")!!.unreadCount)
        assertTrue(s.chats(ChatFolder.Unread).none { it.id == "chat-riya" })
    }

    @Test fun markUnreadShowsUnreadUntilReadAndCountsOnTheChip() {
        val s = store()
        s.markRead("chat-arjun")
        val before = s.unreadChatCount()
        assertFalse(s.chat("chat-arjun")!!.isUnread)
        s.markUnread("chat-arjun")
        assertTrue(s.chat("chat-arjun")!!.markedUnread)
        assertEquals(0, s.chat("chat-arjun")!!.unreadCount)
        assertEquals(before + 1, s.unreadChatCount())
        assertTrue(s.chats(ChatFolder.Unread).any { it.id == "chat-arjun" })
        s.markRead("chat-arjun")
        assertFalse(s.chat("chat-arjun")!!.markedUnread)
        assertEquals(before, s.unreadChatCount())
    }

    @Test fun removeChatDeletesAOneToOneChatAndEnsureChatStartsItAgainEmpty() {
        val s = store()
        assertTrue(s.canRemoveChat("chat-riya"))
        s.removeChat("chat-riya")
        assertNull(s.chat("chat-riya"))
        assertTrue(s.chats.value.none { it.id == "chat-riya" })
        assertEquals("chat-riya", s.ensureChat("riya"))
        assertTrue(s.chat("chat-riya")!!.messages.isEmpty())
    }

    @Test fun removeChatLeavesAGroupThePersonIsStillIn() {
        val s = store()
        val group = s.chats.value.first { it.isGroup }
        assertFalse(s.canRemoveChat(group.id))
        s.removeChat(group.id)
        assertNotNull(s.chat(group.id))
    }

    @Test fun receiveFromContactCountsUnreadAndSendAppends() {
        val s = store()
        val arjun = s.contact("arjun")!!
        s.receive(MessageContent.Text("hey"), arjun)
        assertEquals(1, s.chat("chat-arjun")!!.unreadCount)
        s.send(MessageContent.Text("hi"), "chat-arjun", replyTo = null)
        val last = s.chat("chat-arjun")!!.lastMessage!!
        assertEquals("me", last.senderId)
        assertEquals(DeliveryStatus.Sent, last.status)
    }

    @Test fun incomingCallFromContactRingsAndStrangerIsSilentMissed() {
        val s = store()
        assertEquals(IncomingCallDecision.Ring, s.incomingCall("riya", video = false))
        assertEquals(IncomingCallDecision.SilentMissed, s.incomingCall("stranger1", video = true))
        val missed = s.chat("chat-stranger1")!!.lastMessage!!
        assertEquals(MessageContent.Call(CallSummary.MissedVideo), missed.content)
        assertEquals(0, s.chat("chat-stranger1")!!.unreadCount)
        assertEquals(IncomingCallDecision.SilentMissed, s.incomingCall("never-seen", video = false))
        assertTrue(s.requests.value.any { it.contactId == "never-seen" })
    }

    @Test fun recordCallAddsCallMessage() {
        val s = store()
        s.recordCall(CallSummary.Audio(125.0), "kiran", outgoing = true, at = now)
        val m = s.chat("chat-kiran")!!.lastMessage!!
        assertEquals("me", m.senderId)
        assertEquals(MessageContent.Call(CallSummary.Audio(125.0)), m.content)
        s.recordCall(CallSummary.MissedAudio, "newcomer-none", outgoing = false, at = now)
    }

    @Test fun pagingAndSearch() {
        val s = store()
        val page = s.messages("chat-riya", before = null, limit = 2)
        assertEquals(2, page.size)
        assertEquals("s6", page.last().id)
        val older = s.messages("chat-riya", before = page.first().id, limit = 10)
        assertEquals(listOf("s1", "s2", "s3", "s4"), older.map { it.id })
        val hits = s.searchMessages("REPORT", limit = 10)
        assertTrue(hits.isNotEmpty() && hits.all { it.chatId == "chat-sam" })
        assertTrue(s.searchMessages("  ", 10).isEmpty())
    }

    @Test fun editReactDelete() {
        val s = store()
        s.send(MessageContent.Text("typo"), "chat-kiran", null)
        val id = s.chat("chat-kiran")!!.lastMessage!!.id
        s.edit(id, "chat-kiran", "fixed")
        assertEquals(MessageContent.Text("fixed"), s.chat("chat-kiran")!!.lastMessage!!.content)
        assertNotNull(s.chat("chat-kiran")!!.lastMessage!!.editedAt)
        s.react("👍", id, "chat-kiran"); s.react("👍", id, "chat-kiran")
        assertTrue(s.chat("chat-kiran")!!.lastMessage!!.reactions.isEmpty())
        s.delete(id, "chat-kiran")
        assertEquals(MessageContent.Deleted, s.chat("chat-kiran")!!.lastMessage!!.content)
    }

    @Test fun deleteForMeRemovesTheMessageAndTheChatMovesToThePreviousOne() {
        val s = store()
        s.send(MessageContent.Text("first"), "chat-kiran", null)
        s.send(MessageContent.Text("second"), "chat-kiran", null)
        val id = s.chat("chat-kiran")!!.lastMessage!!.id
        s.deleteForMe(id, "chat-kiran")
        assertEquals(MessageContent.Text("first"), s.chat("chat-kiran")!!.lastMessage!!.content)
        assertTrue(s.chat("chat-kiran")!!.messages.none { it.id == id })
    }

    @Test fun foldersAddRenameMoveDelete() {
        val s = store()
        val f = s.addFolder("Family", setOf("chat-kiran"))
        assertEquals(listOf("chat-kiran"), s.chats(f).map { it.id })
        s.renameFolder(f.id, "Fam")
        assertEquals("Fam", s.folders.value.first { it.id == f.id }.name)
        s.moveFolder(f.id, 0)
        assertEquals(f.id, s.folders.value[2].id)
        s.renameFolder("all", "x")
        assertEquals("All", s.folders.value.first().name)
        s.deleteFolder(f.id)
        assertTrue(s.folders.value.none { it.id == f.id })
        assertTrue(s.chat("chat-kiran")!!.folderIds.isEmpty())
    }

    @Test fun addContactFindsDirectoryNames() = runTest {
        val s = store()
        assertEquals("Neha", s.addContact("Neha")?.displayName)
        assertNull(s.addContact("nobody"))
        assertEquals("riya", s.addContact("riya")?.id)
    }

    @Test fun ensureChatCreatesEmptyChat() = runTest {
        val s = store()
        s.addContact("neha")
        val id = s.ensureChat("neha")
        assertEquals(id, s.ensureChat("neha"))
        assertTrue(s.chat(id)!!.messages.isEmpty())
        assertFalse(s.chat(id)!!.isRequest)
    }

    @Test fun safetyNumberIsStableAndVerifiable() {
        val s = store()
        val n = s.safetyNumber("chat-riya")!!
        assertEquals(12, n.groups.size)
        assertTrue(n.groups.all { it.length == 5 && it.all(Char::isDigit) })
        assertEquals(n.groups, s.safetyNumber("chat-riya")!!.groups)
        s.setVerified(true, "chat-riya")
        assertTrue(s.safetyNumber("chat-riya")!!.isVerified)
        assertNull(s.safetyNumber("nope"))
    }

    @Test fun messagePreviewKeys() {
        fun m(c: MessageContent) = Message("x", "a", now, c, DeliveryStatus.Read, null, emptyList())
        assertEquals(MessagePreview.Text("hi"), m(MessageContent.Text("hi")).preview)
        assertEquals(MessagePreview.Resource("preview_voice", listOf("0:14")), m(MessageContent.Voice(14.0)).preview)
        assertEquals(MessagePreview.Resource("preview_video_call", listOf("12:00")), m(MessageContent.Call(CallSummary.Video(720.0))).preview)
        assertEquals(MessagePreview.Resource("preview_audio_call", listOf("0:00")), m(MessageContent.Call(CallSummary.Audio(0.0))).preview)
        assertEquals(MessagePreview.Resource("preview_audio_call", listOf("1:05")), m(MessageContent.Call(CallSummary.Audio(65.0))).preview)
        assertEquals(MessagePreview.Resource("preview_missed_audio_call"), m(MessageContent.Call(CallSummary.MissedAudio)).preview)
    }
}
