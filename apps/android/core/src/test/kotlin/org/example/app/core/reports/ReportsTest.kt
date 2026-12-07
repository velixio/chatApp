package org.example.app.core.reports

import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

class ReportsTest {
    private val dsnText = "https://testkey@reports.example.org/7"
    private val id = "0123456789abcdef0123456789abcdef"

    private fun crash(frames: List<ReportFrame> = emptyList(), now: Long = 1_700_000_045_123L) = ReportEvent.crash(
        id, now, "java.lang.IllegalStateException", frames, "0.5.0", "12", "15", "Pixel 8", debug = false,
    )

    // DSN

    @Test
    fun aGoodAddressParsesAndGivesTheEndpointAndHeader() {
        val dsn = assertNotNull(ReportDSN.parse(dsnText))
        assertEquals("https://reports.example.org/api/7/envelope/", dsn.endpoint)
        assertEquals("Sentry sentry_version=7, sentry_key=testkey, sentry_client=app-reporter/1", dsn.authHeader)
        assertEquals("reports.example.org:8443", ReportDSN.parse("https://k1@reports.example.org:8443/12")?.host)
    }

    @Test
    fun aBadAddressIsRefused() {
        val bad = listOf(
            "", "  ", "http://k@reports.example.org/7", "https://reports.example.org/7", "https://@reports.example.org/7",
            "https://k@reports.example.org/abc", "https://k@reports.example.org/", "https://k@reports.example.org",
            "https://k:secret@reports.example.org/7", "https://k@reports.example.org/7?x=1", "https://k@reports.example.org/7#f",
            "https://k@reports.example.org/7/extra", "https://k@/7", "https://k@host with space/7", "ftp://k@reports.example.org/7",
        )
        for (text in bad) assertNull(ReportDSN.parse(text), text)
        assertNull(ReportDSN.parse(null))
    }

    // Event and allow-list

    @Test
    fun timeIsRoundedDownToTheMinute() {
        assertEquals(1_700_000_040_000L, crash().timeMillis)
        assertEquals(0L, ReportEvent.roundToMinute(59_999L))
        assertEquals(60_000L, ReportEvent.roundToMinute(60_000L))
    }

    @Test
    fun aFileNameIsReducedToItsBaseName() {
        val f = ReportFrame.of("org.example.app.Foo", "bar", "/home/someone/secret project/Foo.kt", 12, true)
        assertEquals("Foo.kt", f.filename)
        assertEquals("Foo.kt", ReportFrame.of("m", "f", "C:\\Users\\someone\\Foo.kt", 1, false).filename)
        assertEquals("unknown", ReportFrame.of("m", "f", null, 1, false).filename)
    }

    @Test
    fun textFieldsAreCutToTheirAllowedCharacters() {
        val e = ReportEvent.crash(id, 0, "Bad Type: user@example.org", emptyList(), "1.0 beta", "7;", "14\n", "Pixel <8> /x", debug = true)
        assertEquals("BadTypeuserexample.org", e.exceptionType)
        assertEquals("1.0beta", e.appVersion)
        assertEquals("7", e.build)
        assertEquals("14", e.osVersion)
        assertEquals("Pixel 8 x", e.deviceModel)
        assertEquals("0".repeat(32), ReportEvent.crash("not an id", 0, "X", emptyList(), "1", "1", "1", "m", false).eventId)
    }

    @Test
    fun anUnknownErrorCodeIsSentAsOther() {
        assertEquals("other", ReportEvent.error(id, 0, "free text: alice said hi", "1", "1", "1", "m", false).code)
        assertEquals("mls_engine_unavailable", ReportEvent.error(id, 0, ReportCode.MLS_ENGINE_UNAVAILABLE, "1", "1", "1", "m", false).code)
        assertEquals("send_rejected:no_peer_device", ReportCode.sendRejected("no_peer_device"))
        assertEquals("send_rejected:other", ReportCode.sendRejected("alice@example.org"))
        assertEquals("send_rejected:other", ReportCode.sendRejected(null))
        assertTrue(ReportCode.ALL.all { ReportCode.isKnown(it) })
    }

