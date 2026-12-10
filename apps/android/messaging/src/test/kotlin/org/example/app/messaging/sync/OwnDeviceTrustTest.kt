package org.example.app.messaging.sync

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.test.runTest
import org.example.app.contracts.CallSealException
import org.example.app.messaging.content.ContentCodec
import org.example.app.messaging.content.ContentEnvelope
import org.example.app.messaging.sealer
import org.example.app.contracts.GroupId
import org.example.app.messaging.testing.FakeDeliveryServer

/** A leaf of my own account counts as one of my devices only when the server lists it; a stale list is refreshed, never trusted to drop. */
class OwnDeviceTrustTest {
    /** bob1's chat with ana; bob2 is bob's genuine second device and is in the group. */
    private suspend fun chat(): Pair<Rig, String> {
        val rig = Rig().start()
        val record = rig.ana1.manager.create("acc-bob")
        rig.bob1.processor.sync()
        rig.bob2.processor.sync()
        return rig to record.serverId
    }

    @Test
    fun aGenuineOtherDeviceIsAcceptedAfterTheListIsRefreshed() = runTest {
        val (rig, conv) = chat()
        // The cached list is stale: it does not have bob2 yet (a device linked since).
        OwnDevices.store(rig.bob1.repo, setOf("bob1"))
        rig.bob2.send(rig.bob2.repo.conversation(conv)!!, ContentEnvelope.Text("m-b2", NOW, "from my other device"))
        rig.bob1.processor.sync()
        assertEquals("sent", rig.bob1.repo.message("m-b2")?.status)
        assertEquals(setOf("bob1", "bob2"), OwnDevices.known(rig.bob1.repo))
    }

    @Test
    fun aMessageIsNotLostWhenTheListCannotBeRefreshed() = runTest {
        val (rig, conv) = chat()
        OwnDevices.store(rig.bob1.repo, emptySet())
        rig.bob2.send(rig.bob2.repo.conversation(conv)!!, ContentEnvelope.Text("m-b2", NOW, "hi"))
        rig.server.onCall = { identity, call -> if (identity == "acc-bob/bob1" && call == "devices") throw java.io.IOException("offline") }
        rig.bob1.processor.sync()
        assertNull(rig.bob1.repo.message("m-b2"), "not stored yet")
        assertTrue(rig.bob1.repo.rawItems(10).isNotEmpty(), "and not consumed: the item waits for the next drain")
        rig.server.onCall = null
        rig.bob1.processor.sync()
        assertEquals("sent", rig.bob1.repo.message("m-b2")?.status)
        assertTrue(rig.bob1.repo.rawItems(10).isEmpty())
    }

    @Test
    fun aFakeOwnDeviceAddedByThePeerIsDropped() = runTest {
        val server = FakeDeliveryServer()
        val ana = TestDevice(server, "acc-ana", "ana1")
        val bob = TestDevice(server, "acc-bob", "bob1")
        val fake = TestDevice(server, "acc-bob", "fake")
        for (d in listOf(ana, bob, fake)) d.api.uploadKeyPackages(d.mls.makeKeyPackages(2))
        // The server's list of bob's devices is the truth: it does not have `fake`.
        server.deviceListOverride = { list -> list.filter { it.id != "fake" } }
        val record = ana.manager.create("acc-bob")
        bob.processor.sync()
        // The peer (ana) made the group with a leaf named like bob's account (`acc-bob/fake`); it writes into the chat.
        fake.processor.sync()
        val fakeConversation = assertNotNull(fake.repo.conversation(record.serverId))
        fake.send(fakeConversation, ContentEnvelope.Text("m-fake", NOW, "I am you"))
        assertTrue(server.pending("acc-bob/bob1").any { it.kind == "message" }, "the message did reach bob's inbox")
        bob.processor.sync()
        assertNull(bob.repo.message("m-fake"), "not shown as sent by me")
        assertTrue(bob.repo.rawItems(10).isEmpty(), "and consumed: it will not come back")
    }

