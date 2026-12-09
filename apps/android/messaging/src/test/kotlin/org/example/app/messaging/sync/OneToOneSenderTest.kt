package org.example.app.messaging.sync

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlinx.coroutines.test.runTest
import org.example.app.contracts.GroupId
import org.example.app.contracts.Incoming
import org.example.app.messaging.content.ContentCodec
import org.example.app.messaging.content.ContentEnvelope
import org.example.app.messaging.content.ReceiptKind
import org.example.app.messaging.ports.MessageRecord
import org.example.app.messaging.ports.RawInboxRecord

/** In a one-to-one chat only the peer and my own devices can add anything; any other MLS member is dropped without a trace. */
class OneToOneSenderTest {
    private fun raw(conversationId: String, sender: String) = RawInboxRecord(
        cursor = 77, kind = "message", conversationId = conversationId, seq = null, epoch = 1,
        senderAccount = sender.substringBefore('/'), senderDevice = sender.substringAfter('/'), payload = ByteArray(0), sentAt = NOW,
    )

    /** bob's side of a chat with ana; [sender] is the MLS identity of the message that reaches bob's handler. */
    private suspend fun applyAtBob(sender: String, envelope: ContentEnvelope): TestDevice {
        val rig = Rig().start()
        val record = rig.ana1.manager.create("acc-bob")
        rig.bob1.processor.sync()
        val bob = rig.bob1
        val conversation = assertNotNull(bob.repo.conversation(record.serverId))
        val incoming = Incoming.Application(GroupId(conversation.groupId), sender, ContentCodec.encode(envelope), 1)
        bob.repo.transaction { bob.handler.apply(incoming, raw(record.serverId, sender), bob.repo) }
        return bob
    }

    @Test
    fun aThirdAccountsMessageIsDropped() = runTest {
        val bob = applyAtBob("acc-cat/cat1", ContentEnvelope.Text("m-evil", NOW, "hi"))
        assertNull(bob.repo.message("m-evil"))
    }

    @Test
    fun aThirdAccountsReceiptHasNoEffect() = runTest {
        val rig = Rig().start()
        val record = rig.ana1.manager.create("acc-bob")
        val bob = rig.bob1
        bob.processor.sync()
        val conversation = assertNotNull(bob.repo.conversation(record.serverId))
        // A message of mine in this chat, still "sent".
        bob.repo.insertMessage(
            MessageRecord(
                id = "mine-1", chatId = "acc-ana", conversationId = record.serverId, senderAccount = "acc-bob", senderDevice = "bob1",
                sentAt = NOW, receivedAt = NOW, envelope = ContentCodec.encode(ContentEnvelope.Text("mine-1", NOW, "hi")), status = "sent",
            ),
        )
        val receipt = ContentEnvelope.Receipt("r-1", NOW, ReceiptKind.Read, listOf("mine-1"))
        val sender = "acc-cat/cat1"
        val incoming = Incoming.Application(GroupId(conversation.groupId), sender, ContentCodec.encode(receipt), 1)
        bob.repo.transaction { bob.handler.apply(incoming, raw(record.serverId, sender), bob.repo) }
        assertEquals("sent", bob.repo.message("mine-1")?.status, "a third account's read receipt does not change it")
        assertEquals(emptyList(), bob.repo.receipts("mine-1"))
        // The same receipt from the peer does.
        val fromPeer = Incoming.Application(GroupId(conversation.groupId), "acc-ana/ana1", ContentCodec.encode(receipt), 1)
        bob.repo.transaction { bob.handler.apply(fromPeer, raw(record.serverId, "acc-ana/ana1"), bob.repo) }
        assertEquals("read", bob.repo.message("mine-1")?.status)
    }

    @Test
    fun thePeersMessageIsStored() = runTest {
        val bob = applyAtBob("acc-ana/ana1", ContentEnvelope.Text("m-ok", NOW, "hi"))
        assertEquals("acc-ana", bob.repo.message("m-ok")?.senderAccount)
    }

    @Test
    fun aMessageFromMyOwnOtherDeviceIsStored() = runTest {
        val bob = applyAtBob("acc-bob/bob2", ContentEnvelope.Text("m-own", NOW, "hi"))
        assertEquals("sent", bob.repo.message("m-own")?.status)
    }
}
