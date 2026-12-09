package org.example.app.calls.quality

import org.example.app.calls.policy.IceState
import org.example.app.calls.policy.VideoTier

/** One stats reading, already reduced to the record's vocabulary. Counters are the call's running totals. */
data class QualitySample(
    val rttMs: Int?,
    /** Packet loss since the previous sample, 0 to 100. */
    val lossPct: Double,
    val pathLocal: PathType?,
    val pathRemote: PathType?,
    val relayProto: RelayProto?,
    /** How many times the connection has selected a candidate pair, the first selection included; null if unknown. */
    val pairChanges: Int?,
    val freezeCount: Int,
    val freezeMs: Long,
    /** The video sending limit; null when this device is not sending video. */
    val limit: SendLimit?,
    /** How many times the camera has been started. */
    val captureStarts: Int,
)

/**
 * Accumulates one call's quality record (spec 2026-12-08-call-quality-record). Pure: times are passed in as monotonic
 * milliseconds, and nothing about the other person, the call ID, addresses or candidates can be given to it.
 */
class CallQualityRecorder(
    private val role: CallRole,
    private val startedAtMs: Long,
    /** Monotonic time of the tap (caller) or answer (callee); null until known. */
    setupStartMs: Long?,
) {
    private var setupStart: Long? = setupStartMs
    private var network = NetKind.Other
    private var dataMode = DataModeWord.Balanced
    private var video = false

    private var connectedAt: Long? = null
    private var iceUp = false
    private var iceDisconnects = 0

    private val rtts = ArrayList<Int>()
    private var firstSampleAt: Long? = null
    private val windows = HashMap<Long, Pair<Double, Int>>() // 10-second window -> (sum of loss, samples)
    private var pathLocal: PathType? = null
    private var pathRemote: PathType? = null
    private var relayProto: RelayProto? = null
    private var typeChanges = 0
    private var pairChanges = 0
    private var freezeCount = 0
    private var freezeMs = 0L
    private var captureStarts = 0
    private val limits = HashMap<SendLimit, Int>()

    private var lastTier: QualityTier? = null
    private var topTier: QualityTier? = null
    private var lowTier: QualityTier? = null
    private var tierChanges = 0

    fun setContext(network: NetKind, dataMode: DataModeWord) {
        this.network = network
        this.dataMode = dataMode
    }

    fun videoOn() {
        video = true
    }

    /** The answer (callee); the caller's start is given at construction. The first call wins. */
    fun setupStart(atMs: Long) {
        if (setupStart == null) setupStart = atMs
    }

    fun iceState(atMs: Long, state: IceState) {
        when (state) {
            IceState.Connected, IceState.Completed -> {
                if (connectedAt == null) connectedAt = atMs
                iceUp = true
            }
            IceState.Closed -> {}
            else -> {
                // Leaving connected counts once; disconnected then failed is one loss.
                if (iceUp && connectedAt != null) iceDisconnects++
                iceUp = false
            }
        }
    }

    fun stats(atMs: Long, s: QualitySample) {
        s.rttMs?.let { rtts += it }
        val first = firstSampleAt ?: atMs.also { firstSampleAt = it }
        val w = (atMs - first) / WINDOW_MS
        val (sum, n) = windows[w] ?: (0.0 to 0)
        windows[w] = (sum + s.lossPct.coerceIn(0.0, 100.0)) to (n + 1)

        if (s.pathLocal != null && s.pathRemote != null) {
            if (pathLocal != null && (pathLocal != s.pathLocal || pathRemote != s.pathRemote)) typeChanges++
            pathLocal = s.pathLocal
            pathRemote = s.pathRemote
            relayProto = s.relayProto
        }
        s.pairChanges?.let { pairChanges = maxOf(pairChanges, it) }
        freezeCount = maxOf(freezeCount, s.freezeCount)
        freezeMs = maxOf(freezeMs, s.freezeMs)
        captureStarts = maxOf(captureStarts, s.captureStarts)
        s.limit?.let { limits.merge(it, 1, Int::plus) }
    }

    /** A video quality sent to the media layer (already limited to the data-mode ceiling). */
    fun tierSent(tier: VideoTier) {
        val t = QualityTier.of(tier)
        val last = lastTier
        if (last != null && last != t) tierChanges++
        lastTier = t
        topTier = topTier?.let { maxOf(it, t) } ?: t
        lowTier = lowTier?.let { minOf(it, t) } ?: t
    }

    fun finish(atMs: Long, outcome: CallOutcome, why: CallEndWhy): CallQualityRecord {
        val connected = connectedAt
        val start = setupStart
        val setup = if (connected != null && start != null) (connected - start).coerceAtLeast(0).toInt() else null
        val durationS = if (connected != null) ((atMs - connected).coerceAtLeast(0) / 1000).toInt() else 0
        val relay = pathLocal == PathType.Relay
        return CallQualityRecord(
            startedAtMs = startedAtMs,
            role = role,
            video = video,
            outcome = outcome,
            endReason = why,
            setupMs = setup,
            durationS = durationS,
            pathLocal = pathLocal,
            pathRemote = pathRemote,
            relayProto = if (relay) relayProto else null,
            pathChanges = maxOf(typeChanges, pairChanges - 1).coerceAtLeast(0),
            iceDisconnects = iceDisconnects,
            rttMs = median(rtts),
            lossPct = highestWindowLoss(),
            freezeCount = freezeCount,
            freezeMs = freezeMs,
            tierChanges = tierChanges,
            captureRestarts = (captureStarts - 1).coerceAtLeast(0),
            topTier = topTier,
            lowTier = lowTier,
            limit = limits.entries.maxWithOrNull(compareBy({ it.value }, { it.key.ordinal }))?.key,
            network = network,
            dataMode = dataMode,
        )
    }

    private fun median(values: List<Int>): Int? {
        if (values.isEmpty()) return null
        val s = values.sorted()
        val mid = s.size / 2
        return if (s.size % 2 == 1) s[mid] else (s[mid - 1] + s[mid]) / 2
    }

    private fun highestWindowLoss(): Double? =
        windows.values.maxOfOrNull { (sum, n) -> sum / n }

    companion object {
        const val WINDOW_MS = 10_000L
    }
}
