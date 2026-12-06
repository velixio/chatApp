package org.example.app.ui.call

import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import java.time.Instant
import kotlin.test.assertEquals
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import org.example.app.calls.android.media.CallVideo
import org.example.app.calls.android.media.CallVideoSurface
import org.example.app.calls.android.media.VideoFeed
import org.example.app.core.calls.DataMode
import org.example.app.core.calls.ModePreference
import org.example.app.core.calls.NetworkType
import org.example.app.core.calls.SimulatedCallEngine
import org.example.app.core.chats.SampleChatStore
import org.example.app.core.chats.SampleData
import org.example.app.core.settings.CallSettings
import org.example.app.core.settings.IPHiding
import org.example.app.core.settings.ServerPolicy
import org.example.app.ui.theme.AppTheme
import org.junit.After
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.webrtc.EglBase
import org.webrtc.VideoSink

private object NoFeed : VideoFeed {
    override fun attach(sink: VideoSink) = true
    override fun detach(sink: VideoSink) {}
}

private class FakeSurface(remoteOn: Boolean) : CallVideoSurface {
    override val eglContext: EglBase.Context? = null
    override val remote: VideoFeed = NoFeed
    override val local: VideoFeed = NoFeed
    override val remoteVideoOn = MutableStateFlow(remoteOn)
    override val cameraCount = 1
    override val frontCamera: StateFlow<Boolean> = MutableStateFlow(true)
    override val cameraProblem: StateFlow<Boolean> = MutableStateFlow(false)
    override fun flipCamera() {}
    override fun cameraPermissionGranted() {}
}

/** The snapping maths of the small picture, without a device. */
class TileCornerTest {
    private val box = Size(400f, 800f)
    private val tile = Size(84f, 120f)

    @Test
    fun nearestCornerFollowsTheQuadrant() {
        assertEquals(TileCorner.TopStart, nearestCorner(Offset(50f, 60f), box, rtl = false))
        assertEquals(TileCorner.TopEnd, nearestCorner(Offset(350f, 60f), box, rtl = false))
        assertEquals(TileCorner.BottomStart, nearestCorner(Offset(50f, 700f), box, rtl = false))
        assertEquals(TileCorner.BottomEnd, nearestCorner(Offset(350f, 700f), box, rtl = false))
    }

    @Test
    fun rightToLeftMirrorsStartAndEnd() {
        assertEquals(TileCorner.TopEnd, nearestCorner(Offset(50f, 60f), box, rtl = true))
        assertEquals(TileCorner.BottomStart, nearestCorner(Offset(350f, 700f), box, rtl = true))
    }

    @Test
    fun theMiddleGoesToTheLowerRightSide() {
        assertEquals(TileCorner.BottomEnd, nearestCorner(Offset(200f, 400f), box, rtl = false))
    }

    @Test
    fun originsRestInsideTheMarginsAndRoundTripThroughNearestCorner() {
        for (rtl in listOf(false, true)) for (c in TileCorner.entries) {
            val o = tileOrigin(c, box, tile, margin = 12f, topMargin = 48f, rtl = rtl)
            assertEquals(true, o.x >= 12f && o.x + tile.width <= box.width - 12f, "x $c $rtl")
            assertEquals(true, o.y >= 12f && o.y + tile.height <= box.height - 12f, "y $c $rtl")
            assertEquals(c, nearestCorner(o + Offset(tile.width / 2, tile.height / 2), box, rtl))
        }
        assertEquals(Offset(304f, 48f), tileOrigin(TileCorner.TopEnd, box, tile, 12f, 48f, rtl = false))
        assertEquals(Offset(12f, 48f), tileOrigin(TileCorner.TopEnd, box, tile, 12f, 48f, rtl = true))
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h2000dp")
class VideoStageTest {
    @get:Rule val rule = createComposeRule()

    private val server = ServerPolicy(ModePreference.Auto, DataMode.High, IPHiding.NonContacts, true, "home.example.org")
    private val store = SampleChatStore(SampleData.make(Instant.now()))
    private val engine = SimulatedCallEngine(server, CallSettings(), NetworkType.Wifi)
    private var surface: FakeSurface? = null

    @After fun tearDown() { surface?.let { CallVideo.clear(it) } }

    private fun launchCall(video: Boolean, remoteOn: Boolean) {
        surface = FakeSurface(remoteOn).also { CallVideo.publish(it) }
        engine.start("riya", video)
        engine.advance(5.0)
        val vm = CallViewModel(engine, store, server, CallSettings(), simulator = engine)
        rule.setContent { AppTheme { CallScreen(vm, ticking = false, cameraAccess = CameraAccess(isGranted = { true }, request = { it(true) })) } }
        rule.waitForIdle()
    }

    @Test
    fun audioCallWithoutAnyVideoShowsNoStage() {
        launchCall(video = false, remoteOn = false)
        rule.onNodeWithTag("videoStage").assertDoesNotExist()
    }

    @Test
    fun audioCallShowsTheStageWhenTheOtherPersonTurnsVideoOn() {
        launchCall(video = false, remoteOn = false)
        surface!!.remoteVideoOn.value = true
        rule.waitForIdle()
        rule.onNodeWithTag("videoStage").assertIsDisplayed()
        rule.onNodeWithTag("video_large_remote").assertIsDisplayed()
        // My own video is off: no tile.
        rule.onNodeWithTag("video_tile_self").assertDoesNotExist()
    }

    @Test
    fun turningMyVideoOnInAnAudioCallShowsTheStageAndTheTile() {
        launchCall(video = false, remoteOn = false)
        rule.onNodeWithContentDescription("Video").performClick()
        rule.waitForIdle()
        rule.onNodeWithTag("videoStage").assertIsDisplayed()
        rule.onNodeWithTag("video_tile_self").assertIsDisplayed()
    }

    @Test
    fun tappingTheTileSwapsThePicturesAndTappingAgainSwapsBack() {
        launchCall(video = true, remoteOn = true)
        rule.onNodeWithTag("video_large_remote").assertIsDisplayed()
        rule.onNodeWithTag("video_tile_self").performClick()
        rule.waitForIdle()
        rule.onNodeWithTag("video_large_self").assertIsDisplayed()
        rule.onNodeWithTag("video_tile_remote").assertIsDisplayed()
        rule.onNodeWithTag("video_large_remote").assertDoesNotExist()
        rule.onNodeWithTag("video_tile_remote").performClick()
        rule.waitForIdle()
        rule.onNodeWithTag("video_large_remote").assertIsDisplayed()
        rule.onNodeWithTag("video_tile_self").assertIsDisplayed()
    }

    @Test
    fun turningMyVideoOffWhileSwappedPutsTheOtherPersonBackFullScreen() {
        launchCall(video = true, remoteOn = true)
        rule.onNodeWithTag("video_tile_self").performClick()
        rule.waitForIdle()
        rule.onNodeWithContentDescription("Video").performClick()
        rule.waitForIdle()
        rule.onNodeWithTag("video_large_remote").assertIsDisplayed()
        rule.onNodeWithTag("video_tile_remote").assertDoesNotExist()
    }
}
