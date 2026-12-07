package org.example.app.core.reports

import java.time.Instant
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/** The body of a report request: three lines of JSON separated by `\n` (plans/2026-12-07-crash-reports.md, Wire format). */
object ReportEnvelope {
    private val RFC3339 = DateTimeFormatter.ofPattern("yyyy-MM-dd'T'HH:mm:ss'Z'").withZone(ZoneOffset.UTC)

    /** Every key the event line may contain, for the tests of the allow-list. */
    val EVENT_KEYS = setOf("event_id", "timestamp", "platform", "level", "release", "environment", "tags", "contexts", "exception")

    /** [nowMillis] is the send time; like the event time it is rounded to the minute. */
    fun encode(event: ReportEvent, nowMillis: Long): String {
        fun time(millis: Long) = RFC3339.format(Instant.ofEpochMilli(ReportEvent.roundToMinute(millis)))
        val crash = event.kind == ReportKind.Crash
        val eventLine = buildJsonObject {
            put("event_id", event.eventId)
            put("timestamp", time(event.timeMillis))
            put("platform", "java")
            put("level", if (crash) "fatal" else "error")
            put("release", "app@${event.appVersion}+${event.build}")
            put("environment", if (event.debug) "debug" else "release")
            put("tags", buildJsonObject {
                put("app.platform", ReportEvent.PLATFORM)
                put("report.kind", event.kind.wire)
                put("report.code", event.code)
            })
            put("contexts", buildJsonObject {
                put("os", buildJsonObject { put("name", "Android"); put("version", event.osVersion) })
                put("device", buildJsonObject { put("model", event.deviceModel) })
            })
            put("exception", buildJsonObject {
                put("values", JsonArray(listOf(buildJsonObject {
                    put("type", event.exceptionType)
                    put("value", event.code)
                    if (event.frames.isNotEmpty()) put("stacktrace", buildJsonObject {
                        put("frames", JsonArray(event.frames.map { f ->
                            buildJsonObject {
                                put("module", f.module)
                                put("function", f.function)
                                put("filename", f.filename)
                                if (f.lineno > 0) put("lineno", f.lineno)
                                put("in_app", f.inApp)
                            }
                        }))
                    })
                })))
            })
        }.toString()
        val header = buildJsonObject { put("event_id", event.eventId); put("sent_at", time(nowMillis)) }.toString()
        val item = buildJsonObject { put("type", "event"); put("length", eventLine.toByteArray(Charsets.UTF_8).size) }.toString()
        return "$header\n$item\n$eventLine"
    }
}
