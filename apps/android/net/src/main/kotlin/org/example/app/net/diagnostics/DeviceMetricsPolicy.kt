package org.example.app.net.diagnostics

import java.time.Instant
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

enum class MetricEvent(val wire: String) {
    Tick("tick"), Foreground("foreground"), Background("background"), CallStart("call_start"), CallEnd("call_end"), Thermal("thermal"),
}

enum class MetricActivity(val wire: String) { Idle("idle"), Chat("chat"), CallAudio("call_audio"), CallVideo("call_video") }

/** Raw platform values, as Android reports them; [DeviceMetricsPolicy.record] converts them to the wire units. */
class PlatformReading(
    /** `PowerManager.currentThermalStatus` (0-6). */
    val thermalStatus: Int,
    /** `BATTERY_PROPERTY_CAPACITY`; `Int.MIN_VALUE` or anything outside 0-100 means unknown. */
    val batteryPct: Int,
    val charging: Boolean?,
    val lowPower: Boolean,
    /** `EXTRA_TEMPERATURE`, tenths of a degree Celsius; null when absent. */
    val batteryTempTenthsC: Int?,
    /** `Process.getElapsedCpuTime()` in ms, a running total. */
    val cpuTotalMs: Long,
    /** `Debug.getPss()` in KiB. */
    val pssKb: Long,
)

class MetricSample(
    val at: Instant,
    val event: MetricEvent,
    val activity: MetricActivity,
    val thermal: Int,
    val batteryPct: Int?,
    val charging: Boolean?,
    val lowPower: Boolean,
    val batteryTempC: Double?,
    val cpuMs: Long,
    val memMb: Int,
)

class DeviceInfo(val model: String, val os: String, val appVersion: String, val appBuild: String)

/**
 * The decisions of device health metrics: what a sample holds, the queue (cap 2,000, oldest dropped), when to upload
 * (on background; in the foreground at most hourly; no retry within 5 minutes of a failure), batches of 200, and the
 * JSON body. No Android types: the platform code only reads values and calls this.
 */
class DeviceMetricsPolicy(
    private val clock: () -> Long = System::currentTimeMillis,
    private val cap: Int = CAP,
    private val batchSize: Int = BATCH,
) {
    private val queue = ArrayDeque<MetricSample>()
    private var lastCpuMs: Long? = null
    private var lastUploadMs: Long? = null
    private var lastFailureMs: Long? = null

    @Synchronized
    fun record(event: MetricEvent, activity: MetricActivity, r: PlatformReading) {
        val cpu = lastCpuMs?.let { (r.cpuTotalMs - it).coerceAtLeast(0) } ?: 0L
        lastCpuMs = r.cpuTotalMs
        queue.addLast(
            MetricSample(
                at = Instant.ofEpochMilli(clock()),
                event = event,
                activity = activity,
                thermal = thermal(r.thermalStatus),
                batteryPct = r.batteryPct.takeIf { it in 0..100 },
                charging = r.charging,
                lowPower = r.lowPower,
                batteryTempC = r.batteryTempTenthsC?.let { it / 10.0 },
                cpuMs = cpu,
                memMb = (r.pssKb / 1024).toInt(),
            ),
        )
        while (queue.size > cap) queue.removeFirst()
    }

    @Synchronized
    fun pending(): List<MetricSample> = queue.toList()

    /** The next batch to send (the oldest [batchSize]); it stays queued until [uploaded]. */
    @Synchronized
    fun nextBatch(): List<MetricSample> = queue.take(batchSize)

    @Synchronized
    fun uploaded(count: Int) {
        repeat(count.coerceAtMost(queue.size)) { queue.removeFirst() }
        lastUploadMs = clock()
        lastFailureMs = null
    }

    @Synchronized
    fun uploadFailed() {
        lastFailureMs = clock()
    }

    /** True when something is queued, the last failure is 5 minutes old, and (in the foreground) the last upload is an hour old. */
    @Synchronized
    fun uploadDue(background: Boolean): Boolean {
        if (queue.isEmpty()) return false
        val now = clock()
        if (lastFailureMs?.let { now - it < RETRY_MS } == true) return false
        if (!background && lastUploadMs?.let { now - it < FOREGROUND_UPLOAD_MS } == true) return false
        return true
    }

    fun body(info: DeviceInfo, samples: List<MetricSample>): JsonObject = buildJsonObject {
        put("platform", "android")
        put("model", info.model)
        put("os", info.os)
        put("appVersion", info.appVersion)
        put("appBuild", info.appBuild)
        put("samples", JsonArray(samples.map(::sampleJson)))
        put("metrickit", buildJsonArray { })
    }

    private fun sampleJson(s: MetricSample): JsonObject = buildJsonObject {
        put("at", s.at.toString())
        put("event", s.event.wire)
        put("activity", s.activity.wire)
        put("thermal", s.thermal)
        put("battery_pct", s.batteryPct?.let(::JsonPrimitive) ?: JsonNull)
        put("charging", s.charging?.let(::JsonPrimitive) ?: JsonNull)
        put("low_power", s.lowPower)
        put("battery_temp_c", s.batteryTempC?.let(::JsonPrimitive) ?: JsonNull)
        put("cpu_ms", s.cpuMs)
        put("mem_mb", s.memMb)
    }

    companion object {
        const val CAP = 2000
        const val BATCH = 200
        const val TICK_MS = 5 * 60_000L
        const val RETRY_MS = 5 * 60_000L
        const val FOREGROUND_UPLOAD_MS = 60 * 60_000L

        /** `PowerManager.THERMAL_STATUS_*`: 0-1 to 0, 2-3 to 1, 4 to 2, 5-6 to 3 (below 0 is 0, above 6 is 3). */
        fun thermal(status: Int): Int = when {
            status <= 1 -> 0
            status <= 3 -> 1
            status == 4 -> 2
            else -> 3
        }
    }
}
