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
import org.example.app.messaging.ports.RawInboxRecord
import org.example.app.messaging.testing.FakeDeliveryServer

/** MLS identities are attacker-chosen strings: only exactly `<account>/<device>` is read as an account. */
class MlsIdentityTest {
    @Test
    fun onlyExactlyAccountSlashDeviceIsValid() {
        assertEquals(MlsIdentity("acc-ana", "ana1"), MlsIdentity.parse("acc-ana/ana1"))
        assertEquals(MlsIdentity("0b9f2c1e-7a53-4d2e-9a40-3c1f5d8e6b72", "d_1-X"), MlsIdentity.parse("0b9f2c1e-7a53-4d2e-9a40-3c1f5d8e6b72/d_1-X"))
        for (bad in listOf("/", "/acc-bob", "acc-bob/", "a/b/c", "", "noSlash", "a//b", "acc ana/ana1", "acc-ana/ana 1", "acc-ana/ana1\n", "é/x", "a".repeat(129) + "/d")) {
            assertNull(MlsIdentity.parse(bad), "'$bad'")
            assertNull(MlsIdentity.accountOf(bad))
            assertNull(MlsIdentity.deviceOf(bad))
        }
    }

    private fun raw(conversationId: String, sender: String) = RawInboxRecord(
        cursor = 77, kind = "message", conversationId = conversationId, seq = null, epoch = 1,
        senderAccount = "", senderDevice = "", payload = ByteArray(0), sentAt = NOW,
    )

    @Test
    fun aLeafNamedAfterMyAccountInAOneToOneChatIsDropped() = runTest {
        val rig = Rig().start()
        val record = rig.ana1.manager.create("acc-bob")
        rig.bob1.processor.sync()
        val bob = rig.bob1
        val conversation = assertNotNull(bob.repo.conversation(record.serverId))
        for (sender in listOf("/acc-bob", "/acc-ana")) {
            val plaintext = ContentCodec.encode(ContentEnvelope.Text("m-$sender", NOW, "hi"))
            val incoming = Incoming.Application(GroupId(conversation.groupId), sender, plaintext, 1)
            bob.repo.transaction { bob.handler.apply(incoming, raw(record.serverId, sender), bob.repo) }
            assertNull(bob.repo.message("m-$sender"))
        }
    }

    @Test
    fun aLeafNamedAfterAnAdminInAGroupGetsNoRights() = runTest {
        val w = GroupWorld.trio()
        w.device("ana1").groups.create(listOf("acc-bob", "acc-cat"), "Book club", null)
        w.device("ana1").outbox.flush()
        val bob = w.device("bob1")
        bob.processor.sync()
        val conversation = assertNotNull(bob.repo.conversation("conv-0001"))
        val plaintext = ContentCodec.encode(ContentEnvelope.Text("m-evil", NOW, "hi"))
        val incoming = Incoming.Application(GroupId(conversation.groupId), "/acc-ana", plaintext, 1)
        bob.repo.transaction { bob.handler.apply(incoming, raw("conv-0001", "/acc-ana"), bob.repo) }
        assertNull(bob.repo.message("m-evil"))
        assertNull(bob.handler.unlistedGroupConversation(incoming, bob.repo), "no list fetch for an identity that is not valid")
    }

    @Test
    fun aWelcomeWithASlashOnlyMemberIsRefusedWithoutACrash() = runTest {
        val server = FakeDeliveryServer()
        val ana = TestDevice(server, "acc-ana", "ana1")
        val bob = TestDevice(server, "acc-bob", "bob1")
        val evil = TestDevice(server, "", "")
        bob.api.uploadKeyPackages(bob.mls.makeKeyPackages(2))
        val conv = ana.api.createConversation("acc-bob")
        val bobKp = ana.api.claimKeyPackages("acc-bob").getValue("bob1")
        val evilKp = evil.mls.makeKeyPackages(1).single()
        val bundle = ana.lock.withLock {
            val group = ana.mls.createGroup()
            ana.mls.add(listOf(bobKp, evilKp), group)
        }
        ana.api.postCommit(conv.conversationId, 0, bundle.commit, bundle.welcome, listOf("bob1"), emptyList())
        bob.processor.sync()
        assertNull(bob.repo.conversation(conv.conversationId), "no conversation row")
        assertEquals(emptyList(), bob.repo.conversations("acc-ana"))
    }
}
