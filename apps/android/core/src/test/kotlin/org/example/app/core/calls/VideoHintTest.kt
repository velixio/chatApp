package org.example.app.core.calls

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class VideoHintTest {
    private fun call(
        phase: CallPhase = CallPhase.Active, videoCall: Boolean = true, videoOn: Boolean = false,
        banner: CallBanner? = null, offForData: Boolean = false, network: NetworkType = NetworkType.Mobile,
    ) = CallState("bob", phase, videoCall, videoOn, DataMode.DataSaver, network, banner = banner, videoOffForData = offForData)

    @Test fun offForDataModeOnlyForThatReason() {
        assertEquals(VideoHint.OffForDataMode, VideoHint.of(call(offForData = true)))
        assertNull(VideoHint.of(call(offForData = false)))   // camera off for another reason (the person turned it off)
    }

    @Test fun notOnMobileDataUsesTheShorterLine() {
        assertEquals(VideoHint.OffForDataModeNotMobile, VideoHint.of(call(offForData = true, network = NetworkType.Wifi)))
        assertEquals("call_hint_video_off_data_any", VideoHint.OffForDataModeNotMobile.textKey)
    }

    @Test fun nothingWhenVideoIsOnOrNotAVideoCallOrEndedOrIncoming() {
        assertNull(VideoHint.of(call(videoOn = true, offForData = true)))
        assertNull(VideoHint.of(call(videoCall = false, offForData = true)))
        assertNull(VideoHint.of(call(phase = CallPhase.Ended(CallEndReason.HungUp), offForData = true)))
        assertNull(VideoHint.of(call(phase = CallPhase.Incoming, offForData = true)))
    }

    @Test fun pausedForSlowConnection() {
        assertEquals(VideoHint.PausedSlowConnection, VideoHint.of(call(banner = CallBanner.AudioOnly)))
        assertNull(VideoHint.of(call(banner = CallBanner.AudioOnly, videoOn = true)))
        assertNull(VideoHint.of(call(banner = CallBanner.VideoLowered)))
    }

    @Test fun audioOnlyBannerIsHiddenWhenThePausedHintShows() {
        assertNull(VideoHint.visibleBanner(call(banner = CallBanner.AudioOnly)))
        assertEquals(CallBanner.VideoLowered, VideoHint.visibleBanner(call(banner = CallBanner.VideoLowered, videoOn = true)))
        assertEquals(CallBanner.Reconnecting, VideoHint.visibleBanner(call(banner = CallBanner.Reconnecting)))
        assertEquals(CallBanner.AudioOnly, VideoHint.visibleBanner(call(banner = CallBanner.AudioOnly, videoCall = false)))
    }

    @Test fun keysAreTheStringNames() {
        assertEquals("call_hint_video_off_data", VideoHint.OffForDataMode.textKey)
        assertEquals("call_hint_video_paused", VideoHint.PausedSlowConnection.textKey)
    }
}
