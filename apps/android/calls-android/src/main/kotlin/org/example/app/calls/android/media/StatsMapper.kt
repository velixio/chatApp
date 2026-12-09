package org.example.app.calls.android.media

import org.example.app.calls.policy.AudioProfile
import org.example.app.calls.policy.IceState
import org.example.app.calls.policy.MediaStats
import org.example.app.calls.policy.StatsTiming
import org.example.app.calls.policy.VideoLadder
import org.example.app.calls.policy.VideoTier
import org.example.app.contracts.DataMode

/** Transport totals for one call, from the WebRTC `transport` stats. */
data class TransportStats(
    val bytesSent: Long,
    val bytesReceived: Long,
    val packetsSent: Long,
    val packetsReceived: Long,
)

/** One entry of a WebRTC stats report, flattened to numbers and strings (as `RawStat` on iPhone). */
data class RawStat(
    val id: String,
    val type: String,
    val numbers: Map<String, Double> = emptyMap(),
    val strings: Map<String, String> = emptyMap(),
)

/** Data used by a call, and the flattening of WebRTC stats, as on iPhone (design §8.2). */
object StatsMapper {
    /** Bytes of IPv4 and UDP headers added to each packet. */
    const val HEADER_BYTES_PER_PACKET = 28L

    fun bytesUsed(stats: TransportStats): Long =
        stats.bytesSent + stats.bytesReceived +
            HEADER_BYTES_PER_PACKET * (stats.packetsSent + stats.packetsReceived)

    fun transport(stats: MediaStats): TransportStats =
        TransportStats(stats.bytesSent, stats.bytesReceived, stats.packetsSent, stats.packetsReceived)

    /** One `RTCStats` entry's members: numbers and booleans (as 0 or 1) to [RawStat.numbers], text to [RawStat.strings]. */
    fun flatten(id: String, type: String, members: Map<String, Any?>): RawStat {
        val numbers = HashMap<String, Double>()
        val strings = HashMap<String, String>()
        for ((k, v) in members) {
            when (v) {
                is Number -> numbers[k] = v.toDouble()
                is Boolean -> numbers[k] = if (v) 1.0 else 0.0
                is String -> strings[k] = v
                else -> Unit
            }
        }
        return RawStat(id, type, numbers, strings)
    }
}

/**
 * Turns a flattened stats report into [MediaStats]. Keeps the previous inbound counters so loss is since the
 * last sample. The same rules as the iPhone's `MediaStatsAggregator` (CallCore).
 */
class MediaStatsAggregator {
    private var lastReceived = 0.0
    private var lastLost = 0.0

    /** Cumulative (lost, sent) of our video, one entry per sample, enough for a 10 s window. */
    private val videoLossWindow = ArrayDeque<Pair<Double, Double>>()
    private var lastVideoBytes: Double? = null
    private var lastVideoStamp: Double? = null

    companion object {
        /** The span of the video loss figure (spec: last 10 seconds). */
        const val LOSS_WINDOW_SECONDS = 10
    }