    @Test
    fun aMessageFromANewDeviceThatArrivesByTheCallPathIsHeldThenAppliedAfterTheListIsRead() = runTest {
        val (rig, conv) = chat()
        OwnDevices.store(rig.bob1.repo, setOf("bob1"))
        val bob2Conv = rig.bob2.repo.conversation(conv)!!
        val text = ContentCodec.encode(ContentEnvelope.Text("m-held", NOW, "hi"))
        val ct = rig.bob2.lock.withLock { rig.bob2.mls.encrypt(text, GroupId(bob2Conv.groupId)) }.ciphertext
        assertFailsWith<CallSealException.Undecryptable> { rig.bob1.sealer().open(ct, "acc-ana") }
        assertNull(rig.bob1.repo.message("m-held"), "not shown before the list is read")
        assertEquals(1, HeldOwn.all(rig.bob1.repo).size, "and not lost: it is kept decrypted")
        rig.bob1.processor.sync()
        assertEquals("sent", rig.bob1.repo.message("m-held")?.status)
        assertTrue(HeldOwn.all(rig.bob1.repo).isEmpty())
    }

    @Test
    fun aHeldMessageFromADeviceTheListDoesNotHaveIsDroppedAfterTheListIsRead() = runTest {
        val (rig, conv) = chat()
        OwnDevices.store(rig.bob1.repo, setOf("bob1"))
        val text = ContentCodec.encode(ContentEnvelope.Text("m-held", NOW, "hi"))
        val ct = rig.bob2.lock.withLock { rig.bob2.mls.encrypt(text, GroupId(rig.bob2.repo.conversation(conv)!!.groupId)) }.ciphertext
        assertFailsWith<CallSealException.Undecryptable> { rig.bob1.sealer().open(ct, "acc-ana") }
        rig.server.deviceListOverride = { list -> list.filter { it.id != "bob2" } }
        rig.bob1.processor.sync()
        assertNull(rig.bob1.repo.message("m-held"))
        assertTrue(HeldOwn.all(rig.bob1.repo).isEmpty())
    }

    @Test
    fun aFailingDeviceListReadDoesNotStopOtherConversations() = runTest {
        val w = GroupWorld(mapOf("acc-ana" to listOf("ana1"), "acc-bob" to listOf("bob1", "bob2"), "acc-cat" to listOf("cat1"))).start()
        val ana = w.device("ana1"); val bob1 = w.device("bob1"); val bob2 = w.device("bob2"); val cat = w.device("cat1")
        val withAna = ana.manager.create("acc-bob")
        val withCat = cat.manager.create("acc-bob")
        bob1.processor.sync(); bob2.processor.sync()
        OwnDevices.store(bob1.repo, emptySet())
        // bob2 writes in the chat with ana (bob1 has to read the device list for it); cat writes in the other chat, later.
        bob2.send(bob2.repo.conversation(withAna.serverId)!!, ContentEnvelope.Text("m-own", NOW, "from bob2"))
        ana.send(ana.repo.conversation(withAna.serverId)!!, ContentEnvelope.Text("m-same-chat", NOW, "behind it"))
        cat.send(cat.repo.conversation(withCat.serverId)!!, ContentEnvelope.Text("m-cat", NOW, "other chat"))
        w.server.onCall = { identity, call -> if (identity == "acc-bob/bob1" && call == "devices") throw java.io.IOException("offline") }
        bob1.processor.sync()
        assertEquals("acc-cat", bob1.repo.message("m-cat")?.senderAccount, "the other conversation went on")
        assertNull(bob1.repo.message("m-own"))
        assertNull(bob1.repo.message("m-same-chat"), "later items of the held conversation wait behind it")
        assertEquals(2, bob1.repo.rawItems(10).size)
        w.server.onCall = null
        bob1.processor.sync()
        assertEquals("sent", bob1.repo.message("m-own")?.status)
        assertEquals("acc-ana", bob1.repo.message("m-same-chat")?.senderAccount)
        assertTrue(bob1.repo.rawItems(10).isEmpty())
    }
}
