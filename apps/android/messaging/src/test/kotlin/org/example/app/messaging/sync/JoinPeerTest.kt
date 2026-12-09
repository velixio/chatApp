package org.example.app.messaging.sync

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.test.runTest
import org.example.app.messaging.testing.FakeDeliveryServer

/** A one-to-one Welcome makes a chat only when its one other account is the one that sent it (or my own device did). */
class JoinPeerTest {
    @Test
    fun aNormalJoinMakesTheChatWithTheSender() = runTest {
        val rig = Rig().start()
        val record = rig.ana1.manager.create("acc-bob")
        rig.bob1.processor.sync()
        assertEquals("acc-ana", rig.bob1.repo.conversation(record.serverId)?.chatId)
    }

    @Test
    fun aChatMadeByMyOwnOtherDeviceIsAccepted() = runTest {
        val rig = Rig().start()
        val record = rig.ana1.manager.create("acc-bob")
        rig.ana2.processor.sync()
        assertEquals("acc-bob", rig.ana2.repo.conversation(record.serverId)?.chatId)
    }

    @Test
    fun aThreeAccountGroupIsRefusedAndMakesNoChatWithTheThirdAccount() = runTest {
        val server = FakeDeliveryServer()
        val ana = TestDevice(server, "acc-ana", "ana1")
        val bob = TestDevice(server, "acc-bob", "bob1")
        val cat = TestDevice(server, "acc-cat", "cat1")
        bob.api.uploadKeyPackages(bob.mls.makeKeyPackages(2))
        val conv = ana.api.createConversation("acc-bob")
        val bobKp = ana.api.claimKeyPackages("acc-bob").getValue("bob1")
        val catKp = cat.mls.makeKeyPackages(1).single()
        val bundle = ana.lock.withLock {
            val group = ana.mls.createGroup()
            ana.mls.add(listOf(bobKp, catKp), group)
        }
        ana.api.postCommit(conv.conversationId, 0, bundle.commit, bundle.welcome, listOf("bob1"), emptyList())
        bob.processor.sync()
        assertNull(bob.repo.conversation(conv.conversationId))
        assertNull(bob.repo.chat("acc-cat"), "no chat with the account the attacker hid")
        assertTrue(bob.repo.conversations("acc-ana").isEmpty())
        assertTrue(bob.repo.rawItems(10).isEmpty(), "not retried for ever")
    }

    @Test
    fun aPeerThatIsNotTheSenderIsRefused() = runTest {
        val rig = Rig().start()
        val record = rig.ana1.manager.create("acc-bob")
        rig.server.rewrite("acc-bob/bob1") { org.example.app.contracts.InboxItem(it.cursor, it.kind, it.conversationId, it.seq, it.epoch, "acc-eve", "eve1", it.payload, it.sentAt) }
        rig.bob1.processor.sync()
        assertNull(rig.bob1.repo.conversation(record.serverId))
        assertNull(rig.bob1.repo.chat("acc-ana"), "no chat with the member the sender named")
        assertNotNull(rig.bob1.repo.chat("acc-eve"), "the failure shows in the sender's own chat")
    }
}
