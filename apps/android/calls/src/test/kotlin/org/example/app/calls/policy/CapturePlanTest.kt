package org.example.app.calls.policy

import org.example.app.contracts.DataMode
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class CapturePlanTest {
    @Test fun startingCaptureTierIsTheCeilingsTopTierCappedAt720() {
        assertEquals(VideoTier.P720, CapturePlan.captureTier(DataMode.High))
        assertEquals(VideoTier.P360, CapturePlan.captureTier(DataMode.Balanced))
        assertEquals(VideoTier.P180, CapturePlan.captureTier(DataMode.DataSaver))
        assertEquals(VideoTier.P180, CapturePlan.captureTier(DataMode.UltraLow))
    }

    @Test fun videoTurningOnStartsCaptureAtTheCeilingFormat() {
        val d = CapturePlan.decide(VideoTier.P540, DataMode.High, capturing = null)
        assertTrue(d.restartCapture)
        assertEquals(VideoTier.P720, d.captureTier)
        assertEquals(Triple(960, 540, 30), Triple(d.outputWidth, d.outputHeight, d.outputFps))
    }

    @Test fun tiersUpTo720KeepA720Capture() {
        for (tier in listOf(VideoTier.P540, VideoTier.P720, VideoTier.P540, VideoTier.P180)) {
            val d = CapturePlan.decide(tier, DataMode.High, VideoTier.P720)
            assertFalse(d.restartCapture, "tier $tier")
            assertEquals(VideoTier.P720, d.captureTier)
            val spec = VideoLadder.spec(tier)
            assertEquals(Triple(spec.width, spec.height, spec.fps), Triple(d.outputWidth, d.outputHeight, d.outputFps))
        }
    }

    @Test fun firstP1080RestartsOnceAndTheRaisedCaptureSticks() {
        val up = CapturePlan.decide(VideoTier.P1080, DataMode.High, VideoTier.P720)
        assertTrue(up.restartCapture)
        assertEquals(VideoTier.P1080, up.captureTier)
        for (tier in listOf(VideoTier.P360, VideoTier.P1080, VideoTier.P720, VideoTier.P540)) {
            val d = CapturePlan.decide(tier, DataMode.High, VideoTier.P1080)
            assertFalse(d.restartCapture, "tier $tier")
            assertEquals(VideoTier.P1080, d.captureTier)
            val spec = VideoLadder.spec(tier)
            assertEquals(Triple(spec.width, spec.height, spec.fps), Triple(d.outputWidth, d.outputHeight, d.outputFps))
        }
    }

    @Test fun raisingTheCeilingFromBalancedRestartsAt720() {
        val d = CapturePlan.decide(VideoTier.P360, DataMode.High, capturing = VideoTier.P360)
        assertTrue(d.restartCapture)
        assertEquals(VideoTier.P720, d.captureTier)
    }

    @Test fun ceilingChangeToAnotherFormatRestarts() {
        val d = CapturePlan.decide(VideoTier.P360, DataMode.Balanced, capturing = VideoTier.P1080)
        assertTrue(d.restartCapture)
        assertEquals(VideoTier.P360, d.captureTier)
    }

    @Test fun ceilingsWithTheSameFormatDoNotRestart() {
        assertFalse(CapturePlan.decide(VideoTier.P180, DataMode.UltraLow, capturing = VideoTier.P180).restartCapture)
    }

    @Test fun tierAboveTheCeilingIsClamped() {
        val d = CapturePlan.decide(VideoTier.P1080, DataMode.Balanced, capturing = VideoTier.P360)
        assertFalse(d.restartCapture)
        assertEquals(Triple(640, 360, 20), Triple(d.outputWidth, d.outputHeight, d.outputFps))
    }

    @Test fun logLineNamesTheTierSizeAndKeptCapture() {
        val d = CapturePlan.decide(VideoTier.P360, DataMode.High, capturing = VideoTier.P720)
        assertEquals("adaptOutput tier=p360 size=640x360 fps=20 (capture 1280x720 kept)", d.logLine(VideoTier.P360))
    }

    @Test fun logLineOnRestartSaysCaptureStarted() {
        val d = CapturePlan.decide(VideoTier.P540, DataMode.High, capturing = null)
        assertEquals("adaptOutput tier=p540 size=960x540 fps=30 (capture 1280x720 started)", d.logLine(VideoTier.P540))
    }
}
