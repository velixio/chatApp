package org.example.app.net.diagnostics

import java.time.Instant
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/** One app log line as sent: `{"at","level","cat","msg"}` (spec 2026-12-08-app-logs-upload). */
class LogLine(val atMs: Long, val level: String, val cat: String, val msg: String)

/** Parses `logcat -d -v epoch,uid` lines. No Android types. */
object LogcatParser {
    // "1700000000.123  I/Tag( 10123: 4567): message" (the uid part is optional; the tag may be padded).
    private val line = Regex("""^\s*(\d+)\.(\d{1,3})\s+(?:\d+\s+)?([VDIWEFA])/(.*?)\(\s*(?:\d+\s*:\s*)?\d+\):\s?(.*)$""")

    const val MAX_MSG = 2000

    fun level(letter: Char): String? = when (letter) {
        'V', 'D' -> "debug"
        'I' -> "info"
        'W' -> "notice"
        'E' -> "error"
        'F', 'A' -> "fault"
        else -> null
    }

    /** Null for headers ("--------- beginning of main"), continuation lines and anything else that does not match. */
    fun parse(text: String): LogLine? {
        val m = line.matchEntire(text) ?: return null
        val level = level(m.groupValues[3].single()) ?: return null
        val ms = m.groupValues[1].toLongOrNull()?.let { s -> s * 1000 + m.groupValues[2].padEnd(3, '0').toLong() } ?: return null
        return LogLine(ms, level, m.groupValues[4].trim(), m.groupValues[5].take(MAX_MSG))
    }
}

/**
 * The decisions of app log upload: the queue (cap 20,000, oldest dropped), only lines newer than the last collected
 * time, batches of at most 2,000, when to upload (foreground every 2 minutes, at background, 10 seconds after a call
 * ends; no retry within 1 minute of a failure) and the JSON body.
 */
class AppLogsPolicy(
    private val clock: () -> Long = System::currentTimeMillis,
    /** The persisted time of the newest line already sent. */
    lastUploadedMs: Long = 0L,
    private val cap: Int = CAP,
    private val batchSize: Int = BATCH,
) {
    enum class Trigger { Foreground, Background, CallEnd }

    private val queue = ArrayDeque<LogLine>()
    private var collectedMs = lastUploadedMs
    var lastUploadedMs: Long = lastUploadedMs
        private set
    private var lastUploadAtMs: Long? = null
    private var lastFailureMs: Long? = null

    /** Lines read from logcat must be newer than this. */
    @Synchronized
    fun watermarkMs(): Long = collectedMs

    /** Parses raw logcat output, queues the lines newer than the watermark, and returns how many were queued. */
    @Synchronized
    fun collect(raw: List<String>): Int {
        var added = 0
        var newest = collectedMs
        for (text in raw) {
            val l = LogcatParser.parse(text) ?: continue
            if (!isOurs(l.cat)) continue
            if (l.atMs <= collectedMs) continue
            queue.addLast(l)
            added++
            if (l.atMs > newest) newest = l.atMs
        }
        collectedMs = newest
        while (queue.size > cap) queue.removeFirst()
        return added
    }

    /** Queues lines that did not come from logcat (crash reports); they skip the watermark, since their time is old. */
    @Synchronized
    fun enqueue(lines: List<LogLine>) {
        lines.forEach { queue.addLast(it) }
        while (queue.size > cap) queue.removeFirst()
    }

    @Synchronized
    fun pending(): List<LogLine> = queue.toList()

    /** The next batch (the oldest [batchSize]); it stays queued until [uploaded]. */
    @Synchronized
    fun nextBatch(): List<LogLine> {
        // Also bounded by size: the server refuses a body over 2 MiB, so a noisy call is sent in several batches.
        val out = ArrayList<LogLine>()
        var bytes = 0
        for (l in queue) {
            if (out.size >= batchSize) break
            bytes += 80 + l.cat.encodeToByteArray().size + l.msg.encodeToByteArray().size
            if (out.isNotEmpty() && bytes > MAX_BODY_BYTES) break
            out.add(l)
        }
        return out
    }

    @Synchronized
    fun uploaded(batch: List<LogLine>) {
        repeat(batch.size.coerceAtMost(queue.size)) { queue.removeFirst() }
        batch.maxOfOrNull { it.atMs }?.let { if (it > lastUploadedMs) lastUploadedMs = it }
        lastUploadAtMs = clock()
        lastFailureMs = null
    }

    @Synchronized
    fun uploadFailed() {
        lastFailureMs = clock()
    }

    @Synchronized
    fun uploadDue(trigger: Trigger): Boolean {
        if (queue.isEmpty()) return false
        val now = clock()
        if (lastFailureMs?.let { now - it < RETRY_MS } == true) return false
        if (trigger == Trigger.Foreground && lastUploadAtMs?.let { now - it < FOREGROUND_MS } == true) return false
        return true
    }

    fun body(info: DeviceInfo, lines: List<LogLine>): JsonObject = buildJsonObject {
        put("platform", "android")
        put("appVersion", info.appVersion)
        put("appBuild", info.appBuild)
        put(
            "lines",
            JsonArray(
                lines.map {
                    buildJsonObject {
                        put("at", Instant.ofEpochMilli(it.atMs).toString())
                        put("level", it.level)
                        // The server's limits: no NUL characters, cat 1 to 200 characters.
                        put("cat", it.cat.replace("\u0000", "").ifEmpty { "unknown" }.take(MAX_CAT))
                        put("msg", it.msg.replace("\u0000", "").take(if (it.cat == CrashLines.CAT) CrashLines.MAX_MSG else LogcatParser.MAX_MSG))
                    }
                },
            ),
        )
    }

    companion object {
        /** Tags of our own code that may be uploaded (plus every `Yapp.*`). Everything else in the app's logcat (WebRTC, Firebase, system) is dropped before queueing: it can hold IP addresses. */
        val OWN_TAGS: Set<String> = setOf("Calls", "KeystoreSecretStore", "AndroidRuntime")
        const val OWN_PREFIX = "Yapp."

        fun isOurs(tag: String): Boolean = tag.startsWith(OWN_PREFIX) || tag in OWN_TAGS

        const val CAP = 20_000
        const val BATCH = 2_000
        const val MAX_CAT = 200
        const val MAX_BODY_BYTES = 1_500_000
        const val FOREGROUND_MS = 2 * 60_000L
        const val RETRY_MS = 60_000L
        const val CALL_END_DELAY_MS = 10_000L
    }
}
