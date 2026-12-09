package org.example.app.core.calls

/** The one-line explanation shown under the name on the call screen when the camera is off. */
enum class VideoHint(val textKey: String) {
    /** Data saver or Ultra-low started the call with the camera off. */
    OffForDataMode("call_hint_video_off_data"),

    /** Same, on Wi-Fi (a fixed Data saver or Ultra-low): the words "mobile" would be wrong. */
    OffForDataModeNotMobile("call_hint_video_off_data_any"),

    /** The adaptor stopped video because the connection is too slow; it comes back by itself. */
    PausedSlowConnection("call_hint_video_paused"),

    ;

    companion object {
        /** The banner to show: the "Switched to audio only" banner is left out when the paused-video hint says the same. */
        fun visibleBanner(call: CallState): CallBanner? = if (of(call) == PausedSlowConnection) null else call.banner

        /** Which hint, if any, [call] needs. Never for a finished call, a ringing incoming call, or while video is on. */
        fun of(call: CallState): VideoHint? {
            if (call.isEnded || call.phase == CallPhase.Incoming || call.isVideoOn || !call.isVideoCall) return null
            return when {
                call.banner == CallBanner.AudioOnly -> PausedSlowConnection
                call.videoOffForData -> if (call.network == NetworkType.Mobile) OffForDataMode else OffForDataModeNotMobile
                else -> null
            }
        }
    }
}
