package org.example.app.calls.policy

import org.example.app.contracts.DataMode

data class AdaptorOutput(
    val mode: DataMode,
    val video: VideoTier?,
    val videoBitrate: Int?,
    val quality: CallQuality,
    val banner: CallBanner?,
)

/**
 * Picks the audio mode and video tier a network can sustain, from a [MediaStats] sample every 2 s.
 * Degrades video tier, then video off, then audio. Recovers one level after several good samples.
 * The session caps the estimate at the current level's ceiling ([MediaStats.bweCeiling]), so an estimate at the cap
 * means "at least the cap": it counts as enough headroom to try the next level. For a grace period after a step-up a
 * low estimate alone does not step down (WebRTC ramps up gradually); loss still does. A step-up that fails (loss in
 * the grace period, or an estimate still low when it ends) starts a hold-off, doubling with each failure in a row.
 * Mirrors the iPhone's QualityAdaptor exactly.
 */
class QualityAdaptor(private var ceiling: DataMode, private var videoWanted: Boolean) {
    companion object {
        const val STEP_DOWN_MARGIN = 0.85
        const val STEP_UP_MARGIN = 1.3
        const val LOSS_DOWN = 0.10
        const val LOSS_UP_MAX = 0.02
        const val GOOD_SAMPLES_TO_STEP_UP = 5
        const val AUDIO_ONLY_BELOW = 60_000.0

        /** An estimate within 2% of the session's ceiling is capped, not measured: it is not proof of room. */
        const val SATURATED_SHARE = 0.98

        /** Seconds (rules 1-5 of the video quality steps spec); [StatsTiming.samples] turns them into samples. */
        const val STARTUP_VIDEO_SECONDS = 3      // video must have been sent this long before the startup jump
        const val HEALTHY_SECONDS = 10           // healthy link needed for a step up from a capped estimate, or below 1.3x
        const val STEP_UP_COOLDOWN_SECONDS = 10  // no further step up after any step up
        const val QUICK_STEP_DOWN_SECONDS = 20   // a step down this soon after a step up ...
        const val QUICK_STEP_DOWN_BLOCK_SECONDS = 60 // ... blocks the next step up to that tier this long
        const val P1080_HEALTHY_SECONDS = 20     // p1080 is earned: healthy this long

        /** Healthy link: the round-trip time is within this factor of its call median, and video loss is under [HEALTHY_LOSS]. */
        const val RTT_RISE_FACTOR = 1.25
        const val HEALTHY_LOSS = 0.02
        const val RTT_HISTORY_SAMPLES = 900

        /** Safety net: loss or round-trip time missing for this long of sent video, and the estimate alone decides again. */
        const val BLIND_SECONDS = 30

        /** Consecutive samples with every input present that end the safety net. */
        const val BLIND_EXIT_SAMPLES = 3

        /** Samples without a step-up after a failed one (30 s); doubles per failure in a row, up to [MAX_HOLD_OFF_FACTOR]. */
        const val STEP_UP_HOLD_OFF_SAMPLES = 15
        const val MAX_HOLD_OFF_FACTOR = 4

        /** Samples after a step-up (10 s) in which a low estimate alone does not step down: WebRTC ramps up gradually. */
        const val STEP_UP_GRACE_SAMPLES = 5

        /** Samples with an estimate (10 s) after the call or its video starts in which a low estimate alone does not step down. */
        const val STARTUP_GRACE_SAMPLES = 5

        /**
         * The most a call starts video at, and the most a mid-call video-on starts at: WebRTC's first estimates are low,
         * so the start is modest and the estimate climbs (a jump up is allowed during the startup grace).
         */
        val CALL_START_TIER = VideoTier.P540
        val VIDEO_ON_START_TIER = VideoTier.P360

        internal fun startTier(ceiling: DataMode, cap: VideoTier): VideoTier = minOf(VideoLadder.allowed(ceiling), cap)
    }

    private data class Level(val mode: DataMode, val tier: VideoTier?)

