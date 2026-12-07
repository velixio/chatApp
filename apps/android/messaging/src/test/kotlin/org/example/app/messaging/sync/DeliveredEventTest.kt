package org.example.app.messaging.sync

import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import kotlinx.coroutines.test.runTest
import org.example.app.contracts.InboxItem
import org.example.app.messaging.content.ContentEnvelope
import org.example.app.messaging.ports.ConversationRecord

/** The server's delivered tick: the recipient reports before it acks, the sender maps the event to its own message. */
class DeliveredEventTest {
    private suspend fun joined(): Pair<Rig, ConversationRecord> {
        val rig = Rig().start()
        val record = rig.ana1.manager.create("acc-bob")
        rig.bob1.processor.sync()
        rig.ana1.processor.sync()
        rig.server.receivedReports.clear() // the mode message of the new chat was reported by the syncs above; m-1 is seq 2
        return rig to record
    }

    private suspend fun Rig.anaSends(id: String) {
        ana1.outbox.enqueue(ContentEnvelope.Text(id, NOW, "hi"), "acc-bob")
        ana1.outbox.flush()
    }

    private fun Rig.bobCalls() = server.calls.filter { it.startsWith("acc-bob/bob1 ") }

    private fun delivered(cursor: Long, conversationId: String, seq: Long?, clientMsgId: String?, from: String = "acc-bob") = InboxItem(
        cursor, "delivered", conversationId, seq, 0, from, "bob1",
        (if (clientMsgId == null) "{}" else """{"clientMsgID":"$clientMsgId"}""").encodeToByteArray(), Instant.ofEpochMilli(NOW),
    )

    @Test
    fun theReportGoesBeforeTheAck() = runTest {
        val (rig, record) = joined()
        rig.anaSends("m-1")
        rig.bob1.processor.sync()
        val calls = rig.bobCalls()
        val report = calls.indexOf("acc-bob/bob1 received")
        assertTrue(report >= 0 && calls[report + 1] == "acc-bob/bob1 ack", "received, then ack: $calls")
        assertEquals(listOf("acc-bob/bob1" to listOf(record.serverId to 2L)), rig.server.receivedReports)
        assertEquals("delivered", rig.bob1.repo.message("m-1")!!.status)
        rig.assertLockDiscipline()
    }

    @Test
    fun aFailedReportStillAcksAndStoresTheMessage() = runTest {
        val (rig, _) = joined()
        rig.anaSends("m-1")
        rig.server.failNextReceived = 1
        rig.bob1.processor.sync()
        assertEquals(1, rig.server.receivedReports.size)
        assertTrue(rig.server.pending("acc-bob/bob1").isEmpty(), "acked")
        assertTrue(rig.bob1.repo.message("m-1") != null)
    }

    @Test
    fun aDeliveredEventSetsDeliveredAndIsNeverShown() = runTest {
        val (rig, record) = joined()
        rig.anaSends("m-1")
        assertEquals("sent", rig.ana1.repo.message("m-1")!!.status)
        rig.bob1.processor.sync()
        val before = rig.ana1.mls.processCalls
        rig.ana1.processor.sync()
        assertEquals("delivered", rig.ana1.repo.message("m-1")!!.status)
        assertEquals(before, rig.ana1.mls.processCalls, "never decrypted")
        assertTrue(rig.ana1.repo.rawItems(10).isEmpty())
        assertTrue(rig.server.pending("acc-ana/ana1").isEmpty(), "acked")
        assertEquals(listOf("m-1"), rig.ana1.repo.messages("acc-bob", null, 10).map { it.id }, "no placeholder or line")
        assertEquals(record.serverId, org.example.app.messaging.send.SentSeqs.conversationOf(rig.ana1.repo, "m-1"))
    }

    @Test
    fun theClientMessageIdIsTheFallback() = runTest {
        val (rig, record) = joined()
        rig.anaSends("m-1")
        rig.server.inject("acc-ana/ana1") { delivered(it, record.serverId, 99, "m-1") }
        rig.ana1.processor.sync()
        assertEquals("delivered", rig.ana1.repo.message("m-1")!!.status)
    }

    @Test
    fun anEventThatMatchesNothingChangesNothingAndIsAcked() = runTest {
        val (rig, record) = joined()
        rig.anaSends("m-1")
        rig.server.inject("acc-ana/ana1") { delivered(it, record.serverId, 50, "nope") }
        rig.server.inject("acc-ana/ana1") { delivered(it, "other-conversation", 1, "m-1") }
        rig.server.inject("acc-ana/ana1") { delivered(it, record.serverId, 1, "m-1", from = "acc-ana") }
        rig.ana1.processor.sync()
        assertEquals("sent", rig.ana1.repo.message("m-1")!!.status)
        assertTrue(rig.server.pending("acc-ana/ana1").isEmpty())
    }

    @Test
    fun readIsNotDowngraded() = runTest {
        val (rig, record) = joined()
        rig.anaSends("m-1")
        rig.bob1.processor.sync()
        rig.ana1.processor.sync()
        rig.bob1.receipts.read("acc-ana", listOf("m-1"))
        rig.bob1.outbox.flush()
        rig.ana1.processor.sync()
        assertEquals("read", rig.ana1.repo.message("m-1")!!.status)
        rig.server.inject("acc-ana/ana1") { delivered(it, record.serverId, 1, "m-1") }
        rig.ana1.processor.sync()
        assertEquals("read", rig.ana1.repo.message("m-1")!!.status)
    }

    @Test
    fun anUnknownInboxKindIsAckedAndIgnored() = runTest {
        val (rig, record) = joined()
        for (identity in listOf("acc-ana/ana1", "acc-bob/bob1")) {
            rig.server.inject(identity) { InboxItem(it, "from-the-future", record.serverId, 1, 0, "acc-bob", "bob1", byteArrayOf(1, 2, 3), Instant.ofEpochMilli(NOW)) }
        }
        rig.ana1.processor.sync()
        rig.bob1.processor.sync()
        for (d in listOf(rig.ana1, rig.bob1)) {
            assertTrue(rig.server.pending(d.me.identity).isEmpty(), "acked")
            assertTrue(d.repo.rawItems(10).isEmpty())
            assertTrue(d.repo.messages("acc-bob", null, 10).none { it.undecryptable } && d.repo.messages("acc-ana", null, 10).none { it.undecryptable })
        }
    }
}
