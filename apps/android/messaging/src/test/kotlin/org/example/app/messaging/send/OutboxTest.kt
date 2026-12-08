package org.example.app.messaging.send

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertFailsWith
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.example.app.contracts.DeliveryApi
import org.example.app.contracts.HpkeInfo
import org.example.app.contracts.ServerException
import org.example.app.messaging.content.ContentEnvelope
import org.example.app.messaging.content.ReceiptKind
import org.example.app.messaging.content.TextLimit
import org.example.app.messaging.ports.ConversationRecord
import org.example.app.messaging.sync.NOW
import org.example.app.messaging.sync.Rig
import org.example.app.messaging.sync.SimulatedKill
import org.example.app.messaging.testing.SoftwareHpke

class OutboxTest {
    /** ana1 created the conversation, bob1 and ana2 joined it. */
    private suspend fun joined(mode: String = "e2ee"): Pair<Rig, ConversationRecord> {
        val rig = Rig(mode).start()
        val record = rig.ana1.manager.create("acc-bob")
        rig.bob1.processor.sync()
        rig.ana2.processor.sync()
        return rig to record
    }

    private fun Rig.posted(id: String) = server.messages.filter { it.clientMsgId == id }

    private fun text(id: String, t: String = "hi") = ContentEnvelope.Text(id, NOW, t)

    @Test
    fun flushSendsQueuedMessageOnceAndMarksItSent() = runTest {
        val (rig, record) = joined()
        rig.ana1.outbox.enqueue(text("m-1"), "acc-bob")
        assertEquals("sending", rig.ana1.repo.message("m-1")?.status)
        rig.ana1.outbox.flush()
        assertEquals(1, rig.posted("m-1").size)
        assertNull(rig.posted("m-1").single().escrow)
        assertEquals("sent", rig.ana1.repo.message("m-1")?.status)
        assertTrue(rig.ana1.repo.dueOutbox(Long.MAX_VALUE).isEmpty())
        rig.bob1.processor.sync()
        assertEquals("m-1", rig.bob1.repo.messages("acc-ana", null, 10).single { !it.undecryptable }.id)
        assertEquals(record.serverId, rig.posted("m-1").single().conversationId)
        rig.assertLockDiscipline()
    }

    // Crash points

    @Test
    fun killedBeforeTheSendIsSentAfterRestart() = runTest {
        val (rig, _) = joined()
        rig.ana1.outbox.enqueue(text("m-1"), "acc-bob")
        val previous = rig.server.onCall
        rig.server.onCall = { identity, call ->
            previous?.invoke(identity, call)
            if (call == "postMessage" && identity == "acc-ana/ana1") throw SimulatedKill()
        }
        assertFailsWith<SimulatedKill> { rig.ana1.outbox.flush() }
        assertEquals(0, rig.posted("m-1").size)
        assertEquals("sending", rig.ana1.repo.message("m-1")?.status)
        assertEquals(1, rig.ana1.repo.dueOutbox(Long.MAX_VALUE).size)

        rig.server.onCall = previous
        rig.ana1.restart()
        rig.ana1.outbox.flush()
        assertEquals(1, rig.posted("m-1").size)
        assertEquals("sent", rig.ana1.repo.message("m-1")?.status)
        assertTrue(rig.ana1.repo.dueOutbox(Long.MAX_VALUE).isEmpty())
        rig.assertLockDiscipline()
    }

    @Test
    fun killedAfterTheSendBeforeTheAckSendsNothingTwice() = runTest {
        val (rig, _) = joined()
        rig.ana1.outbox.enqueue(text("m-1"), "acc-bob")
        rig.server.afterMessageApplied = { throw SimulatedKill() }
        assertFailsWith<SimulatedKill> { rig.ana1.outbox.flush() }
        // The server has it; this device does not know.
        assertEquals(1, rig.posted("m-1").size)
        assertEquals("sending", rig.ana1.repo.message("m-1")?.status)
        assertEquals(1, rig.ana1.repo.dueOutbox(Long.MAX_VALUE).size)

        rig.server.afterMessageApplied = null
        rig.ana1.restart()
        rig.ana1.outbox.flush()
        // Same client message ID: the server keeps one copy, and the outbox is settled.
        assertEquals(1, rig.posted("m-1").size)
        assertEquals("sent", rig.ana1.repo.message("m-1")?.status)
        assertTrue(rig.ana1.repo.dueOutbox(Long.MAX_VALUE).isEmpty())
        rig.bob1.processor.sync()
        assertEquals(listOf("m-1"), rig.bob1.repo.messages("acc-ana", null, 10).filter { !it.undecryptable }.map { it.id })
        rig.assertLockDiscipline()
    }

