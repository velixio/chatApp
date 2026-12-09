package org.example.app.calls.quality

import java.time.Instant
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import org.example.app.calls.policy.VideoTier

// The call quality record (spec 2026-12-08-call-quality-record). Every text field is one of these enums, so a record
// cannot hold a name, call ID, chat, address, port or candidate string. The wire words are the server's value sets
// (server/internal/diagnostics/calls.go): a word outside its set rejects the whole record.

enum class CallRole(val wire: String) { Caller("caller"), Callee("callee") }

enum class CallOutcome(val wire: String) {
    Connected("connected"), Failed("failed"), Missed("missed"), Declined("declined"), Cancelled("cancelled"), Busy("busy"),
}

enum class CallEndWhy(val wire: String) {
    Hangup("hangup"), RemoteHangup("remoteHangup"), IceFailed("iceFailed"), Timeout("timeout"),
    SignalingLost("signalingLost"), LocalError("localError"), Other("other");
}

/** A candidate type, as WebRTC names it. */
enum class PathType(val wire: String) {
    Host("host"), Srflx("srflx"), Prflx("prflx"), Relay("relay");

    companion object {
        fun fromStat(word: String?): PathType? = entries.firstOrNull { it.wire == word }
    }
}

enum class RelayProto(val wire: String) {
    Udp("udp"), Tcp("tcp"), Tls("tls");

    companion object {
        fun fromStat(word: String?): RelayProto? = entries.firstOrNull { it.wire == word }
    }
}

enum class QualityTier(val wire: String) {
    P180("p180"), P360("p360"), P540("p540"), P720("p720"), P1080("p1080");

    companion object {
        /** The app's p270 rung is not in the server's set; it is reported as p180 (the tier just below). */
        fun of(tier: VideoTier): QualityTier = when (tier) {
            VideoTier.P180, VideoTier.P270 -> P180
            VideoTier.P360 -> P360
            VideoTier.P540 -> P540
            VideoTier.P720 -> P720
            VideoTier.P1080 -> P1080
        }
    }
}

enum class SendLimit(val wire: String) {
    None("none"), Bandwidth("bandwidth"), Cpu("cpu");

    companion object {
        /** WebRTC's `qualityLimitationReason`: `none`, `bandwidth`, `cpu` or `other` (which counts as none). */
        fun fromStat(word: String?): SendLimit? = when (word) {
            null -> null
            "bandwidth" -> Bandwidth
            "cpu" -> Cpu
            else -> None
        }
    }
}

enum class NetKind(val wire: String) { Wifi("wifi"), Cellular("cellular"), Wired("wired"), Other("other") }

enum class DataModeWord(val wire: String) { High("high"), Balanced("balanced"), DataSaver("dataSaver") }

/** One finished call. Built by [CallQualityRecorder.finish]. */
data class CallQualityRecord(
    val startedAtMs: Long,
    val role: CallRole,
    val video: Boolean,
    val outcome: CallOutcome,
    val endReason: CallEndWhy,
    val setupMs: Int?,
    val durationS: Int,
    val pathLocal: PathType?,
    val pathRemote: PathType?,
    val relayProto: RelayProto?,
    val pathChanges: Int,
    val iceDisconnects: Int,
    val rttMs: Int?,
    val lossPct: Double?,
    val freezeCount: Int,
    val freezeMs: Long,
    val tierChanges: Int,
    val captureRestarts: Int,
    val topTier: QualityTier?,
    val lowTier: QualityTier?,
    val limit: SendLimit?,
    val network: NetKind,
    val dataMode: DataModeWord,
) {
    /** The `POST /v1/diagnostics/call` body. Unknown optional fields are left out. */
    fun toJson(): JsonObject = buildJsonObject {
        put("startedAt", Instant.ofEpochMilli(startedAtMs).toString())
        put("role", role.wire)
        put("video", video)
        put("outcome", outcome.wire)
        put("endReason", endReason.wire)
        setupMs?.let { put("setupMs", it) }
        put("durationS", durationS)
        pathLocal?.let { put("pathLocal", it.wire) }
        pathRemote?.let { put("pathRemote", it.wire) }
        relayProto?.let { put("relayProto", it.wire) }
        put("pathChanges", pathChanges)
        put("iceDisconnects", iceDisconnects)
        rttMs?.let { put("rttMs", it) }
        lossPct?.let { put("lossPct", JsonPrimitive(it)) }
        put("freezeCount", freezeCount)
        put("freezeMs", freezeMs)
        put("tierChanges", tierChanges)
        put("captureRestarts", captureRestarts)
        topTier?.let { put("topTier", it.wire) }
        lowTier?.let { put("lowTier", it.wire) }
        limit?.let { put("limit", it.wire) }
        put("network", network.wire)
        put("dataMode", dataMode.wire)
    }
}
