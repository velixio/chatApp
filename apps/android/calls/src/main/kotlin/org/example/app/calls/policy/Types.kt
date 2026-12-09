package org.example.app.calls.policy

/** "Hide my IP address in calls". */
enum class IPHiding {
    Never, NonContacts, Always;

    /** Whether a call with this person must go through the relay server. */
    fun requiresRelay(isContact: Boolean): Boolean = when (this) {
        Never -> false
        NonContacts -> !isContact
        Always -> true
    }
}

enum class IceTransportPolicy { All, Relay }

enum class IceState { New, Checking, Connected, Completed, Disconnected, Failed, Closed }

/** The order is the Swift raw-value order (p180 lowest), so `<` and `coerceAtMost` work. */
enum class VideoTier { P180, P270, P360, P540, P720, P1080 }

enum class CallQuality { Good, Weak }

enum class CallBanner { VideoLowered, AudioOnly, Reconnecting, ConnectionLost }

data class MediaStats(
    val availableOutgoingBitrate: Double? = null, // bps, from the selected candidate pair
    val roundTripTime: Double? = null,            // seconds
    val inboundLossFraction: Double = 0.0,        // 0..1, audio inbound-rtp, since the last sample
    val jitter: Double? = null,                   // seconds
    val bytesSent: Long = 0, val bytesReceived: Long = 0,
    val packetsSent: Long = 0, val packetsReceived: Long = 0,
    val usingRelay: Boolean = false,              // local candidate type == relay
    val audioCodec: String? = null,               // log only
    val bweCeiling: Double? = null,               // bps, the estimator ceiling the session set (the estimate cannot pass it)
    // For the call quality record only (candidate types and counters, never addresses or ports):
    val pathLocal: String? = null,                // selected pair, local candidate type
    val pathRemote: String? = null,               // selected pair, remote candidate type
    val relayProto: String? = null,               // local relay candidate: udp, tcp or tls
    val selectedPairChanges: Int? = null,         // transport.selectedCandidatePairChanges, the first selection included
    val videoFreezeCount: Int = 0,                // incoming video freezes, running total
    val videoFreezeSeconds: Double = 0.0,         // their total duration, running total
    val videoLimit: String? = null,               // outbound video qualityLimitationReason; null when no video is sent
    val captureStarts: Int = 0,                   // camera starts so far, the first included
    val videoLossFraction: Double? = null,        // 0..1, our sent video lost, last 10 s (remote-inbound-rtp); null when unknown
    val videoSending: Boolean? = null,            // video bytes left since the last sample; null when the report has no outbound video
    val videoSentBitrate: Double? = null,         // bps really sent, from the outbound video bytes delta; null when unknown
    val videoTargetBitrate: Double? = null,       // bps, the encoder's target (outbound-rtp targetBitrate); log only
)

/** The one place that knows how often a [MediaStats] sample arrives; rules written in seconds are converted here. */
object StatsTiming {
    /** Seconds between two samples (the call engine polls every second and takes stats on every second tick). */
    const val SAMPLE_PERIOD_SECONDS = 2

    /** Whole samples that cover [seconds], rounded up. */
    fun samples(seconds: Int): Int = (seconds + SAMPLE_PERIOD_SECONDS - 1) / SAMPLE_PERIOD_SECONDS
}