    @Test
    fun duplicateAckChangesNothing() = runTest {
        val (rig, _) = joined()
        rig.ana1.outbox.enqueue(text("m-1"), "acc-bob")
        rig.ana1.outbox.flush()
        // The UI queues the same envelope again (a double tap, a replayed intent): one message, one server copy.
        rig.ana1.outbox.enqueue(text("m-1"), "acc-bob")
        rig.ana1.outbox.flush()
        assertEquals(1, rig.posted("m-1").size)
        assertEquals(1, rig.ana1.repo.messages("acc-bob", null, 50).count { it.id == "m-1" })
        assertEquals("sent", rig.ana1.repo.message("m-1")?.status)
        // A second completion never lowers a status that moved on.
        rig.ana1.repo.updateStatus(listOf("m-1"), "read")
        rig.ana1.repo.completeSend("m-1", "sent")
        assertEquals("read", rig.ana1.repo.message("m-1")?.status)
        assertTrue(rig.ana1.repo.dueOutbox(Long.MAX_VALUE).isEmpty())
    }

    // Order and backoff

    @Test
    fun newerMessageNeverOvertakesAnOlderOneThatIsBackingOff() = runTest {
        val (rig, _) = joined()
        rig.server.failNextMessages = 1
        rig.ana1.outbox.enqueue(text("m-1"), "acc-bob")
        rig.ana1.outbox.enqueue(text("m-2"), "acc-bob")
        rig.ana1.outbox.flush()
        assertEquals(0, rig.posted("m-1").size + rig.posted("m-2").size)
        val head = rig.ana1.repo.dueOutbox(Long.MAX_VALUE).first { it.messageId == "m-1" }
        assertEquals(1, head.attempts)
        assertTrue(head.nextAttemptAt > NOW)
        assertEquals("sending", rig.ana1.repo.message("m-2")?.status)
    }

    @Test
    fun aSuspendedAccountHoldsMessagesWithoutUsingUpAttemptsAndSendsThemAfterTheLift() = runTest {
        val (rig, _) = joined()
        rig.server.suspended = true
        rig.ana1.outbox.enqueue(text("m-1"), "acc-bob")
        repeat(Outbox.MAX_ATTEMPTS + 5) { rig.ana1.outbox.flush() }
        val held = rig.ana1.repo.dueOutbox(Long.MAX_VALUE).single { it.messageId == "m-1" }
        assertEquals(0, held.attempts, "a suspended answer uses no attempt")
        assertEquals("sending", rig.ana1.repo.message("m-1")?.status, "not failed")
        rig.server.suspended = false
        rig.ana1.outbox.flush()
        assertEquals(1, rig.posted("m-1").size)
        assertEquals("sent", rig.ana1.repo.message("m-1")?.status)
    }

    @Test
    fun manualRetryOfAFailedMessageGoesToTheEnd() = runTest {
        val (rig, _) = joined()
        rig.ana1.outbox.enqueue(text("m-1"), "acc-bob")
        rig.ana1.repo.completeSend("m-1", "failed")
        rig.ana1.outbox.enqueue(text("m-2"), "acc-bob")
        assertTrue(rig.ana1.outbox.retry("m-1"))
        // Same instant for both rows: the order is the queue's, and the retried message is behind m-2.
        assertEquals("m-2", rig.ana1.repo.dueOutboxHeads(NOW).single().messageId)
        assertEquals("sending", rig.ana1.repo.message("m-1")?.status)
    }

