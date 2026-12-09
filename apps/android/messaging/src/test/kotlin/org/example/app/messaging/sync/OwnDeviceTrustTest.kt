package org.example.app.messaging.sync

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.test.runTest
import org.example.app.messaging.content.ContentEnvelope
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
}
