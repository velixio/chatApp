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

    /** The tier whose format the camera runs at under [ceiling]. */
    fun captureTier(ceiling: DataMode): VideoTier = VideoLadder.allowed(ceiling)

    /** [capturing] is the format tier the camera runs at now, null when it is off. [tier] is clamped to [ceiling]. */
    fun decide(tier: VideoTier, ceiling: DataMode, capturing: VideoTier?): Decision {
        val capture = captureTier(ceiling)
        val out = VideoLadder.spec(VideoLadder.clampTier(tier, ceiling))
        return Decision(capturing != capture, capture, out.width, out.height, out.fps)
    }
}