    @Test
    fun twoQuickRetriesEnqueueOnce() = runTest {
        val (rig, _) = joined()
        rig.ana1.outbox.enqueue(text("m-1"), "acc-bob")
        rig.ana1.repo.completeSend("m-1", "failed")
        assertTrue(rig.ana1.outbox.retry("m-1"))
        assertFalse(rig.ana1.outbox.retry("m-1"))
        assertEquals(1, rig.ana1.repo.dueOutbox(Long.MAX_VALUE).count { it.messageId == "m-1" })
    }

    @Test
    fun composedTextIsCutAt4096Graphemes() = runTest {
        val (rig, _) = joined()
        val long = "ab".repeat(3000)
        rig.ana1.outbox.enqueue(text("m-1", long), "acc-bob")
        val stored = org.example.app.messaging.content.ContentCodec.decode(rig.ana1.repo.message("m-1")!!.envelope) as ContentEnvelope.Text
        assertEquals(TextLimit.truncate(long), stored.t)
        assertEquals(4096, stored.t.length)
    }

    // Escrow

    @Test
    fun noEscrowWhenPinnedE2ee() = runTest {
        val (rig, record) = joined("e2ee")
        // The server now claims server_readable; the creator's pinned mode is e2ee.
        rig.ana1.repo.setServerMode(record.serverId, "server_readable")
        rig.ana1.outbox.enqueue(text("m-1"), "acc-bob")
        rig.ana1.outbox.flush()

        assertEquals(0, rig.posted("m-1").size)
        assertTrue(rig.server.messages.all { it.escrow == null })
        assertEquals("failed", rig.ana1.repo.message("m-1")?.status)
        assertTrue(rig.ana1.repo.conversation(record.serverId)!!.modeMismatch)
        // One "messages paused" line, stored once; it names no encryption type.
        val line = rig.ana1.repo.message("sys-${record.serverId}-messagesPaused")
        assertNotNull(line)
        assertEquals("""{"messagesPaused":{}}""", line.envelope.decodeToString())
        // Sending stays paused for the next message too.
        rig.ana1.outbox.enqueue(text("m-2"), "acc-bob")
        rig.ana1.outbox.flush()
        assertEquals(0, rig.posted("m-2").size)
        assertEquals(1, rig.ana1.repo.messages("acc-bob", null, 50).count { it.id.endsWith("messagesPaused") })
    }

    @Test
    fun serverReadableChatSendsAnEscrowCopyThatTheServerKeyOpens() = runTest {
        val (rig, record) = joined("server_readable")
        rig.ana1.outbox.enqueue(text("m-1", "Lunch?"), "acc-bob")
        rig.ana1.outbox.flush()
        val escrow = assertNotNull(rig.posted("m-1").single().escrow)
        val plain = Json.parseToJsonElement(SoftwareHpke().open(rig.escrowKeys, HpkeInfo.ESCROW, escrow).decodeToString()).jsonObject
        assertEquals(record.serverId, plain["conversationID"]!!.jsonPrimitive.content)
        assertEquals("acc-ana", plain["senderAccountID"]!!.jsonPrimitive.content)
        assertEquals("Lunch?", plain["body"]!!.jsonObject["t"]!!.jsonPrimitive.content)
        rig.assertLockDiscipline()
    }

    @Test
    fun escrowRequiredRefreshesThenRetriesOnce() = runTest {
        val (rig, record) = joined("server_readable")
        // This device believes the server is e2ee (an old answer): it sends without a copy and the server refuses.
        rig.ana1.repo.setServerMode(record.serverId, "e2ee")
        val lookupsBefore = rig.server.calls.count { it == "acc-ana/ana1 conversation" }
        rig.ana1.outbox.enqueue(text("m-1"), "acc-bob")
        rig.ana1.outbox.flush()

        assertEquals("sent", rig.ana1.repo.message("m-1")?.status)
        assertNotNull(rig.posted("m-1").single().escrow)
        assertEquals(1, rig.server.calls.count { it == "acc-ana/ana1 conversation" } - lookupsBefore, "one mode refresh")
        assertEquals("server_readable", rig.ana1.repo.conversation(record.serverId)?.mode)
    }

