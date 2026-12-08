package org.example.app.calls.policy

import org.example.app.contracts.DataMode

/**
 * Camera capture follows the data-mode ceiling, not the quality tier: the camera runs at the format of the highest tier
 * the ceiling allows, and lower tiers are made by scaling that picture down (`VideoSource.adaptOutputFormat`). A tier change
 * inside one ceiling never restarts the camera, which would flicker the picture.
 */
object CapturePlan {
    data class Decision(
        val restartCapture: Boolean,
        val captureTier: VideoTier,
        val outputWidth: Int,
        val outputHeight: Int,
        val outputFps: Int,
    ) {
        fun logLine(tier: VideoTier): String {
            val cap = VideoLadder.spec(captureTier)
            val state = if (restartCapture) "started" else "kept"
            return "adaptOutput tier=${tier.name.lowercase()} size=${outputWidth}x$outputHeight fps=$outputFps (capture ${cap.width}x${cap.height} $state)"
        }
    }

    /** The format the camera starts at under [ceiling]: its top tier, at most 720p (weak phones). */
    fun captureTier(ceiling: DataMode): VideoTier = minOf(VideoLadder.allowed(ceiling), VideoTier.P720)

    /**
     * [capturing] is the format tier the camera runs at now, null when it is off; [tier] is clamped to [ceiling]. The 1080p
     * format is used only once a request reaches it, and then stays for the call: a raised capture is never lowered while the
     * ceiling allows it.
     */
    fun decide(tier: VideoTier, ceiling: DataMode, capturing: VideoTier?): Decision {
        val top = VideoLadder.allowed(ceiling)
        val clamped = VideoLadder.clampTier(tier, ceiling)
        val base = captureTier(ceiling)
        val wanted = if (clamped == top && top > VideoTier.P720) top else base
        val keep = capturing != null && capturing in base..top && capturing >= wanted
        val capture = if (keep) capturing!! else wanted
        val out = VideoLadder.spec(clamped)
        return Decision(!keep, capture, out.width, out.height, out.fps)
    }
}