    @Test
    fun framesAreCappedKeepingTheNewest() {
        val frames = (1..150).map { ReportFrame.of("m", "f$it", "F.kt", it, true) }
        val e = crash(frames)
        assertEquals(ReportEvent.MAX_FRAMES, e.frames.size)
        assertEquals("f150", e.frames.last().function)
        assertEquals(64, ReportEvent.MAX_FRAMES)
    }

    // Envelope

    @Test
    fun theEnvelopeHasThreeLinesAndTheLengthMatchesTheEventLine() {
        val frames = listOf(ReportFrame.of("org.example.app.A", "run", "/x/y/A.kt", 3, true), ReportFrame.of("android.os.B", "go", "B.java", 9, false))
        val text = ReportEnvelope.encode(crash(frames), 1_700_000_099_999L)
        val lines = text.split("\n")
        assertEquals(3, lines.size)
        val header = Json.parseToJsonElement(lines[0]).jsonObject
        assertEquals(setOf("event_id", "sent_at"), header.keys)
        assertEquals(id, header["event_id"]!!.jsonPrimitive.content)
        assertEquals("2023-11-14T22:14:00Z", header["sent_at"]!!.jsonPrimitive.content)
        val item = Json.parseToJsonElement(lines[1]).jsonObject
        assertEquals(setOf("type", "length"), item.keys)
        assertEquals("event", item["type"]!!.jsonPrimitive.content)
        assertEquals(lines[2].toByteArray(Charsets.UTF_8).size, item["length"]!!.jsonPrimitive.int)
    }

    @Test
    fun theEventLineHoldsOnlyAllowListedKeys() {
        val frames = listOf(ReportFrame.of("org.example.app.A", "run", "/home/me/A.kt", 3, true))
        val event = Json.parseToJsonElement(ReportEnvelope.encode(crash(frames), 0).split("\n")[2]).jsonObject
        assertEquals(ReportEnvelope.EVENT_KEYS, event.keys)
        assertEquals("java", event["platform"]!!.jsonPrimitive.content)
        assertEquals("fatal", event["level"]!!.jsonPrimitive.content)
        assertEquals("app@0.5.0+12", event["release"]!!.jsonPrimitive.content)
        assertEquals("release", event["environment"]!!.jsonPrimitive.content)
        assertEquals("2023-11-14T22:14:00Z", event["timestamp"]!!.jsonPrimitive.content)
        val tags = event["tags"]!!.jsonObject
        assertEquals(setOf("app.platform", "report.kind", "report.code"), tags.keys)
        assertEquals("android", tags["app.platform"]!!.jsonPrimitive.content)
        assertEquals("crash", tags["report.kind"]!!.jsonPrimitive.content)
        val contexts = event["contexts"]!!.jsonObject
        assertEquals(setOf("os", "device"), contexts.keys)
        assertEquals(setOf("name", "version"), contexts["os"]!!.jsonObject.keys)
        assertEquals(setOf("model"), contexts["device"]!!.jsonObject.keys)
        val value = event["exception"]!!.jsonObject["values"]!!.jsonArray.single().jsonObject
        assertEquals(setOf("type", "value", "stacktrace"), value.keys)
        assertEquals("java.lang.IllegalStateException", value["type"]!!.jsonPrimitive.content)
        val frame = (value["stacktrace"]!!.jsonObject["frames"] as JsonArray).single() as JsonObject
        assertEquals(setOf("module", "function", "filename", "lineno", "in_app"), frame.keys)
        assertEquals("A.kt", frame["filename"]!!.jsonPrimitive.content)
        assertFalse("/home" in ReportEnvelope.encode(crash(frames), 0))
    }

    @Test
    fun anErrorReportHasTheCodeAndNoFrames() {
        val e = ReportEvent.error(id, 1_700_000_000_000L, "send_rejected:no_peer_device", "0.5.0", "12", "15", "Pixel 8", debug = true)
        val event = Json.parseToJsonElement(ReportEnvelope.encode(e, 0).split("\n")[2]).jsonObject
        assertEquals("error", event["level"]!!.jsonPrimitive.content)
        assertEquals("debug", event["environment"]!!.jsonPrimitive.content)
        assertEquals("error", event["tags"]!!.jsonObject["report.kind"]!!.jsonPrimitive.content)
        assertEquals("send_rejected:no_peer_device", event["tags"]!!.jsonObject["report.code"]!!.jsonPrimitive.content)
        val value = event["exception"]!!.jsonObject["values"]!!.jsonArray.single().jsonObject
        assertEquals("send_rejected:no_peer_device", value["value"]!!.jsonPrimitive.content)
        assertNull(value["stacktrace"])
        assertEquals("send_rejected:no_peer_device", value["type"]!!.jsonPrimitive.content)
    }