    @Test
    fun escrowRequiredIsRetriedOnlyOnce() = runTest {
        val (rig, record) = joined("server_readable")
        var posts = 0
        val refusing = object : DeliveryApi by rig.ana1.api {
            override suspend fun postMessageReport(id: String, epoch: Long, ciphertext: ByteArray, escrow: ByteArray?, clientMsgId: String, expiresAtMs: Long?): org.example.app.contracts.PostedMessage =
                org.example.app.contracts.PostedMessage(postMessage(id, epoch, ciphertext, escrow, clientMsgId), emptyList())
            override suspend fun postMessage(id: String, epoch: Long, ciphertext: ByteArray, escrow: ByteArray?, clientMsgId: String): Long {
                posts += 1
                throw ServerException(400, "escrow_required", null, null)
            }
        }
        val outbox = Outbox(rig.ana1.me, rig.ana1.mls, refusing, rig.ana1.repo, rig.ana1.lock, rig.ana1.clock, rig.ana1.manager, rig.ana1.escrow, syncOnce = {}, readReceiptsEnabled = { true })
        val lookupsBefore = rig.server.calls.count { it == "acc-ana/ana1 conversation" }
        val failure = assertFailsWith<OutboxError.Rejected> { outbox.send(text("m-1"), rig.ana1.repo.conversation(record.serverId)!!) }
        assertEquals("escrow_required", failure.code)
        assertEquals(2, posts)
        assertEquals(1, rig.server.calls.count { it == "acc-ana/ana1 conversation" } - lookupsBefore)
    }

    @Test
    fun noPeerDeviceMarksTheConversationInactiveAndRetriesOnceInANewOne() = runTest {
        val rig = Rig().start()
        val old = rig.ana1.manager.create("acc-bob")
        var refused = 0
        val api = object : DeliveryApi by rig.ana1.api {
            override suspend fun postMessageReport(id: String, epoch: Long, ciphertext: ByteArray, escrow: ByteArray?, clientMsgId: String, expiresAtMs: Long?): org.example.app.contracts.PostedMessage =
                org.example.app.contracts.PostedMessage(postMessage(id, epoch, ciphertext, escrow, clientMsgId), emptyList())
            override suspend fun postMessage(id: String, epoch: Long, ciphertext: ByteArray, escrow: ByteArray?, clientMsgId: String): Long {
                if (id == old.serverId) { refused += 1; throw ServerException(409, "no_peer_device", null, null) }
                return rig.ana1.api.postMessage(id, epoch, ciphertext, escrow, clientMsgId)
            }
        }
        val outbox = Outbox(rig.ana1.me, rig.ana1.mls, api, rig.ana1.repo, rig.ana1.lock, rig.ana1.clock, rig.ana1.manager, rig.ana1.escrow, syncOnce = {}, readReceiptsEnabled = { true })
        outbox.send(text("m-1"), rig.ana1.repo.conversation(old.serverId)!!)
        assertEquals(1, refused)
        assertFalse(rig.ana1.repo.conversation(old.serverId)!!.active)
        val fresh = rig.ana1.repo.preferredConversation("acc-bob")!!
        assertTrue(old.serverId != fresh.serverId)
        assertEquals(fresh.serverId, rig.posted("m-1").single().conversationId)
    }

