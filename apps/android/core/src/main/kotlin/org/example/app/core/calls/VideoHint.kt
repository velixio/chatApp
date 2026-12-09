package org.example.app.core.calls

/** The one-line explanation shown under the name on the call screen when the camera is off. */
enum class VideoHint(val textKey: String) {
    /** Data saver or Ultra-low started the call with the camera off. */
    OffForDataMode("call_hint_video_off_data"),

    /** The adaptor stopped video because the connection is too slow; it comes back by itself. */
    PausedSlowConnection("call_hint_video_paused"),

    ;

    companion object {
        /** Which hint, if any, [call] needs. Never for a finished call, a ringing incoming call, or while video is on. */
        fun of(call: CallState): VideoHint? {
            if (call.isEnded || call.phase == CallPhase.Incoming || call.isVideoOn || !call.isVideoCall) return null
            return when {
                call.banner == CallBanner.AudioOnly -> PausedSlowConnection
                call.videoOffForData -> OffForDataMode
                else -> null
            }
        }
    }
}