    private var current = Level(ceiling, if (videoWanted) startTier(ceiling, CALL_START_TIER) else null)
    private var badLossRun = 0
    private var goodRun = 0
    private var lastAvail: Double? = null
    private var samplesSinceStepUp: Int? = null // set from a step-up until its grace period ends
    private var failedStepUps = 0
    private var holdOff = 0
    private var peakTier: VideoTier? = null // the highest tier this call has shown; the banner compares against it
    private var startupSamples: Int? = if (current.tier != null) 0 else null // counts samples with an estimate from the call or video start
    private var now = 0                      // samples seen so far
    private var videoSentSamples = 0         // consecutive samples in which video really went out
    private var presentRun = 0               // consecutive samples with loss, round-trip time and encoder limit all present
    private var blindRun = 0                 // samples of sent video without loss or round-trip time, in a row
    private var healthyRun = 0               // consecutive healthy samples (limit none, low loss, steady round-trip time)
    private val rttHistory = ArrayDeque<Double>()
    private var lastStepUpAt = Int.MIN_VALUE / 2
    private var lastStepUpTo: Level? = null
    private val blockedUntil = HashMap<Level, Int>() // step-ups to this level wait until this sample
    private var reason = "estimate"
    private var changeLog: String? = null

    /** The log text of the last video tier change (`tier p540->p720 reason=healthy`), once; null when none happened. */
    fun takeTierChange(): String? = changeLog.also { changeLog = null }

    val currentMode: DataMode get() = current.mode
    val currentTier: VideoTier? get() = current.tier

    fun setCeiling(c: DataMode) {
        val before = current.tier
        val raised = c > ceiling
        setCeilingInner(c)
        noteChange(before, if (raised) "ceiling" else "clamp")
    }

    private fun noteChange(before: VideoTier?, why: String) {
        if (current.tier != before) changeLog = "tier ${tierName(before)}->${tierName(current.tier)} reason=$why"
    }

    private fun setCeilingInner(c: DataMode) {
        val raised = c > ceiling
        ceiling = c
        val tier = current.tier
        if (raised && tier != null) {
            // Video levels only exist at the ceiling mode, so a running video call moves up with the ceiling.
            current = Level(c, tier)
        } else {
            clamp()
        }
    }

    fun setVideoWanted(on: Boolean) {
        val before = current.tier
        setVideoWantedInner(on)
        noteChange(before, "user")
    }

    private fun setVideoWantedInner(on: Boolean) {
        val turnedOn = on && !videoWanted
        videoWanted = on
        clamp()
        if (turnedOn) { startupSamples = 0; peakTier = null; videoSentSamples = 0; healthyRun = 0 }
        // Jump straight to the best level the last known bandwidth supports instead of waiting for good samples.
        val avail = lastAvail
        if (turnedOn && avail != null) {
            val ladder = levels()
            val idx = ladder.indexOf(current)
            if (idx >= 0) {
                ladder.subList(0, idx + 1).firstOrNull { fits(it, avail) }?.let { current = it }
            }
        }
        // A user turning video on is never refused for a low estimate: while the call was audio only, the estimate sat at
        // the audio budget (it could never show room for video), and a degraded audio mode would keep video off too.
        // Start at the lowest tier at the ceiling mode, which raises the cap; the startup grace gives the estimate time
        // to climb, and loss or a still-low estimate after it steps down again.
        if (turnedOn && current.tier == null) {
            current = Level(ceiling, startTier(ceiling, VIDEO_ON_START_TIER))
            samplesSinceStepUp = 0
        }
        goodRun = 0
    }

    fun step(s: MediaStats): AdaptorOutput {
        val before = current.tier
        reason = "estimate"
        val out = stepInner(s)
        noteChange(before, reason)
        return out
    }

    private fun tierName(t: VideoTier?) = t?.name?.lowercase() ?: "off"

    private fun observe(s: MediaStats) {
        now++
        videoSentSamples = if ((s.videoSentBitrate ?: 0.0) > 0.0) videoSentSamples + 1 else 0
        val rtt = s.roundTripTime
        if (rtt != null) {
            rttHistory.addLast(rtt)
            if (rttHistory.size > RTT_HISTORY_SAMPLES) rttHistory.removeFirst()
        }
        val present = s.videoLossFraction != null && rtt != null && s.videoLimit != null
        presentRun = if (present) presentRun + 1 else 0
        if (!present) {
            if (videoSentSamples > 0) blindRun++ // only samples with video sent count
        } else if (!blind || presentRun >= BLIND_EXIT_SAMPLES) {
            blindRun = 0
        }
        // A value that is missing means the condition is not met.
        val rttSteady = rtt != null && rtt <= RTT_RISE_FACTOR * median(rttHistory)
        val lossLow = s.videoLossFraction?.let { it < HEALTHY_LOSS } ?: false
        val healthy = s.videoLimit == "none" && lossLow && rttSteady
        healthyRun = if (healthy) healthyRun + 1 else 0
    }

