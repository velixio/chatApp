package org.example.app.messaging.sync

import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.test.runTest
import org.example.app.contracts.GroupId
import org.example.app.contracts.Incoming
import org.example.app.messaging.content.Att
import org.example.app.messaging.content.ContentCodec
import org.example.app.messaging.content.ContentEnvelope
import org.example.app.messaging.ports.AttachmentState
import org.example.app.messaging.ports.RawInboxRecord
import org.example.app.messaging.ports.Repository

/** The attachment ID is chosen by the sender: a second message reusing it never takes over the first message's row or file. */
class AttachmentTakeoverTest {
    private fun photo(id: String, att: String, digest: Byte = 1) =
        ContentEnvelope.Photo(id, NOW, Att(att, ByteArray(32) { 1 }, ByteArray(32) { digest }, 10, 26), 1, 1)

    private class World(val bob: TestDevice, val deliverTo: (ContentEnvelope, Repository) -> Unit) {
        fun deliver(envelope: ContentEnvelope) = deliverTo(envelope, bob.repo)
    }

    private suspend fun world(): World {
        val rig = Rig().start()
        val record = rig.ana1.manager.create("acc-bob")
        rig.bob1.processor.sync()
        val bob = rig.bob1
        val conversation = assertNotNull(bob.repo.conversation(record.serverId))
        var cursor = 100L
        return World(bob) { envelope, repo ->
            cursor += 1
            val raw = RawInboxRecord(cursor, "message", record.serverId, null, 1, "acc-ana", "ana1", ByteArray(0), NOW)
            val incoming = Incoming.Application(GroupId(conversation.groupId), "acc-ana/ana1", ContentCodec.encode(envelope), 1)
            repo.transaction { bob.handler.apply(incoming, raw, repo) }
        }
    }

    @Test
    fun aSecondMessageReusingAnIdLeavesTheFirstRowAndFileAlone() = runTest {
        val w = world()
        val file = File.createTempFile("takeover", ".bin", File(System.getProperty("java.io.tmpdir")))
        file.writeText("original")
        try {
            w.deliver(photo("m-1", "att-1", digest = 1))
            w.bob.repo.setAttachmentState("att-1", AttachmentState.LOCAL, 10, file.path)
            w.deliver(photo("m-2", "att-1", digest = 2))

            val row = assertNotNull(w.bob.repo.attachment("att-1"))
            assertEquals("m-1", row.messageId)
            assertEquals(file.path, row.localPath)
            assertEquals(1.toByte(), row.digest[0])
            assertNotNull(w.bob.repo.message("m-2"), "the message itself is kept, like one with an attachment that is not supported")
            assertNull(w.bob.repo.attachmentForMessage("m-2"))

            // Deleting the second message for everyone removes nothing of the first.
            assertTrue(w.bob.repo.markDeleted("m-2", "acc-ana"))
            assertTrue(file.exists())
            assertEquals("m-1", w.bob.repo.attachment("att-1")?.messageId)
        } finally {
            file.delete()
        }
    }

    @Test
    fun processingTheSameMessageAgainIsIdempotent() = runTest {
        val w = world()
        w.deliver(photo("m-1", "att-1"))
        w.bob.repo.setAttachmentState("att-1", AttachmentState.LOCAL, 10, "/media/x")
        w.deliver(photo("m-1", "att-1"))
        val row = assertNotNull(w.bob.repo.attachment("att-1"))
        assertEquals("m-1", row.messageId)
        assertEquals(AttachmentState.LOCAL, row.state)
        assertEquals("/media/x", row.localPath)
    }

    @Test
    fun aFirstAttachmentIsStoredAsBefore() = runTest {
        val w = world()
        w.deliver(photo("m-1", "att-1"))
        val row = assertNotNull(w.bob.repo.attachmentForMessage("m-1"))
        assertEquals("att-1", row.id)
        assertEquals(AttachmentState.REMOTE, row.state)
    }

    /** The Room query hides the attachment row of an expired message; the by-ID lookup the takeover check uses must not. */
    private class HidesExpired(val inner: Repository, val now: () -> Long) : Repository by inner {
        override fun attachment(id: String) = inner.attachment(id)?.takeIf { row ->
            inner.message(row.messageId)?.expiresAt.let { it == null || it > now() }
        }
    }

    @Test
    fun anIdHeldByAnExpiredMessageCannotBeTakenOver() = runTest {
        val w = world()
        val view = HidesExpired(w.bob.repo) { w.bob.nowMs }
        w.deliverTo(ContentEnvelope.Photo("m-1", NOW, Att("att-1", ByteArray(32) { 1 }, ByteArray(32) { 1 }, 10, 26), 1, 1, ttl = 60), view)
        assertEquals("m-1", w.bob.repo.attachment("att-1")?.messageId)
        w.bob.nowMs = NOW + 10 * 60_000
        assertNull(view.attachment("att-1"), "the expired message's row is hidden from the filtered lookup")
        w.deliverTo(photo("m-2", "att-1", digest = 2), view)
        assertEquals("m-1", w.bob.repo.attachmentOwner("att-1"), "still the first message's row, so the sweep deletes its file")
        assertNull(w.bob.repo.attachmentForMessage("m-2"))
    }
}