    @Test
    fun noPeerDeviceTwiceFailsTheSendWithoutLooping() = runTest {
        val rig = Rig().start()
        val old = rig.ana1.manager.create("acc-bob")
        var posts = 0
        val api = object : DeliveryApi by rig.ana1.api {
            override suspend fun postMessageReport(id: String, epoch: Long, ciphertext: ByteArray, escrow: ByteArray?, clientMsgId: String, expiresAtMs: Long?): org.example.app.contracts.PostedMessage =
                org.example.app.contracts.PostedMessage(postMessage(id, epoch, ciphertext, escrow, clientMsgId), emptyList())
            override suspend fun postMessage(id: String, epoch: Long, ciphertext: ByteArray, escrow: ByteArray?, clientMsgId: String): Long {
                posts += 1
                throw ServerException(409, "no_peer_device", null, null)
            }
        }
        val outbox = Outbox(rig.ana1.me, rig.ana1.mls, api, rig.ana1.repo, rig.ana1.lock, rig.ana1.clock, rig.ana1.manager, rig.ana1.escrow, syncOnce = {}, readReceiptsEnabled = { true })
        val failure = assertFailsWith<OutboxError.Rejected> { outbox.send(text("m-1"), rig.ana1.repo.conversation(old.serverId)!!) }
        assertEquals("no_peer_device", failure.code)
        assertEquals(2, posts)
    }

    @Test
    fun waitsForTheModeMessageWhenServerReadableAndNothingPinned() = runTest {
        val rig = Rig("server_readable").start()
        rig.ana1.manager.create("acc-bob")
        rig.bob1.processor.sync(maxItems = 1) // the Welcome only; the mode message is still waiting
        val joined = rig.bob1.repo.preferredConversation("acc-ana")!!
        assertNull(joined.innerMode)
        rig.bob1.outbox.enqueue(text("m-1"), "acc-ana")
        rig.bob1.outbox.flush()
        assertEquals(0, rig.posted("m-1").size)
        assertEquals("sending", rig.bob1.repo.message("m-1")?.status)
        assertEquals(0, rig.bob1.repo.dueOutbox(Long.MAX_VALUE).single().attempts)

        rig.bob1.processor.sync() // the mode message arrives and pins
        rig.bob1.outbox.flush()
        assertEquals(1, rig.posted("m-1").size)
        assertNotNull(rig.posted("m-1").single().escrow)
    }

    /** A bob who has the Welcome and whose inbox holds nothing more, so no mode message; one text queued; the clock is [hours] later. */
    private suspend fun modeWaitingRowAged(hours: Long): Rig {
        val rig = Rig("server_readable").start()
        rig.ana1.manager.create("acc-bob")
        rig.bob1.processor.sync(maxItems = 1) // the Welcome only
        rig.server.dropPending("acc-bob/bob1") // the mode message never comes
        rig.bob1.outbox.enqueue(text("m-1"), "acc-ana")
        rig.bob1.nowMs = NOW + hours * 3_600_000L
        return rig
    }

    private fun Rig.status() = bob1.repo.message("m-1")?.status

    @Test
    fun aModeWaitingRowOnASuspendedAccountIsNotFailedByAge() = runTest {
        val rig = modeWaitingRowAged(30)
        rig.bob1.processor.sync() // one full answered fetch BEFORE the suspension: the row alone would now fail
        assertTrue(rig.bob1.processor.okSyncs > 0)
        rig.server.suspended = true
        rig.bob1.processor.syncCollecting() // the server refuses the fetch
        rig.bob1.outbox.flush()
        assertEquals("sending", rig.status(), "suspended: held however old it is")
        rig.server.suspended = false
        rig.bob1.outbox.flush()
        assertEquals("sending", rig.status(), "just lifted, no fetch has been answered since: still held")
        rig.bob1.processor.sync() // answered, and the mode message is not there
        rig.bob1.outbox.flush()
        assertEquals("failed", rig.status(), "now it is something the server said")
    }

    @Test
    fun aModeWaitingRowIsOnlyFailedByAFetchAnsweredAfterItWasQueued() = runTest {
        val rig = Rig("server_readable").start()
        rig.ana1.manager.create("acc-bob")
        rig.bob1.processor.sync(maxItems = 1) // the Welcome only
        rig.server.dropPending("acc-bob/bob1") // the mode message never comes
        rig.bob1.processor.sync() // a full answered fetch, before the row exists
        rig.bob1.outbox.enqueue(text("m-1"), "acc-ana")
        rig.bob1.nowMs = NOW + 30 * 3_600_000L
        rig.bob1.outbox.flush()
        assertEquals("sending", rig.status(), "the only answer came before it was queued")
        rig.bob1.processor.sync()
        rig.bob1.outbox.flush()
        assertEquals("failed", rig.status())
    }

