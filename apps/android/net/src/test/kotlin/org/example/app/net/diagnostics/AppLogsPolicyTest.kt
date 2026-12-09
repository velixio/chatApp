package org.example.app.net.diagnostics

import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class AppLogsPolicyTest {
    private var now = 1_700_000_000_000L
    private val base = 1_700_000_000L

    private fun raw(sec: Long, ms: Int = 0, letter: Char = 'I', tag: String = "Yapp.socket", msg: String = "hello") =
        "$sec.${ms.toString().padStart(3, '0')}  10123 $letter/$tag( 10123: 4567): $msg"

    @Test
    fun parsesEpochUidLine() {
        val l = assertNotNull(LogcatParser.parse("1700000000.123  I/CallEngine( 10123: 4567): ice connected"))
        assertEquals(1_700_000_000_123L, l.atMs)
        assertEquals("info", l.level)
        assertEquals("CallEngine", l.cat)
        assertEquals("ice connected", l.msg)
    }

    @Test
    fun parsesPaddedTagAndPlainPid() {
        val l = assertNotNull(LogcatParser.parse("1700000000.5 W/libwebrtc  (  4567): jitter"))
        assertEquals(1_700_000_000_500L, l.atMs)
        assertEquals("libwebrtc", l.cat)
        assertEquals("notice", l.level)
    }

    @Test
    fun keepsOnlyOurOwnTagsAndCrashLines() {
        val p = AppLogsPolicy(clock = { now })
        val added = p.collect(
            listOf(
                raw(base + 1, tag = "Yapp.socket", msg = "socket.connect ok ms=5"),
                raw(base + 2, tag = "Calls", msg = "ice"),
                raw(base + 3, tag = "rtc_event_log", msg = "10.0.0.1"),
                raw(base + 4, tag = "org.webrtc.Logging", msg = "10.0.0.2"),
                raw(base + 5, tag = "FirebaseMessaging", msg = "token"),
                raw(base + 6, letter = 'E', tag = "AndroidRuntime", msg = "FATAL EXCEPTION: main"),
            ),
        )
        assertEquals(3, added)
        assertEquals(listOf("Yapp.socket", "Calls", "AndroidRuntime"), p.pending().map { it.cat })
    }

    @Test
    fun levelMapping() {
        val expected = mapOf('V' to "debug", 'D' to "debug", 'I' to "info", 'W' to "notice", 'E' to "error", 'F' to "fault", 'A' to "fault")
        expected.forEach { (c, w) -> assertEquals(w, LogcatParser.level(c), "$c") }
        assertNull(LogcatParser.level('X'))
    }

    @Test
    fun skipsHeadersAndContinuations() {
        assertNull(LogcatParser.parse("--------- beginning of main"))
        assertNull(LogcatParser.parse("    at org.example.Foo.bar(Foo.kt:1)"))
        assertNull(LogcatParser.parse(""))
    }

    @Test
    fun cutsMessageAt2000() {
        val l = assertNotNull(LogcatParser.parse(raw(base, msg = "x".repeat(2500))))
        assertEquals(2000, l.msg.length)
    }

    @Test
    fun keepsOnlyNewerThanWatermark() {
        val p = AppLogsPolicy(clock = { now }, lastUploadedMs = base * 1000 + 100)
        assertEquals(1, p.collect(listOf(raw(base, 100), raw(base, 101))))
        assertEquals(0, p.collect(listOf(raw(base, 101))))
        assertEquals(base * 1000 + 101, p.watermarkMs())
    }

    @Test
    fun capDropsOldest() {
        val p = AppLogsPolicy(clock = { now }, cap = 3)
        p.collect((1..5).map { raw(base + it, msg = "m$it") })
        assertEquals(listOf("m3", "m4", "m5"), p.pending().map { it.msg })
    }

    @Test
    fun defaultCapIs20000() {
        val p = AppLogsPolicy(clock = { now })
        p.collect((1..20_005).map { raw(base + it, msg = "m$it") })
        assertEquals(20_000, p.pending().size)
        assertEquals("m6", p.pending().first().msg)
    }

    @Test
    fun batchesOf2000AndUploadedRemoves() {
        val p = AppLogsPolicy(clock = { now })
        p.collect((1..2_500).map { raw(base + it) })
        val b = p.nextBatch()
        assertEquals(2000, b.size)
        p.uploaded(b)
        assertEquals(500, p.pending().size)
        assertEquals((base + 2000) * 1000, p.lastUploadedMs)
    }

    @Test
    fun schedule() {
        val p = AppLogsPolicy(clock = { now })
        assertFalse(p.uploadDue(AppLogsPolicy.Trigger.Background), "empty queue")
        p.collect(listOf(raw(base + 1)))
        assertTrue(p.uploadDue(AppLogsPolicy.Trigger.Foreground))
        p.uploaded(p.nextBatch())
        p.collect(listOf(raw(base + 2)))
        now += 119_000
        assertFalse(p.uploadDue(AppLogsPolicy.Trigger.Foreground), "under 2 minutes")
        assertTrue(p.uploadDue(AppLogsPolicy.Trigger.Background))
        assertTrue(p.uploadDue(AppLogsPolicy.Trigger.CallEnd))
        now += 1_000
        assertTrue(p.uploadDue(AppLogsPolicy.Trigger.Foreground))
    }

    @Test
    fun failureBacksOffOneMinute() {
        val p = AppLogsPolicy(clock = { now })
        p.collect(listOf(raw(base + 1)))
        p.uploadFailed()
        now += 59_999
        assertFalse(p.uploadDue(AppLogsPolicy.Trigger.Background))
        now += 1
        assertTrue(p.uploadDue(AppLogsPolicy.Trigger.Background))
        assertEquals(1, p.pending().size)
        assertEquals(0L, p.lastUploadedMs)
    }

    @Test
    fun bodyShape() {
        val p = AppLogsPolicy(clock = { now })
        p.collect(listOf(raw(base, 7, 'E', "Yapp.socket", "boom")))
        val body = p.body(DeviceInfo("m", "o", "0.4.9", "49"), p.nextBatch())
        assertEquals("android", body["platform"]!!.jsonPrimitive.content)
        assertEquals("0.4.9", body["appVersion"]!!.jsonPrimitive.content)
        assertEquals("49", body["appBuild"]!!.jsonPrimitive.content)
        val line = body["lines"]!!.jsonArray.single().jsonObject
        assertEquals("2023-11-14T22:13:20.007Z", line["at"]!!.jsonPrimitive.content)
        assertEquals("error", line["level"]!!.jsonPrimitive.content)
        assertEquals("Yapp.socket", line["cat"]!!.jsonPrimitive.content)
        assertEquals("boom", line["msg"]!!.jsonPrimitive.content)
    }

    @Test
    fun bodyFollowsServerLimits() {
        val p = AppLogsPolicy(clock = { now })
        val odd = listOf(LogLine(base, "info", "", "a\u0000b"), LogLine(base, "info", "x".repeat(300), "m"))
        val lines = p.body(DeviceInfo("m", "o", "0.4.9", "49"), odd)["lines"]!!.jsonArray
        assertEquals("unknown", lines[0].jsonObject["cat"]!!.jsonPrimitive.content)
        assertEquals("ab", lines[0].jsonObject["msg"]!!.jsonPrimitive.content)
        assertEquals(200, lines[1].jsonObject["cat"]!!.jsonPrimitive.content.length)
    }

    @Test
    fun noisyQueueIsSplitToFitTheBodyLimit() {
        val p = AppLogsPolicy(clock = { now })
        p.enqueue((1..2_000).map { LogLine(base + it, "info", "Yapp.call", "v".repeat(2000)) })
        val b = p.nextBatch()
        assertTrue(b.size in 1 until 2000)
        assertTrue(p.body(DeviceInfo("m", "o", "0.4.9", "49"), b).toString().length <= AppLogsPolicy.MAX_BODY_BYTES)
    }
}
