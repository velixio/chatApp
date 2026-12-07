package org.example.app.messaging

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.test.runTest
import org.example.app.core.profile.FullPhotoRef
import org.example.app.messaging.content.ContentEnvelope
import org.example.app.messaging.media.FullPhotoStore
import org.example.app.messaging.ports.ChatRecord
import org.example.app.messaging.ports.ContactRecord
import org.example.app.messaging.ports.ConversationRecord
import org.example.app.messaging.send.ProfileSender
import org.example.app.messaging.sync.NOW
import org.example.app.messaging.sync.Rig
import org.example.app.messaging.testing.InMemoryRepository

private val SMALL = TestJpeg.of()
private fun ref(id: String = "att_1") = FullPhotoRef(id, ByteArray(32) { 3 }, "0f".repeat(32), 1000, 1600, 900)

/** Where the full-size photo pointer lives and how it follows the profile version. */
class FullPhotoProfileTest {
    private val repo = InMemoryRepository()
    private val sender = ProfileSender(repo, "acc-me", { "Me" }, { 0L }) { _, _, _, _ -> }

    @Test fun ownPointerIsStoredWithThePhotoAndClearedWithIt() {
        sender.setPhoto(SMALL, ref())
        assertEquals(ref(), sender.ownFull())
        assertEquals(ref(), FullPhotoStore.own(repo))
        sender.setPhoto(null)
        assertNull(sender.ownFull())
        assertNull(FullPhotoStore.own(repo))
    }

    @Test fun aPhotoWithoutAFullCopyClearsTheOldPointer() {
        sender.setPhoto(SMALL, ref())
        sender.setPhoto(TestJpeg.of(200, 200, size = 50))
        assertNull(sender.ownFull())
    }

    @Test fun theEnvelopeCarriesFullOnlyWithAPhoto() {
        sender.setPhoto(SMALL, ref())
        val env = sender.envelope("id", 1)!!
        assertEquals(ref(), env.full)
        sender.setPhoto(null)
        assertNull(sender.envelope("id2", 2)!!.full)
    }

    @Test fun aRetriedUploadOfTheSamePhotoIsAnnouncedAsANewVersion() {
        sender.setPhoto(SMALL, null)
        val v1 = sender.ver()
        sender.setPhoto(SMALL, ref())
        assertTrue(sender.ver() > v1)
    }

    @Test fun adoptFromAnotherDeviceTakesTheFullPointer() {
        assertTrue(ProfileSender.adopt(repo, "acc-me", "Me", SMALL, 9, ref("att_9")))
        assertEquals(ref("att_9"), FullPhotoStore.own(repo))
        assertTrue(ProfileSender.adopt(repo, "acc-me", "Me", null, 10, ref("att_10")))
        assertNull(FullPhotoStore.own(repo))
    }

    @Test fun aContactPointerIsTiedToItsVersion() {
        FullPhotoStore.setContact(repo, "acc-ana", 5, ref())
        assertEquals(5 to ref(), FullPhotoStore.contact(repo, "acc-ana"))
        FullPhotoStore.setContact(repo, "acc-ana", 6, null)
        assertNull(FullPhotoStore.contact(repo, "acc-ana"))
        // A damaged value reads as none.
        repo.set(FullPhotoStore.CONTACT_PREFIX + "acc-ana", "{\"ver\":1,\"full\":{\"id\":\"../x\"}}".encodeToByteArray())
        assertNull(FullPhotoStore.contact(repo, "acc-ana"))
    }
}

class FullPhotoReceiveTest {
    private suspend fun setup(): Pair<Rig, ConversationRecord> {
        val rig = Rig().start()
        rig.bob1.repo.upsertContact(ContactRecord("acc-ana", "ana", "Ana", true, NOW))
        val conv = rig.ana1.manager.create("acc-bob")
        rig.bob1.processor.sync()
        return rig to conv
    }

    @Test fun theFullPointerFollowsTheProfileVersion() = runTest {
        val (rig, conv) = setup()
        rig.ana1.send(conv, ContentEnvelope.Profile("p1", NOW, "Ann", SMALL, 5, full = ref()))
        rig.bob1.processor.sync()
        assertEquals(5 to ref(), FullPhotoStore.contact(rig.bob1.repo, "acc-ana"))
        // An old app's profile (no `full`) with a newer version: no pointer.
        rig.ana1.send(conv, ContentEnvelope.Profile("p2", NOW + 1, "Ann", SMALL, 6))
        rig.bob1.processor.sync()
        assertNull(FullPhotoStore.contact(rig.bob1.repo, "acc-ana"))
        assertNotNull(rig.bob1.repo.profile("acc-ana"))
    }

    @Test fun anOlderVersionDoesNotReplaceThePointer() = runTest {
        val (rig, conv) = setup()
        rig.ana1.send(conv, ContentEnvelope.Profile("p1", NOW, "Ann", SMALL, 5, full = ref("new")))
        rig.ana1.send(conv, ContentEnvelope.Profile("p2", NOW + 1, "Ann", SMALL, 4, full = ref("old")))
        rig.bob1.processor.sync()
        assertEquals(5 to ref("new"), FullPhotoStore.contact(rig.bob1.repo, "acc-ana"))
    }
}
