package org.example.app.net.diagnostics

import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.double
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class DeviceMetricsPolicyTest {
    private val start = 1_700_000_000_000L
    private var now = start
    private val policy = DeviceMetricsPolicy(clock = { now })

    private fun reading(cpu: Long = 1000, thermal: Int = 0, pct: Int = 80, temp: Int? = 291, charging: Boolean? = false) =
        PlatformReading(thermal, pct, charging, lowPower = false, batteryTempTenthsC = temp, cpuTotalMs = cpu, pssKb = 204_800)

    @Test
    fun thermalMapping() {
        val expected = mapOf(0 to 0, 1 to 0, 2 to 1, 3 to 1, 4 to 2, 5 to 3, 6 to 3)
        expected.forEach { (status, wire) -> assertEquals(wire, DeviceMetricsPolicy.thermal(status), "status $status") }
        assertEquals(0, DeviceMetricsPolicy.thermal(-1))
        assertEquals(3, DeviceMetricsPolicy.thermal(9))
    }

    @Test
    fun sampleFieldsAndUnits() {
        policy.record(MetricEvent.Tick, MetricActivity.Idle, reading(cpu = 1000, temp = 291))
        val s = policy.pending().single()
        assertEquals(0L, s.cpuMs) // first sample has no previous
        assertEquals(200, s.memMb)
        assertEquals(29.1, s.batteryTempC!!, 1e-9)
        assertEquals(80, s.batteryPct)
        assertEquals(false, s.charging)
        assertEquals(Instant.ofEpochMilli(start), s.at)
    }

    @Test
    fun cpuIsDeltaSincePreviousSample() {
        policy.record(MetricEvent.Tick, MetricActivity.Idle, reading(cpu = 1000))
        policy.record(MetricEvent.Tick, MetricActivity.Idle, reading(cpu = 1700))
        policy.record(MetricEvent.Tick, MetricActivity.Idle, reading(cpu = 1600)) // counter went back: never negative
        assertEquals(listOf(0L, 700L, 0L), policy.pending().map { it.cpuMs })
    }

    @Test
    fun unavailableBatteryReadingsAreNull() {
        policy.record(MetricEvent.Tick, MetricActivity.Idle, reading(pct = Int.MIN_VALUE, temp = null, charging = null))
        val s = policy.pending().single()
        assertNull(s.batteryPct)
        assertNull(s.batteryTempC)
        assertNull(s.charging)
        policy.record(MetricEvent.Tick, MetricActivity.Idle, reading(pct = 150))
        assertNull(policy.pending().last().batteryPct)
    }

    @Test
    fun queueCapDropsOldest() {
        repeat(2005) {
            policy.record(MetricEvent.Tick, MetricActivity.Idle, reading())
            now += 1000
        }
        val p = policy.pending()
        assertEquals(2000, p.size)
        assertEquals(Instant.ofEpochMilli(start + 5000), p.first().at)
    }

    @Test
    fun batchesOf200AndRemoveOnSuccess() {
        repeat(450) { policy.record(MetricEvent.Tick, MetricActivity.Idle, reading()) }
        assertEquals(200, policy.nextBatch().size)
        policy.uploaded(200)
        assertEquals(250, policy.pending().size)
        policy.uploaded(200)
        assertEquals(50, policy.nextBatch().size)
    }

    @Test
    fun foregroundUploadAtMostHourly() {
        policy.record(MetricEvent.Foreground, MetricActivity.Idle, reading())
        assertTrue(policy.uploadDue(background = false)) // never uploaded
        policy.uploaded(1)
        policy.record(MetricEvent.Tick, MetricActivity.Idle, reading())
        now += 59 * 60_000L
        assertFalse(policy.uploadDue(background = false))
        now += 60_000L
        assertTrue(policy.uploadDue(background = false))
    }

    @Test
    fun backgroundUploadsRegardlessOfHourButNotWhenEmpty() {
        assertFalse(policy.uploadDue(background = true))
        policy.record(MetricEvent.Foreground, MetricActivity.Idle, reading())
        policy.uploaded(1)
        policy.record(MetricEvent.Background, MetricActivity.Idle, reading())
        now += 1000
        assertTrue(policy.uploadDue(background = true))
    }

    @Test
    fun failureKeepsQueueAndWaitsFiveMinutes() {
        policy.record(MetricEvent.Background, MetricActivity.Idle, reading())
        policy.uploadFailed()
        assertEquals(1, policy.pending().size)
        now += 4 * 60_000L
        assertFalse(policy.uploadDue(background = true))
        assertFalse(policy.uploadDue(background = false))
        now += 60_000L
        assertTrue(policy.uploadDue(background = true))
    }

    @Test
    fun tickIntervalIsFiveMinutes() {
        assertEquals(5 * 60_000L, DeviceMetricsPolicy.TICK_MS)
    }

    @Test
    fun eventAndActivityNames() {
        assertEquals(
            listOf("tick", "foreground", "background", "call_start", "call_end", "thermal"),
            MetricEvent.entries.map { it.wire },
        )
        assertEquals(listOf("idle", "chat", "call_audio", "call_video"), MetricActivity.entries.map { it.wire })
    }

    @Test
    fun bodyShape() {
        policy.record(MetricEvent.CallStart, MetricActivity.CallVideo, reading(thermal = 4, temp = 305))
        policy.record(MetricEvent.Tick, MetricActivity.Idle, reading(pct = Int.MIN_VALUE, temp = null, charging = null))
        val body: JsonObject = policy.body(DeviceInfo("pixel 8", "16", "0.5.0", "42"), policy.nextBatch())
        assertEquals("android", body["platform"]!!.jsonPrimitive.content)
        assertEquals("pixel 8", body["model"]!!.jsonPrimitive.content)
        assertEquals("16", body["os"]!!.jsonPrimitive.content)
        assertEquals("0.5.0", body["appVersion"]!!.jsonPrimitive.content)
        assertEquals("42", body["appBuild"]!!.jsonPrimitive.content)
        assertEquals(0, body["metrickit"]!!.jsonArray.size)
        val s = body["samples"]!!.jsonArray
        val a = s[0].jsonObject
        assertEquals("call_start", a["event"]!!.jsonPrimitive.content)
        assertEquals("call_video", a["activity"]!!.jsonPrimitive.content)
        assertEquals(2, a["thermal"]!!.jsonPrimitive.int)
        assertEquals(30.5, a["battery_temp_c"]!!.jsonPrimitive.double, 1e-9)
        assertEquals(false, a["charging"]!!.jsonPrimitive.boolean)
        assertEquals(false, a["low_power"]!!.jsonPrimitive.boolean)
        assertEquals(0L, a["cpu_ms"]!!.jsonPrimitive.long)
        assertEquals(200, a["mem_mb"]!!.jsonPrimitive.int)
        assertTrue(a["at"]!!.jsonPrimitive.content.matches(Regex("""\d{4}-\d\d-\d\dT.*Z""")))
        val b = s[1].jsonObject
        assertEquals(JsonNull, b["battery_pct"])
        assertEquals(JsonNull, b["charging"])
        assertEquals(JsonNull, b["battery_temp_c"])
        assertEquals(
            setOf("at", "event", "activity", "thermal", "battery_pct", "charging", "low_power", "battery_temp_c", "cpu_ms", "mem_mb"),
            b.keys,
        )
    }
}