    @Test
    fun forgetDropsTheRememberedSyncOfRowsThatLeftOutsideFlush() = runTest {
        val rig = modeWaitingRowAged(1)
        assertTrue(rig.bob1.outbox.remembers("m-1"))
        rig.bob1.outbox.forget(listOf("m-1"))
        assertFalse(rig.bob1.outbox.remembers("m-1"))
    }

    @Test
    fun aModeWaitingRowWithNoAnsweredFetchInThisProcessIsNotFailedByAge() = runTest {
        val rig = modeWaitingRowAged(30) // a phone that was off for more than a day and starts offline
        rig.bob1.outbox.flush()
        assertEquals("sending", rig.status(), "nothing has been asked of the server yet: still held")
        rig.bob1.processor.sync(maxItems = 0)
        rig.bob1.outbox.flush()
        assertEquals("sending", rig.status(), "a fetch that asked for nothing is not an answer")
    }

    @Test
    fun aModeWaitingRowOlderThan24HoursIsFailedOnceAFetchHasReadToTheEnd() = runTest {
        val rig = modeWaitingRowAged(30)
        rig.bob1.processor.sync()
        rig.bob1.outbox.flush()
        assertEquals("failed", rig.status())
    }

    @Test
    fun aModeWaitingRowUnder24HoursStaysAfterAFetchHasReadToTheEnd() = runTest {
        val rig = modeWaitingRowAged(23)
        rig.bob1.processor.sync()
        rig.bob1.outbox.flush()
        assertEquals("sending", rig.status())
    }

    @Test
    fun aModeWaitingRowQueuedInAnEarlierProcessCountsFromTheStartOfThisOne() = runTest {
        val rig = modeWaitingRowAged(30)
        rig.bob1.restart() // a new process: nothing remembered, the row is in the database
        rig.bob1.outbox.flush()
        assertEquals("sending", rig.status(), "no fetch answered in this process yet")
        rig.bob1.processor.sync()
        rig.bob1.outbox.flush()
        assertEquals("failed", rig.status())
    }

    @Test
    fun aRetriedModeWaitingRowNeedsAFreshAnsweredFetch() = runTest {
        val rig = modeWaitingRowAged(30)
        rig.bob1.processor.sync()
        rig.bob1.outbox.flush()
        assertEquals("failed", rig.status())
        assertTrue(rig.bob1.outbox.retry("m-1")) // a retried row is new: its age starts at the retry
        rig.bob1.nowMs += 30 * 3_600_000L
        rig.bob1.outbox.flush()
        assertEquals("sending", rig.status(), "the retry starts again: the earlier answer does not count")
        rig.bob1.processor.sync()
        rig.bob1.outbox.flush()
        assertEquals("failed", rig.status())
    }

    // Control messages

    @Test
    fun queuedControlMessageStaysBehindEarlierMessages() = runTest {
        val (rig, _) = joined()
        rig.ana1.outbox.enqueue(text("m-1"), "acc-bob")
        rig.ana1.outbox.enqueueControl("acc-bob") { id, at -> ContentEnvelope.Delete(id, at, "m-1") }
        rig.ana1.outbox.flush()
        val order = rig.server.messages.filter { it.sender == "acc-ana/ana1" }.takeLast(2)
        assertEquals(2, order.size)
        rig.bob1.processor.sync()
        assertTrue(rig.bob1.repo.message("m-1")!!.deleted)
        assertTrue(rig.ana1.repo.dueOutbox(Long.MAX_VALUE).isEmpty())
    }

    @Test
    fun controlMessageExpiresAfter24Hours() = runTest {
        val (rig, _) = joined()
        rig.ana1.outbox.enqueueControl("acc-bob") { id, at -> ContentEnvelope.Delete(id, at, "m-1") }
        // The age limit applies when an attempt answers with a retryable error: two such answers here.
        rig.server.failNextMessages = 2
        rig.ana1.outbox.flush()
        val before = rig.server.messages.size
        rig.ana1.nowMs = NOW + 24 * 3_600_000L + 1
        rig.ana1.outbox.flush()
        assertEquals(before, rig.server.messages.size, "an expired control message is not sent")
        assertTrue(rig.ana1.repo.dueOutbox(Long.MAX_VALUE).isEmpty(), "and leaves the queue")
    }

