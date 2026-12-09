package org.example.app.calls.policy

import org.example.app.contracts.DataMode

object VideoLadder {
    data class Spec(val width: Int, val height: Int, val fps: Int, val minBps: Int, val maxBps: Int)

    fun spec(tier: VideoTier): Spec = when (tier) {
        VideoTier.P1080 -> Spec(1920, 1080, 30, 2_500_000, 4_500_000)
        VideoTier.P720 -> Spec(1280, 720, 30, 1_200_000, 2_500_000)
        VideoTier.P540 -> Spec(960, 540, 30, 700_000, 1_200_000)
        VideoTier.P360 -> Spec(640, 360, 20, 250_000, 600_000)
        VideoTier.P270 -> Spec(480, 270, 15, 140_000, 200_000)
        VideoTier.P180 -> Spec(320, 180, 15, 40_000, 100_000)
    }

    /** The highest tier the ceiling allows. P180 is used at UltraLow and DataSaver, only if the user turned video on. */
    fun allowed(ceiling: DataMode): VideoTier = when (ceiling) {
        DataMode.High -> VideoTier.P1080
        DataMode.Balanced -> VideoTier.P360
        DataMode.DataSaver, DataMode.UltraLow -> VideoTier.P180
    }

    /** Data saver and Ultra-low keep the camera off until the person turns it on (the call screen says why). */
    fun dataModeKeepsVideoOff(ownCeiling: DataMode): Boolean = ownCeiling <= DataMode.DataSaver

    fun startsOff(ceiling: DataMode, onMobile: Boolean, videoOffOnMobile: Boolean): Boolean =
        dataModeKeepsVideoOff(ceiling) || (onMobile && videoOffOnMobile)

    /**
     * The video part of the bandwidth estimator ceiling: 0 when video is off, else enough for the highest tier the
     * data-mode [ceiling] allows, so the estimate can probe above the current tier. The adaptor holds the top tier only
     * at need / STEP_DOWN_MARGIN and steps up to it at need x STEP_UP_MARGIN (need = audio budget + the tier's minimum),
     * so this is at least the larger of the tier's max bitrate and that step-up estimate minus the audio budget.
     */
    fun bweVideoCeiling(tier: VideoTier?, ceiling: DataMode): Int {
        if (tier == null) return 0
        val top = spec(allowed(ceiling))
        val audio = AudioProfile.forMode(ceiling).wireBudget
        val stepUp = Math.ceil((audio + top.minBps) * QualityAdaptor.STEP_UP_MARGIN).toInt() - audio
        return maxOf(top.maxBps, stepUp)
    }

    /** A tier never exceeds what the ceiling allows. */
    fun clampTier(tier: VideoTier, ceiling: DataMode): VideoTier = minOf(tier, allowed(ceiling))

    /** The tier the media layer applies for `setVideo`: null stays off, anything else is clamped to the ceiling it was given. */
    fun effectiveTier(tier: VideoTier?, ceiling: DataMode): VideoTier? = tier?.let { clampTier(it, ceiling) }

    /** Highest tier (at most [maxTier]) whose minimum fits [budget], with the sender capped at min(budget, max). */
    fun pick(budget: Double, maxTier: VideoTier?): Pair<VideoTier, Int>? {
        if (maxTier == null) return null
        for (tier in VideoTier.entries.reversed()) {
            if (tier > maxTier) continue
            val s = spec(tier)
            if (s.minBps <= budget) return tier to minOf(budget, s.maxBps.toDouble()).toInt()
        }
        return null
    }
}
