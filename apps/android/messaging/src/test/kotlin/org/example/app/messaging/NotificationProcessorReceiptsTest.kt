package org.example.app.messaging

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withTimeoutOrNull
import org.example.app.messaging.content.ContentEnvelope
import org.example.app.messaging.ports.ContactRecord
import org.example.app.messaging.ports.ConversationRecord
import org.example.app.messaging.send.PendingReceipts
import org.example.app.messaging.sync.NOW
import org.example.app.messaging.sync.Rig

/** The delivered receipt for a message the push path stored: recorded under the gate, sent after it. */
class NotificationProcessorReceiptsTest {
    private class Setup(val rig: Rig, val conv: ConversationRecord, val np: NotificationProcessor, val pending: PendingReceipts)

    private suspend fun setup(): Setup {
        val rig = Rig().start()
        rig.bob1.repo.upsertContact(ContactRecord("acc-ana", "ana", "Ana", true, NOW))
        val conv = rig.ana1.manager.create("acc-bob")
        rig.bob1.processor.sync()
        rig.bob1.receipts.attach(rig.bob1.processor, PendingReceipts(rig.bob1.repo))
        return Setup(rig, conv, rig.bob1.notifications(receipts = rig.bob1.receipts), PendingReceipts(rig.bob1.repo))
    }

    private suspend fun Setup.pushed(id: String) {
        rig.ana1.send(conv, ContentEnvelope.Text(id, NOW, "hello"))
        val item = rig.server.pending("acc-bob/bob1").last()
        rig.bob1.lock.withLock { np.onMessagePush(pad(item.payload)) }
    }

    private fun Rig.bobPosts() = server.messages.filter { it.sender == "acc-bob/bob1" }

    @Test
    fun aPushedMessageLeavesAPendingReceiptAndSendsNothingUnderTheLock() = runTest {
        val s = setup()
        s.pushed("m-1")
        assertEquals(mapOf("acc-ana" to listOf("m-1")), s.pending.byChat())
        assertEquals(0, s.rig.bobPosts().size)
        s.rig.assertLockDiscipline()
    }

    @Test
    fun theFlushAfterTheGateSendsItOnceAndClearsIt() = runTest {
        val s = setup()
        s.pushed("m-1")
        s.np.afterMessagePush()
        assertEquals(1, s.rig.bobPosts().size)
        assertEquals(emptyMap(), s.pending.byChat())
        s.np.afterMessagePush()
        s.rig.bob1.processor.sync()
        assertEquals(1, s.rig.bobPosts().size, "sent once")
        s.rig.assertLockDiscipline()
    }

    @Test
    fun aFailedSendKeepsTheMarkerAndTheNextDrainSendsIt() = runTest {
        val s = setup()
        s.pushed("m-1")
        s.rig.server.failNextMessages = 1
        s.np.afterMessagePush()
        assertEquals(0, s.rig.bobPosts().size)
        assertEquals(mapOf("acc-ana" to listOf("m-1")), s.pending.byChat())
        s.rig.bob1.processor.sync()
        assertEquals(1, s.rig.bobPosts().size)
        assertEquals(emptyMap(), s.pending.byChat())
    }

    @Test
    fun noDuplicateWhenTheDrainAlsoSeesTheMessage() = runTest {
        val s = setup()
        s.pushed("m-1")
        // The drain reports the same message as stored while its marker is still pending: one receipt, listing it once.
        val message = s.rig.bob1.repo.message("m-1")!!
        s.rig.bob1.receipts.delivered(listOf(org.example.app.messaging.sync.AppliedResult.Stored(message)), s.pending)
        s.np.afterMessagePush()
        s.rig.bob1.processor.sync()
        assertEquals(1, s.rig.bobPosts().size)
        assertTrue(s.pending.byChat().isEmpty())
    }

    @Test
    fun aPushedMessageIsReportedToTheServerAfterTheGateAndBeforeAnyAck() = runTest {
        val s = setup()
        s.pushed("m-1")
        assertTrue(s.rig.server.receivedReports.isEmpty(), "nothing under the gate")
        val acksBefore = s.rig.server.calls.count { it == "acc-bob/bob1 ack" }
        s.np.afterMessagePush()
        assertEquals(listOf("acc-bob/bob1" to listOf(s.conv.serverId to 1L)), s.rig.server.receivedReports)
        assertEquals(acksBefore, s.rig.server.calls.count { it == "acc-bob/bob1 ack" }, "the push path acks nothing")
        assertEquals(1, s.rig.server.pending("acc-ana/ana1").count { it.kind == "delivered" }, "the sender's device has the event")
        s.rig.assertLockDiscipline()
    }

    @Test
    fun aFailedReportAfterAPushIsRepeatedByTheFetchBeforeItAcks() = runTest {
        val s = setup()
        s.pushed("m-1")
        s.rig.server.failNextReceived = 1
        s.np.afterMessagePush()
        s.np.fetchOutcomes()
        assertEquals(2, s.rig.server.receivedReports.size)
        val calls = s.rig.server.calls.filter { it.startsWith("acc-bob/bob1 ") }
        val second = calls.lastIndexOf("acc-bob/bob1 received")
        assertEquals("acc-bob/bob1 ack", calls[second + 1])
        assertTrue(s.rig.server.pending("acc-bob/bob1").isEmpty())
    }

    @Test
    fun theFlushRunsOutsideTheGate() = runTest {
        val s = setup()
        s.pushed("m-1")
        // The lock is not re-entrant, like MlsGate: a flush inside it never returns (the send needs the lock).
        val finished = withTimeoutOrNull(5_000) { s.rig.bob1.lock.withLock { s.np.afterMessagePush() }; true }
        assertNull(finished, "a flush inside the gate hangs")
        assertEquals(0, s.rig.bobPosts().size)
        // Outside it, the same flush sends.
        s.np.afterMessagePush()
        assertEquals(1, s.rig.bobPosts().size)
    }
}
