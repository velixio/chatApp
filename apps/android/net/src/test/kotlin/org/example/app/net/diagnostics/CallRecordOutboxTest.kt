package org.example.app.net.diagnostics

import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import org.example.app.contracts.ServerException
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

class CallRecordOutboxTest {
    private class MemoryStore(var text: String? = null) : CallRecordStore {
        override fun read() = text
        override fun write(text: String) { this.text = text }
    }

    private fun rec(n: Int): JsonObject = buildJsonObject { put("n", n) }
    private fun ids(o: CallRecordOutbox) = o.pending().map { it["n"]!!.jsonPrimitive.int }

    private val sent = mutableListOf<Int>()
    private val dropped = mutableListOf<Int>()

    private suspend fun uploadOk(r: JsonObject) { sent += r["n"]!!.jsonPrimitive.int }
    private fun failWith(e: Exception): suspend (JsonObject) -> Unit = { throw e }

    @Test
    fun aSentRecordIsNotKept() = runBlocking {
        val o = CallRecordOutbox(MemoryStore())
        o.submit(rec(1), ::uploadOk) { dropped += it }
        assertEquals(listOf(1), sent)
        assertTrue(o.pending().isEmpty())
    }

    @Test
    fun aFailedUploadKeepsTheRecordAndTheNextFlushSendsItInOrder() = runBlocking {
        val store = MemoryStore()
        val o = CallRecordOutbox(store)
        o.submit(rec(1), failWith(ServerException(0, "network", null, null))) { dropped += it }
        o.submit(rec(2), failWith(ServerException(503, "unavailable", null, null))) { dropped += it }
        assertEquals(listOf(1, 2), ids(o))
        // a new process reads the same file
        val again = CallRecordOutbox(store)
        assertEquals(listOf(1, 2), ids(again))
        again.flush(::uploadOk) { dropped += it }
        assertEquals(listOf(1, 2), sent)
        assertTrue(again.pending().isEmpty())
        assertTrue(dropped.isEmpty())
    }

    @Test
    fun badRequestDropsTheRecordAndReportsTheStatus() = runBlocking {
        val o = CallRecordOutbox(MemoryStore())
        o.submit(rec(1), failWith(ServerException(400, "bad_request", null, null))) { dropped += it }
        assertEquals(listOf(400), dropped)
        assertTrue(o.pending().isEmpty())
    }

    @Test
    fun aBadRecordDoesNotBlockTheOnesAfterIt() = runBlocking {
        val o = CallRecordOutbox(MemoryStore())
        o.add(rec(1))
        o.add(rec(2))
        o.flush({ r -> if (r["n"]!!.jsonPrimitive.int == 1) throw ServerException(400, "bad_request", null, null) else uploadOk(r) }) { dropped += it }
        assertEquals(listOf(2), sent)
        assertEquals(listOf(400), dropped)
    }

    @Test
    fun rateLimitAndSessionErrorsKeepTheRecords() = runBlocking {
        val o = CallRecordOutbox(MemoryStore())
        o.submit(rec(1), failWith(ServerException(429, "rate_limited", 30, null))) { dropped += it }
        o.submit(rec(2), failWith(ServerException(401, "unauthorized", null, null))) { dropped += it }
        assertEquals(listOf(1, 2), ids(o))
        assertTrue(dropped.isEmpty())
    }

    @Test
    fun otherClientErrorsDropTheRecordButRetryableOnesKeepIt() = runBlocking {
        for (status in listOf(400, 403, 404, 413, 422)) assertTrue(CallRecordOutbox.refused(status), "$status")
        for (status in listOf(401, 408, 429, 0, 500, 503)) assertTrue(!CallRecordOutbox.refused(status), "$status")
        val o = CallRecordOutbox(MemoryStore())
        o.submit(rec(1), failWith(ServerException(403, "forbidden", null, null))) { dropped += it }
        assertEquals(listOf(403), dropped)
        assertTrue(o.pending().isEmpty())
    }

    @Test
    fun clearEmptiesTheQueueAndTheFile() {
        val store = MemoryStore()
        val o = CallRecordOutbox(store)
        o.add(rec(1))
        o.clear()
        assertTrue(o.pending().isEmpty())
        assertTrue(CallRecordOutbox(store).pending().isEmpty())
    }

    @Test
    fun anUnexpectedErrorKeepsTheRecords() = runBlocking {
        val o = CallRecordOutbox(MemoryStore())
        o.submit(rec(1), failWith(java.io.IOException("x"))) { dropped += it }
        assertEquals(listOf(1), ids(o))
    }

    @Test
    fun aFailureStopsTheFlushSoTheRestWaitForTheNextTry() = runBlocking {
        val o = CallRecordOutbox(MemoryStore())
        o.add(rec(1))
        o.add(rec(2))
        var calls = 0
        o.flush({ calls++; throw ServerException(0, "network", null, null) }) { dropped += it }
        assertEquals(1, calls)
        assertEquals(listOf(1, 2), ids(o))
    }

    @Test
    fun atMostTwentyRecordsAreKeptOldestDroppedFirst() = runBlocking {
        val o = CallRecordOutbox(MemoryStore())
        for (i in 1..25) o.add(rec(i))
        assertEquals((6..25).toList(), ids(o))
    }

    @Test
    fun aDamagedFileIsIgnored() = runBlocking {
        val o = CallRecordOutbox(MemoryStore("not json"))
        assertTrue(o.pending().isEmpty())
        o.add(rec(1))
        assertEquals(listOf(1), ids(o))
    }
}