    /** [sendingVideo]: the camera is on; the send limit is only meaningful then. */
    fun aggregate(stats: List<RawStat>, sendingVideo: Boolean = true): MediaStats {
        val byId = stats.associateBy { it.id }
        val transport = stats.firstOrNull { it.type == "transport" }

        // Selected pair: transport.selectedCandidatePairId, else a nominated, succeeded pair.
        val pair = transport?.strings?.get("selectedCandidatePairId")?.let { byId[it] }
            ?: stats.firstOrNull { it.type == "candidate-pair" && it.numbers["nominated"] == 1.0 && it.strings["state"] == "succeeded" }

        var out = MediaStats(
            availableOutgoingBitrate = pair?.numbers?.get("availableOutgoingBitrate"),
            roundTripTime = pair?.numbers?.get("currentRoundTripTime"),
            usingRelay = pair?.strings?.get("localCandidateId")?.let { byId[it] }?.strings?.get("candidateType") == "relay",
        )

        val local = pair?.strings?.get("localCandidateId")?.let { byId[it] }
        out = out.copy(
            pathLocal = local?.strings?.get("candidateType"),
            pathRemote = pair?.strings?.get("remoteCandidateId")?.let { byId[it] }?.strings?.get("candidateType"),
            relayProto = if (local?.strings?.get("candidateType") == "relay") local.strings["relayProtocol"] else null,
            selectedPairChanges = transport?.numbers?.get("selectedCandidatePairChanges")?.toInt(),
        )

        var received = 0.0
        var lost = 0.0
        var videoSent: Double? = null
        var videoLost: Double? = null
        for (s in stats) {
            val kind = s.strings["kind"] ?: s.strings["mediaType"]
            if (kind == "video") {
                if (s.type == "inbound-rtp") out = out.copy(
                    videoFreezeCount = out.videoFreezeCount + (s.numbers["freezeCount"] ?: 0.0).toInt(),
                    videoFreezeSeconds = out.videoFreezeSeconds + (s.numbers["totalFreezesDuration"] ?: 0.0),
                )
                if (s.type == "outbound-rtp" && sendingVideo) {
                    out = out.copy(
                        videoLimit = s.strings["qualityLimitationReason"] ?: out.videoLimit,
                        videoTargetBitrate = s.numbers["targetBitrate"],
                    )
                    videoSent = s.numbers["packetsSent"]
                    val bytes = s.numbers["bytesSent"]
                    val stamp = s.numbers["timestamp"]
                    val lb = lastVideoBytes
                    val ls = lastVideoStamp
                    if (bytes != null && stamp != null && lb != null && ls != null && stamp > ls && bytes >= lb) {
                        out = out.copy(videoSentBitrate = (bytes - lb) * 8 * 1000 / (stamp - ls))
                    }
                    lastVideoBytes = bytes
                    lastVideoStamp = stamp
                }
                if (s.type == "remote-inbound-rtp") videoLost = s.numbers["packetsLost"]
            }
            if (kind != "audio") continue
            val codec = s.strings["codecId"]?.let { byId[it] }?.strings?.get("mimeType")
            when (s.type) {
                "inbound-rtp" -> {
                    received += s.numbers["packetsReceived"] ?: 0.0
                    lost += s.numbers["packetsLost"] ?: 0.0
                    out = out.copy(
                        jitter = s.numbers["jitter"],
                        packetsReceived = out.packetsReceived + (s.numbers["packetsReceived"] ?: 0.0).toLong(),
                        bytesReceived = out.bytesReceived + (s.numbers["bytesReceived"] ?: 0.0).toLong(),
                        audioCodec = codec ?: out.audioCodec,
                    )
                }
                "outbound-rtp" -> out = out.copy(
                    bytesSent = out.bytesSent + (s.numbers["bytesSent"] ?: 0.0).toLong(),
                    packetsSent = out.packetsSent + (s.numbers["packetsSent"] ?: 0.0).toLong(),
                    audioCodec = out.audioCodec ?: codec,
                )
            }
        }
        // Transport totals (the whole connection) win over the audio-only sums when present.
        if (transport != null) {
            out = out.copy(
                bytesSent = transport.numbers["bytesSent"]?.toLong() ?: out.bytesSent,
                bytesReceived = transport.numbers["bytesReceived"]?.toLong() ?: out.bytesReceived,
                packetsSent = transport.numbers["packetsSent"]?.toLong() ?: out.packetsSent,
                packetsReceived = transport.numbers["packetsReceived"]?.toLong() ?: out.packetsReceived,
            )
        }
        if (!sendingVideo) {
            videoLossWindow.clear()
            lastVideoBytes = null
            lastVideoStamp = null
        } else if (videoSent != null && videoLost != null) {
            videoLossWindow.addLast(videoLost to videoSent)
            while (videoLossWindow.size > StatsTiming.samples(LOSS_WINDOW_SECONDS) + 1) videoLossWindow.removeFirst()
            val (l0, p0) = videoLossWindow.first()
            val dLostV = maxOf(0.0, videoLost - l0)
            val dSentV = videoSent - p0
            if (videoLossWindow.size > 1 && dSentV > 0) out = out.copy(videoLossFraction = dLostV / (dSentV + dLostV))
        }
        val dRecv = received - lastReceived
        val dLost = maxOf(0.0, lost - lastLost)
        if (dRecv >= 0 && dRecv + dLost > 0) out = out.copy(inboundLossFraction = dLost / (dRecv + dLost))
        lastReceived = received
        lastLost = lost
        return out
    }
}

