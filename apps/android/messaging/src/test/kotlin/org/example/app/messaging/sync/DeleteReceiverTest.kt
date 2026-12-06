package org.example.app.messaging.sync

import java.io.File
import java.nio.file.Files
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import kotlinx.coroutines.test.runTest
import org.example.app.core.chats.DeleteRules
import org.example.app.messaging.content.ContentEnvelope
import org.example.app.messaging.ports.AttachmentRecord
import org.example.app.messaging.ports.AttachmentState
import org.example.app.messaging.ports.ConversationRecord

/** R3: a received delete is applied only inside the window, with a little clock skew, and only for messages not too old. */
class DeleteReceiverTest {
    private val window = DeleteRules.everyoneWindow * 1000
    private val skew = 300_000L
    private val day = 86_400_000L

    private suspend fun joinedRig(): Pair<Rig, ConversationRecord> {
        val rig = Rig().start()
        val record = rig.ana1.manager.create("acc-bob")
        rig.bob1.processor.sync()
        return rig to record
    }

    /** ana sends m-1 at [NOW]; bob receives it at [NOW]; then [deleteAt] arrives at bob's clock [arrivesAt]. Returns whether it was applied. */
    private suspend fun applied(deleteAt: Long, arrivesAt: Long): Boolean {
        val (rig, record) = joinedRig()
        rig.ana1.send(record, ContentEnvelope.Text("m-1", NOW, "hello"))
        rig.bob1.processor.sync()
        rig.bob1.nowMs = arrivesAt
        rig.ana1.send(record, ContentEnvelope.Delete("d-1", deleteAt, "m-1"))
        rig.bob1.processor.sync()
        return rig.bob1.repo.message("m-1")!!.deleted
    }

    @Test fun deleteInsideTheWindowIsApplied() = runTest { assertTrue(applied(NOW + 1000, NOW + 1000)) }

    @Test fun deleteAtTheEdgeOfTheWindowPlusSkewIsApplied() = runTest { assertTrue(applied(NOW + window + skew, NOW + window)) }

    @Test fun deleteLaterThanWindowPlusSkewIsIgnored() = runTest { assertFalse(applied(NOW + window + skew + 1000, NOW + window)) }

    @Test fun deleteStampedBeforeTheMessageIsIgnored() = runTest { assertFalse(applied(NOW - 1000, NOW)) }

    @Test fun aLateDeliveryStillAppliesWhenTheMessageIsStillRecent() = runTest {
        // Stamped inside the window but delivered 20 days after the message arrived (inbox retention).
        assertTrue(applied(NOW + 1000, NOW + 20 * day))
    }

    @Test fun deleteForAMessageReceivedMoreThanWindowPlus30DaysAgoIsIgnored() = runTest {
        assertFalse(applied(NOW + 1000, NOW + 33 * day))
    }

    @Test fun deleteBySomeoneElseIsIgnored() = runTest {
        val (rig, record) = joinedRig()
        rig.ana1.processor.sync()
        rig.ana1.send(record, ContentEnvelope.Text("m-1", NOW, "hello"))
        rig.bob1.processor.sync()
        val bobRecord = assertNotNull(rig.bob1.repo.conversation(record.serverId))
        rig.bob1.send(bobRecord, ContentEnvelope.Delete("d-1", NOW + 1, "m-1"))
        rig.bob2.processor.sync()
        assertFalse(rig.bob2.repo.message("m-1")!!.deleted)
    }

    @Test fun deleteForEveryoneErasesTheReceiversMediaFile() = runTest {
        val (rig, record) = joinedRig()
        rig.ana1.send(record, ContentEnvelope.Text("m-1", NOW, "photo"))
        rig.bob1.processor.sync()
        val file = File(Files.createTempDirectory("blob").toFile().also { it.deleteOnExit() }, "a.bin").also { it.writeText("x") }
        rig.bob1.repo.upsertAttachment(AttachmentRecord("att-1", "m-1", "photo", ByteArray(32), ByteArray(32), 1, 1, AttachmentState.LOCAL, 1, file.path))
        rig.ana1.send(record, ContentEnvelope.Delete("d-1", NOW + 5, "m-1"))
        rig.bob1.processor.sync()
        assertTrue(rig.bob1.repo.message("m-1")!!.deleted)
        assertFalse(file.exists(), "the downloaded file is gone")
        assertEquals(null, rig.bob1.repo.attachment("att-1"))
    }
}