    /** Loss, round-trip time or the encoder limit was not available for [BLIND_SECONDS] of sent video: only the estimate decides (rules 2, 3, 5 off). */
    private val blind: Boolean get() = blindRun >= StatsTiming.samples(BLIND_SECONDS)

    private fun median(v: Collection<Double>): Double {
        val sorted = v.sorted()
        val n = sorted.size
        return if (n % 2 == 1) sorted[n / 2] else (sorted[n / 2 - 1] + sorted[n / 2]) / 2
    }

    private fun videoStepBetween(to: Level) = to.tier != null && current.tier != null

    /** Rule 4 covers steps from one video tier to another; audio-only levels and video coming back keep the old rules. */
    private fun stepUpAllowed(to: Level): Boolean =
        !videoStepBetween(to) || now - lastStepUpAt >= StatsTiming.samples(STEP_UP_COOLDOWN_SECONDS) && now >= (blockedUntil[to] ?: Int.MIN_VALUE)

    private fun steppedUp(to: Level) {
        val between = videoStepBetween(to)
        current = to
        if (between) {
            lastStepUpAt = now
            lastStepUpTo = to
        }
        goodRun = 0
    }

    private fun stepInner(s: MediaStats): AdaptorOutput {
        observe(s)
        val ladder = levels()
        val found = ladder.indexOf(current)
        val idx = if (found >= 0) found else ladder.size - 1

        badLossRun = if (s.inboundLossFraction > LOSS_DOWN) badLossRun + 1 else 0
        val lossTrigger = badLossRun >= 2

        // No bandwidth estimate: hold. Only the loss rule applies, and goodRun is neither counted nor reset.
        val measured = s.availableOutgoingBitrate
        if (measured == null) {
            if (lossTrigger) {
                goodRun = 0
                badLossRun = 0
                if (idx < ladder.size - 1) stepDown(ladder[idx + 1])
            }
            return output(lastAvail ?: Double.POSITIVE_INFINITY)
        }
        val avail = measured
        lastAvail = measured
        // After a step-up the estimate needs a few samples to climb: a low estimate alone waits for the grace period.
        var graceEnded = false
        samplesSinceStepUp?.let { n ->
            samplesSinceStepUp = n + 1
            graceEnded = n + 1 >= STEP_UP_GRACE_SAMPLES
        }
        // Samples 1..STARTUP_GRACE_SAMPLES are in the startup grace.
        val inStartup = startupSamples != null
        var startupEnded = true
        startupSamples?.let { n ->
            startupEnded = false
            startupSamples = if (n + 1 >= STARTUP_GRACE_SAMPLES) null else n + 1
        }
        val inGrace = (samplesSinceStepUp != null && !graceEnded) || !startupEnded
        val lowEstimate = avail < need(ladder[idx]) * STEP_DOWN_MARGIN ||
            (current.tier != null && avail < AUDIO_ONLY_BELOW)
        val bandwidthBad = lowEstimate && !inGrace
        if (graceEnded && !bandwidthBad && !lossTrigger) {
            samplesSinceStepUp = null // the step-up held
            failedStepUps = 0
        }

        if (bandwidthBad || lossTrigger) {
            goodRun = 0
            if (idx < ladder.size - 1) {
                stepDown(
                    if (bandwidthBad) {
                        ladder.subList(idx + 1, ladder.size).firstOrNull { fits(it, avail) } ?: ladder.last()
                    } else {
                        ladder[idx + 1]
                    },
                )
            }
            if (lossTrigger) badLossRun = 0
            reason = if (lossTrigger && !bandwidthBad) "loss" else if (s.videoLimit == "bandwidth") "limit" else "estimate"
        } else if (idx > 0) {
            val next = ladder[idx - 1]
            val videoStep = current.tier != null && next.tier != null
            // A capped estimate is not proof of room between video tiers. Audio levels keep treating it as unknown.
            val saturated = s.bweCeiling?.let { avail >= it * SATURATED_SHARE } ?: false
            val lossOk = s.inboundLossFraction < LOSS_UP_MAX
            val audioOk = next.tier == null || avail >= AUDIO_ONLY_BELOW
            val estimateRoom = avail >= need(next) * STEP_UP_MARGIN && audioOk
            val good = lossOk && if (videoStep && !blind) !saturated && estimateRoom else saturated || estimateRoom
            val earned = blind || next.tier != VideoTier.P1080 || healthyRun >= StatsTiming.samples(P1080_HEALTHY_SECONDS)
            val healthyHeld = videoStep && !blind && lossOk && healthyRun >= StatsTiming.samples(HEALTHY_SECONDS) &&
                (saturated || avail >= need(next))
            val jump = if (inStartup && holdOff == 0 && !lossTrigger && videoSentSamples >= StatsTiming.samples(STARTUP_VIDEO_SECONDS) &&
                stepUpAllowed(next) && avail >= need(next) * STEP_UP_MARGIN && audioOk && !saturated
            ) {
                next // one tier at a time
            } else {
                null
            }
            if (jump != null) {
                reason = "startup"
                steppedUp(jump)
            } else if (holdOff > 0) {
                holdOff--
                goodRun = 0
            } else {
                goodRun = if (good) goodRun + 1 else 0
                if (earned && samplesSinceStepUp == null && stepUpAllowed(next) && (healthyHeld || goodRun >= GOOD_SAMPLES_TO_STEP_UP)) {
                    reason = if (goodRun >= GOOD_SAMPLES_TO_STEP_UP) "estimate" else if (saturated) "cap" else "healthy"
                    steppedUp(next)
                    samplesSinceStepUp = 0
                }
            }
        } else {
            goodRun = 0
        }
        return output(avail)
    }