    @Test
    fun aFrameWithoutALineNumberHasNoLineno() {
        val frames = listOf(ReportFrame.of("m", "f", "A.kt", -1, true))
        val value = Json.parseToJsonElement(ReportEnvelope.encode(crash(frames), 0).split("\n")[2]).jsonObject["exception"]!!
            .jsonObject["values"]!!.jsonArray.single().jsonObject
        val frame = value["stacktrace"]!!.jsonObject["frames"]!!.jsonArray.single().jsonObject
        assertFalse("lineno" in frame.keys)
    }

    @Test
    fun errorsAreLimitedPerLaunch() {
        val limit = ReportRateLimit()
        val codes = listOf("a", "a", "b", "c", "d", "e", "f")
        assertEquals(listOf(true, false, true, true, true, true, false), codes.map { limit.allow(it) })
    }

    @Test
    fun sendRejectedCodesAreTheSharedList() {
        assertEquals("send_rejected:stale_epoch", ReportCode.sendRejected("stale_epoch"))
        assertEquals("send_rejected:forbidden", ReportCode.sendRejected("forbidden"))
        assertEquals("send_rejected:other", ReportCode.sendRejected("nope"))
    }

    // Queue

    private fun queue(): Pair<ReportQueue, File> {
        val dir = kotlin.io.path.createTempDirectory("reports").toFile().resolve("q")
        return ReportQueue(dir) to dir
    }

    private fun idOf(n: Int) = "%032x".format(n)

    @Test
    fun theQueueKeepsAtMostTwentyReportsDroppingTheOldest() {
        val (q, _) = queue()
        val t0 = 1_700_000_040_000L
        for (n in 1..25) assertTrue(q.add(idOf(n), t0 + n * 60_000L, "x"))
        val entries = q.entries()
        assertEquals(ReportQueue.MAX_REPORTS, entries.size)
        assertTrue(entries.first().file.name.contains(idOf(6)))
    }

    @Test
    fun aReportOverSixtyFourKilobytesIsNotStored() {
        val (q, _) = queue()
        assertTrue(q.add(idOf(1), 0, "a".repeat(ReportQueue.MAX_BYTES)))
        assertFalse(q.add(idOf(2), 0, "a".repeat(ReportQueue.MAX_BYTES + 1)))
        assertEquals(1, q.entries().size)
    }

    @Test
    fun aReportOlderThanSevenDaysIsDeleted() {
        val (q, _) = queue()
        val t0 = 1_700_000_040_000L
        q.add(idOf(1), t0, "old")
        q.add(idOf(2), t0 + ReportQueue.MAX_AGE_MS, "fresh")
        assertEquals(2, q.entries().size)
        q.prune(t0 + ReportQueue.MAX_AGE_MS + 61_000L)
        assertEquals(1, q.entries().size)
        q.prune(t0 + 2 * ReportQueue.MAX_AGE_MS + 61_000L)
        assertEquals(0, q.entries().size)
    }

    @Test
    fun aReportGetsOneAttemptAndOneRetry() {
        val (q, _) = queue()
        q.add(idOf(1), 1_700_000_000_000L, "body")
        q.failed(q.entries().single())
        assertEquals(1, q.entries().single().attempts)
        assertEquals("body", q.read(q.entries().single()))
        q.failed(q.entries().single())
        assertEquals(0, q.entries().size)
    }

    @Test
    fun removeAndClearDeleteReports() {
        val (q, dir) = queue()
        q.add(idOf(1), 0, "a")
        q.add(idOf(2), 0, "b")
        q.remove(q.entries().first())
        assertEquals(1, q.entries().size)
        q.clear()
        assertEquals(0, dir.listFiles().orEmpty().size)
    }

    @Test
    fun aBadEventIdIsNotQueued() {
        val (q, _) = queue()
        assertFalse(q.add("../../etc", 0, "a"))
    }
}