/** A video codec as WebRTC lists it (`RtpCapabilities.CodecCapability`): its name and fmtp parameters. */
data class VideoCodec(val name: String, val parameters: Map<String, String>)

/**
 * Video codec preference (design §8.2): H.264 constrained baseline first, for iPhone's VideoToolbox, then other
 * H.264, then VP8 (the software fallback both sides have), then anything else, with the repair formats last.
 */
object VideoCodecOrder {
    private val repair = setOf("rtx", "red", "ulpfec", "flexfec-03")

    fun <T> order(codecs: List<T>, codec: (T) -> VideoCodec): List<T> = codecs.sortedBy { rank(codec(it)) }

    fun order(codecs: List<VideoCodec>): List<VideoCodec> = order(codecs) { it }

    private fun rank(c: VideoCodec): Int {
        val name = c.name.lowercase()
        return when {
            name == "h264" && isConstrainedBaseline(c) -> if (c.parameters["packetization-mode"] == "1") 0 else 1
            name == "h264" -> 2
            name == "vp8" -> 3
            name in repair -> 5
            else -> 4
        }
    }

    /** profile-level-id `42e0xx` (constrained baseline) or `4200xx`/`4240xx`-style baseline with the constraint bit. */
    private fun isConstrainedBaseline(c: VideoCodec): Boolean {
        val id = c.parameters["profile-level-id"]?.lowercase() ?: return false
        if (id.length != 6 || !id.startsWith("42")) return false
        val constraints = id.substring(2, 4).toIntOrNull(16) ?: return false
        return constraints and 0x40 != 0 // constraint_set1_flag: constrained baseline
    }
}

/** WebRTC-free rules of [WebRtcMediaSession], kept here so they run in JVM tests (the iPhone's `MediaLogic`). */
object MediaLogic {
    /** Maps `PeerConnection.IceConnectionState.name`; null for a state this build does not know. */
    fun iceState(name: String): IceState? = when (name) {
        "NEW" -> IceState.New
        "CHECKING" -> IceState.Checking
        "CONNECTED" -> IceState.Connected
        "COMPLETED" -> IceState.Completed
        "FAILED" -> IceState.Failed
        "DISCONNECTED" -> IceState.Disconnected
        "CLOSED" -> IceState.Closed
        else -> null
    }

    /** Opus bitrate cap for the RTP sender: at most the send profile's `maxAverageBitrate`, once it is known. */
    fun senderBitrateCap(requested: Int, profile: AudioProfile?): Int =
        maxOf(0, profile?.let { minOf(requested, it.maxAverageBitrate) } ?: requested)

    /**
     * Bandwidth estimator ceiling (`PeerConnection.setBitrate(null, null, max)`): the wire budget of the lowest mode
     * whose Opus target covers [audioBitrate] (the highest mode's budget above that), plus the video sender's cap when
     * video is on. Without it WebRTC's estimator may grow to 1 Gbps; under loss its loss-based stage pads up to that
     * estimate and probes after each drop, so an audio call sends payload-less padding far past its budget.
     */
    fun bweMaxBitrate(audioBitrate: Int, videoBitrate: Int = 0): Int {
        val modes = AudioProfile.table.values.sortedBy { it.maxAverageBitrate }
        val audio = modes.firstOrNull { it.maxAverageBitrate >= audioBitrate } ?: modes.last()
        return audio.wireBudget + maxOf(0, videoBitrate)
    }

    /** The video part of the estimator ceiling; see [VideoLadder.bweVideoCeiling]. */
    fun bweVideoCeiling(tier: VideoTier?, ceiling: DataMode): Int = VideoLadder.bweVideoCeiling(tier, ceiling)
}

/**
 * Decides when the peer's video starts or stops, from the inbound video frame counter sampled about once a
 * second. A sender that turns video off sends no frames, so the counter stops growing.
 */
class RemoteVideoDetector(private val stallLimit: Int = 2) {
    var active = false
        private set
    private var last = 0.0
    private var stalls = 0

    /** The new state when it changed, null otherwise. */
    fun sample(frames: Double?): Boolean? {
        if (frames != null && frames > last) {
            last = frames
            stalls = 0
            if (!active) {
                active = true
                return true
            }
            return null
        }
        if (frames != null && frames < last) last = frames // the counter reset after a restart
        stalls++
        if (active && stalls >= stallLimit) {
            active = false
            return false
        }
        return null
    }
}