    /**
     * A step down for loss during the grace period after a step-up, or for a low estimate when it ends, means the
     * step-up failed: hold off before retrying.
     */
    private fun stepDown(level: Level) {
        val from = current
        if (from == lastStepUpTo && now - lastStepUpAt < StatsTiming.samples(QUICK_STEP_DOWN_SECONDS)) {
            blockedUntil[from] = now + StatsTiming.samples(QUICK_STEP_DOWN_BLOCK_SECONDS) // the step up did not hold
        }
        lastStepUpTo = null
        current = level
        if (samplesSinceStepUp == null) return
        samplesSinceStepUp = null
        failedStepUps++
        holdOff = STEP_UP_HOLD_OFF_SAMPLES * minOf(1 shl minOf(failedStepUps - 1, 30), MAX_HOLD_OFF_FACTOR)
    }

    /** Best first: video tiers at the ceiling mode, then audio only from the ceiling mode down. */
    private fun levels(): List<Level> {
        val out = mutableListOf<Level>()
        if (videoWanted) {
            val top = VideoLadder.allowed(ceiling)
            for (tier in VideoTier.entries.reversed()) if (tier <= top) out += Level(ceiling, tier)
        }
        for (mode in DataMode.entries.reversed()) if (mode <= ceiling) out += Level(mode, null)
        return out
    }

    private fun need(l: Level): Int =
        AudioProfile.forMode(l.mode).wireBudget + (l.tier?.let { VideoLadder.spec(it).minBps } ?: 0)

    private fun fits(l: Level, avail: Double): Boolean {
        // Stricter than the step-down trigger (need x 0.85 vs avail x 0.85) on purpose: a hold gap that stops flapping.
        if (l.tier != null && avail < AUDIO_ONLY_BELOW) return false
        return need(l).toDouble() <= avail * STEP_DOWN_MARGIN
    }

    /** Keeps the current level where possible, but never above the ceiling or an unwanted video tier. */
    private fun clamp() {
        val ladder = levels()
        val curTier = current.tier?.ordinal ?: -1
        current = ladder.firstOrNull { l -> l.mode <= current.mode && (l.tier?.ordinal ?: -1) <= curTier }
            ?: ladder.last()
    }

    private fun output(avail: Double): AdaptorOutput {
        var bitrate: Int? = null
        var banner: CallBanner? = null
        val tier = current.tier
        if (tier != null) {
            val spec = VideoLadder.spec(tier)
            val budget = avail - AudioProfile.forMode(current.mode).wireBudget
            bitrate = budget.coerceIn(spec.minBps.toDouble(), spec.maxBps.toDouble()).toInt()
            // "Video lowered" is relative to what this call has reached (its start tier at first), not to the ceiling:
            // starting modestly is not a weak network.
            val peak = maxOf(peakTier ?: tier, tier)
            peakTier = peak
            if (tier < minOf(peak, VideoLadder.allowed(ceiling))) banner = CallBanner.VideoLowered
        } else if (videoWanted) {
            banner = CallBanner.AudioOnly
        }
        return AdaptorOutput(
            current.mode, tier, bitrate,
            if (current.mode < ceiling) CallQuality.Weak else CallQuality.Good, banner,
        )
    }
}
