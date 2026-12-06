package org.example.app.messaging

import java.io.File
import java.nio.file.Files
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.test.runTest
import org.example.app.core.chats.DeleteRules
import org.example.app.core.chats.MessageContent
import org.example.app.messaging.content.ContentEnvelope
import org.example.app.messaging.ports.AttachmentRecord
import org.example.app.messaging.ports.AttachmentState
import org.example.app.messaging.ports.ContactRecord
import org.example.app.messaging.sync.NOW
import org.example.app.messaging.sync.Rig
import org.example.app.messaging.sync.TestDevice

/** Delete for me (R4) and the sender's window (R1/R5) against the live store. */
class LiveChatStoreDeleteTest {
    private val scope = CoroutineScope(Dispatchers.Default + Job())
    private val blobRoot = Files.createTempDirectory("blob").toFile().also { it.deleteOnExit() }

    private class QuietSocial : SocialPort {
        override suspend fun lookUpUser(username: String) = null
        override suspend fun block(accountId: String) = Unit
        override suspend fun unblock(accountId: String) = Unit
        override suspend fun report(accountId: String, conversationId: String?, messages: List<ReportedLine>) = Unit
    }

    private fun store(d: TestDevice) = LiveChatStore(
        device = d.me, mls = d.mls, server = d.api, repo = d.repo, lock = d.lock, clock = d.clock, conversations = d.manager,
        inbox = d.processor, membership = d.membership, sealer = d.sealer(), escrow = d.escrow,
        readReceiptsEnabled = { d.readReceiptsSwitch() }, maxAttachmentBytes = 1234L,
        dirs = MediaDirs(blobRoot, tmp("open"), tmp("temp")), social = QuietSocial(), scope = scope, fold = { it.lowercase() },
        mediaSweep = {},
    )

    private fun tmp(n: String): File = Files.createTempDirectory(n).toFile().also { it.deleteOnExit() }

    private suspend fun joined(): Triple<Rig, LiveChatStore, org.example.app.messaging.ports.ConversationRecord> {
        val rig = Rig().start()
        rig.bob1.repo.upsertContact(ContactRecord("acc-ana", "ana", "Ana", true, NOW))
        val conv = rig.ana1.manager.create("acc-bob")
        rig.bob1.processor.sync()
        return Triple(rig, store(rig.bob1), conv)
    }

    private fun blob(name: String) = File(blobRoot, name).also { it.writeText("x") }

    private fun attach(rig: Rig, messageId: String, file: File) =
        rig.bob1.repo.upsertAttachment(AttachmentRecord("att-$messageId", messageId, "photo", ByteArray(32), ByteArray(32), 1, 1, AttachmentState.LOCAL, 1, file.path))

    @Test
    fun deleteForMeHidesTheMessageErasesMediaAndSendsNothing() = runTest {
        val (rig, s, conv) = joined()
        rig.ana1.send(conv, ContentEnvelope.Text("m-1", NOW, "first"))
        rig.ana1.send(conv, ContentEnvelope.Text("m-2", NOW + 1, "second"))
        s.syncInbox()
        val file = blob("m-2.bin")
        attach(rig, "m-2", file)
        rig.ana1.processor.sync()
        s.deleteForMe("m-2", "acc-ana"); s.settle()
        assertNull(rig.bob1.repo.message("m-2"))
        assertFalse(file.exists(), "the downloaded file is gone")
        assertNull(rig.bob1.repo.attachment("att-m-2"))
        assertEquals(listOf("first"), s.chat("acc-ana")!!.messages.map { (it.content as MessageContent.Text).text }, "the chat moved back to the earlier message")
        assertEquals(0, rig.server.pending("acc-ana/ana1").size, "nothing was sent")
    }

    @Test
    fun aHiddenMessageStaysHiddenOnRedeliveryAndLaterEditsAndReactionsAreIgnored() = runTest {
        val (rig, s, conv) = joined()
        rig.ana1.send(conv, ContentEnvelope.Text("m-1", NOW, "hello"))
        s.syncInbox()
        s.deleteForMe("m-1", "acc-ana"); s.settle()
        assertTrue(rig.bob1.repo.isHidden("m-1"))
        rig.ana1.send(conv, ContentEnvelope.Text("m-1", NOW, "hello"))
        rig.ana1.send(conv, ContentEnvelope.Edit("e-1", NOW + 1, "m-1", "edited"))
        rig.ana1.send(conv, ContentEnvelope.React("r-1", NOW + 2, "m-1", "+"))
        s.syncInbox()
        assertNull(rig.bob1.repo.message("m-1"))
        assertTrue(rig.bob1.repo.reactions("m-1").isEmpty())
        assertTrue(s.chat("acc-ana")?.messages.orEmpty().none { it.id == "m-1" })
    }

    @Test
    fun deleteForMeOnAnUnreadMessageLowersTheUnreadCount() = runTest {
        val (rig, s, conv) = joined()
        rig.ana1.send(conv, ContentEnvelope.Text("m-1", NOW, "a"))
        rig.ana1.send(conv, ContentEnvelope.Text("m-2", NOW + 1, "b"))
        s.syncInbox()
        assertEquals(2, rig.bob1.repo.chat("acc-ana")?.unread)
        s.deleteForMe("m-1", "acc-ana"); s.settle()
        assertEquals(1, rig.bob1.repo.chat("acc-ana")?.unread)
    }

    @Test
    fun deleteForMeOnMyOwnSentMessageLeavesItOnTheOtherSide() = runTest {
        val (rig, s, _) = joined()
        s.send(MessageContent.Text("mine"), "acc-ana", null); s.settle()
        val mine = rig.bob1.repo.messages("acc-ana", null, 10).first { it.senderAccount == "acc-bob" }
        rig.ana1.processor.sync()
        s.deleteForMe(mine.id, "acc-ana"); s.settle()
        assertNull(rig.bob1.repo.message(mine.id))
        rig.ana1.processor.sync()
        assertFalse(rig.ana1.repo.message(mine.id)!!.deleted)
    }

    @Test
    fun deleteForEveryoneErasesTheSendersMediaToo() = runTest {
        val (rig, s, _) = joined()
        s.send(MessageContent.Text("pic"), "acc-ana", null); s.settle()
        val mine = rig.bob1.repo.messages("acc-ana", null, 10).first { it.senderAccount == "acc-bob" }
        val file = blob("mine.bin")
        attach(rig, mine.id, file)
        s.delete(mine.id, "acc-ana"); s.settle()
        assertTrue(rig.bob1.repo.message(mine.id)!!.deleted)
        assertFalse(file.exists())
    }

    @Test
    fun deleteForEveryoneDoesNothingOnceTheWindowHasClosed() = runTest {
        val (rig, s, _) = joined()
        s.send(MessageContent.Text("old"), "acc-ana", null); s.settle()
        val mine = rig.bob1.repo.messages("acc-ana", null, 10).first { it.senderAccount == "acc-bob" }
        rig.bob1.nowMs = mine.sentAt + DeleteRules.everyoneWindow * 1000 + 1000
        s.delete(mine.id, "acc-ana"); s.settle()
        assertFalse(rig.bob1.repo.message(mine.id)!!.deleted)
        assertNotNull(rig.bob1.repo.message(mine.id))
    }
}
