package org.example.app.calls.android.media

import org.example.app.calls.policy.MediaStats
import java.util.Locale
import kotlin.math.roundToLong

/**
 * Call log lines from a flattened stats report (the iPhone's `CallDiagnostics`). Candidate types only: never an address,
 * port or candidate string.
 */
object CallDiagnostics {
    fun iceStateLine(state: String): String = "iceState $state"

    /** `icePath local=<type> remote=<type> proto=<udp|tcp> rtt=<ms>`; null while no pair is selected. */
    fun icePathLine(stats: List<RawStat>): String? {
        val pair = selectedPair(stats) ?: return null
        val byId = stats.associateBy { it.id }
        val local = pair.strings["localCandidateId"]?.let { byId[it] }
        val remote = pair.strings["remoteCandidateId"]?.let { byId[it] }
        val rtt = pair.numbers["currentRoundTripTime"]?.let { (it * 1000).roundToLong().toString() } ?: "nil"
        return "icePath local=${type(local)} remote=${type(remote)} proto=${local?.strings?.get("protocol") ?: "unknown"} rtt=$rtt"
    }

    /** The 2 s video sample; null when the report has no video stream. */
    fun videoStatsLine(stats: List<RawStat>, last: MediaStats? = null): String? {
        fun kind(s: RawStat) = s.strings["kind"] ?: s.strings["mediaType"]
        val out = stats.firstOrNull { it.type == "outbound-rtp" && kind(it) == "video" }
        val inn = stats.firstOrNull { it.type == "inbound-rtp" && kind(it) == "video" }
        if (out == null && inn == null) return null
        val pair = selectedPair(stats)
        return "videoStats out[bytesSent=${n(out, "bytesSent")} framesEncoded=${n(out, "framesEncoded")} framesSent=${n(out, "framesSent")} " +
            "encoder=${t(out, "encoderImplementation")} limit=${t(out, "qualityLimitationReason")} target=${n(out, "targetBitrate")} " +
            "size=${n(out, "frameWidth")}x${n(out, "frameHeight")} fps=${n(out, "framesPerSecond")} " +
            "limitChanges=${n(out, "qualityLimitationResolutionChanges")}] " +
            "in[bytesReceived=${n(inn, "bytesReceived")} framesReceived=${n(inn, "framesReceived")} framesDecoded=${n(inn, "framesDecoded")} " +
            "pli=${n(inn, "pliCount")} decoder=${t(inn, "decoderImplementation")} fps=${n(inn, "framesPerSecond")} " +
            "freezes=${n(inn, "freezeCount")} freezeSecs=${secs(inn, "totalFreezesDuration")} dropped=${n(inn, "framesDropped")} " +
            "nack=${n(inn, "nackCount")}] availableOutgoing=${n(pair, "availableOutgoingBitrate")}" + quality(last)
    }

    /** The last sample's figures behind the quality steps: loss over 10 s, jitter, round-trip time, encoder target and bitrate sent. */
    private fun quality(m: MediaStats?): String {
        fun f(v: Double?, scale: Double, digits: Int) = v?.let { String.format(Locale.ROOT, "%.${digits}f", it * scale) } ?: "nil"
        return " loss=${f(m?.videoLossFraction, 100.0, 1)} jitterMs=${f(m?.jitter, 1000.0, 1)} rttMs=${f(m?.roundTripTime, 1000.0, 0)} " +
            "targetKbps=${f(m?.videoTargetBitrate, 0.001, 0)} sentKbps=${f(m?.videoSentBitrate, 0.001, 0)}"
    }

    private fun selectedPair(stats: List<RawStat>): RawStat? {
        val byId = stats.associateBy { it.id }
        return stats.firstOrNull { it.type == "transport" }?.strings?.get("selectedCandidatePairId")?.let { byId[it] }
            ?: stats.firstOrNull { it.type == "candidate-pair" && it.numbers["nominated"] == 1.0 && it.strings["state"] == "succeeded" }
    }

    private fun type(candidate: RawStat?): String = candidate?.strings?.get("candidateType") ?: "unknown"
    private fun n(s: RawStat?, k: String): String = s?.numbers?.get(k)?.roundToLong()?.toString() ?: "nil"
    private fun t(s: RawStat?, k: String): String = s?.strings?.get(k) ?: "nil"
    private fun secs(s: RawStat?, k: String): String = s?.numbers?.get(k)?.let { String.format(Locale.ROOT, "%.3f", it) } ?: "nil"
}