    @Test
    fun aRowRetriedOnceThenHeldThroughALongSuspensionIsStillSentAfterTheLift() = runTest {
        val (rig, _) = joined()
        rig.ana1.outbox.enqueue(text("m-1"), "acc-bob")
        rig.server.failNextMessages = 1
        rig.ana1.outbox.flush() // a retryable answer while offline
        rig.server.suspended = true
        rig.ana1.nowMs = NOW + 25 * 3_600_000L // suspended for more than a day, the process alive
        rig.ana1.outbox.flush()
        assertEquals("sending", rig.ana1.repo.message("m-1")?.status, "held, not failed by age")
        rig.server.suspended = false
        rig.ana1.outbox.flush()
        assertEquals(1, rig.posted("m-1").size, "sent after the lift")
        assertEquals("sent", rig.ana1.repo.message("m-1")?.status)
    }

    @Test
    fun aSuspendedAccountWhileTheConversationIsLookedUpHoldsTheRowWithoutAnAttempt() = runTest {
        val rig = Rig().start()
        rig.ana1.outbox.enqueue(text("m-1"), "acc-bob")
        rig.server.suspended = true
        repeat(Outbox.MAX_ATTEMPTS + 2) { rig.ana1.outbox.flush() }
        val held = rig.ana1.repo.dueOutbox(Long.MAX_VALUE).single { it.messageId == "m-1" }
        assertEquals(0, held.attempts)
        assertEquals("sending", rig.ana1.repo.message("m-1")?.status)
        rig.server.suspended = false
        rig.ana1.outbox.flush()
        assertEquals(1, rig.posted("m-1").size)
    }

    @Test
    fun anOldRowGetsItsFirstAttemptInThisProcessBeforeTheAgeLimitCanFailIt() = runTest {
        val (rig, _) = joined()
        rig.ana1.outbox.enqueue(text("m-1"), "acc-bob")
        // Found after a restart, a day old: nothing in this process has tried it, so the age check must not fail it unsent.
        rig.ana1.nowMs = NOW + 24 * 3_600_000L + 1
        rig.server.suspended = true
        rig.ana1.outbox.flush()
        assertEquals("sending", rig.ana1.repo.message("m-1")?.status, "a suspended answer is not a retryable error: still waiting")
        rig.ana1.outbox.flush()
        assertEquals("sending", rig.ana1.repo.message("m-1")?.status)
        rig.server.suspended = false
        rig.ana1.outbox.flush()
        assertEquals(1, rig.posted("m-1").size, "the first attempt in this process went out")
    }

    @Test
    fun corruptControlRowIsDroppedAndDoesNotBlockTheChat() = runTest {
        val (rig, _) = joined()
        rig.ana1.repo.enqueue(org.example.app.messaging.ports.OutboxRecord("bad", "acc-bob", byteArrayOf(1, 2, 3), 0, NOW))
        rig.ana1.outbox.enqueue(text("m-1"), "acc-bob")
        runCatching { rig.ana1.outbox.flush() }
        rig.ana1.outbox.flush()
        assertEquals(1, rig.posted("m-1").size)
        assertTrue(rig.ana1.repo.dueOutbox(Long.MAX_VALUE).isEmpty())
    }

    @Test
    fun sendControlSendsNowAndFailsLoudly() = runTest {
        val (rig, _) = joined()
        rig.ana1.outbox.sendControl("acc-bob") { id, at -> ContentEnvelope.Receipt(id, at, ReceiptKind.Read, listOf("x")) }
        rig.server.failNextMessages = 1
        assertFailsWith<OutboxError.Retryable> {
            rig.ana1.outbox.sendControl("acc-bob") { id, at -> ContentEnvelope.Receipt(id, at, ReceiptKind.Read, listOf("y")) }
        }
    }
}
