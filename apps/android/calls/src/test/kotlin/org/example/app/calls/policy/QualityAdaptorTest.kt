package org.example.app.calls.policy

import org.example.app.contracts.DataMode
import kotlin.random.Random
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNotEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

private fun sample(avail: Double?, loss: Double = 0.0) = MediaStats(availableOutgoingBitrate = avail, inboundLossFraction = loss)

/** The session's estimator ceiling for the adaptor's current level (`MediaLogic.bweMaxBitrate`). */
private fun cap(a: QualityAdaptor): Double =
    (AudioProfile.forMode(a.currentMode).wireBudget + VideoLadder.bweVideoCeiling(a.currentTier, DataMode.High)).toDouble()

/** Feeds [n] samples of the estimate WebRTC reports while the session caps it: it sits at the cap. */
private fun feedCapped(a: QualityAdaptor, n: Int, loss: Double = 0.0) {
    repeat(n) { val c = cap(a); a.step(MediaStats(availableOutgoingBitrate = c, inboundLossFraction = loss, bweCeiling = c)) }
}

/** Gets past the startup grace period with healthy samples. */
private fun settle(a: QualityAdaptor) {
    repeat(QualityAdaptor.STARTUP_GRACE_SAMPLES) { a.step(sample(1_000_000.0)) }
}

class QualityAdaptorTest {
    @Test fun ladderBasicsAndCaps() {
        assertEquals(VideoTier.P1080, VideoLadder.allowed(DataMode.High))
        assertEquals(VideoTier.P360, VideoLadder.allowed(DataMode.Balanced))
        assertEquals(VideoTier.P180, VideoLadder.allowed(DataMode.DataSaver))
        assertEquals(VideoTier.P180, VideoLadder.allowed(DataMode.UltraLow))
        // Caps: 100k, 200k, 600k, 1.2M, 2.5M, 4.5M.
        assertEquals(100_000, VideoLadder.spec(VideoTier.P180).maxBps)
        assertEquals(200_000, VideoLadder.spec(VideoTier.P270).maxBps)
        assertEquals(600_000, VideoLadder.spec(VideoTier.P360).maxBps)
        assertEquals(1_200_000, VideoLadder.spec(VideoTier.P540).maxBps)
        assertEquals(2_500_000, VideoLadder.spec(VideoTier.P720).maxBps)
        assertEquals(4_500_000, VideoLadder.spec(VideoTier.P1080).maxBps)
        assertEquals(1920, VideoLadder.spec(VideoTier.P1080).width)
        assertTrue(VideoTier.P720 < VideoTier.P1080)
        assertEquals(VideoTier.P360 to 300_000, VideoLadder.pick(300_000.0, VideoTier.P360))
        assertEquals(600_000, VideoLadder.pick(700_000.0, VideoTier.P360)?.second)
        assertEquals(VideoTier.P270, VideoLadder.pick(150_000.0, VideoTier.P360)?.first)
        assertEquals(VideoTier.P180, VideoLadder.pick(150_000.0, VideoTier.P180)?.first)
        assertNull(VideoLadder.pick(30_000.0, VideoTier.P360))
        assertNull(VideoLadder.pick(500_000.0, null))
        assertTrue(VideoLadder.startsOff(DataMode.High, onMobile = true, videoOffOnMobile = true))
        assertTrue(!VideoLadder.startsOff(DataMode.High, onMobile = false, videoOffOnMobile = true))
        assertTrue(!VideoLadder.startsOff(DataMode.High, onMobile = true, videoOffOnMobile = false))
        assertTrue(VideoLadder.startsOff(DataMode.DataSaver, onMobile = false, videoOffOnMobile = false))
        assertTrue(VideoLadder.startsOff(DataMode.UltraLow, onMobile = false, videoOffOnMobile = false))
        assertTrue(!VideoLadder.startsOff(DataMode.Balanced, onMobile = true, videoOffOnMobile = false))
        assertTrue(VideoLadder.dataModeKeepsVideoOff(DataMode.DataSaver) && !VideoLadder.dataModeKeepsVideoOff(DataMode.Balanced))
    }

    @Test fun clampsTierToCeiling() {
        assertEquals(VideoTier.P360, VideoLadder.clampTier(VideoTier.P720, DataMode.Balanced))
        assertEquals(VideoTier.P180, VideoLadder.clampTier(VideoTier.P270, DataMode.UltraLow))
        assertEquals(VideoTier.P1080, VideoLadder.effectiveTier(VideoTier.P1080, DataMode.High))
        assertNull(VideoLadder.effectiveTier(null, DataMode.High))
    }

    @Test fun startsAtCeilingWithHeadroom() {
        val a = QualityAdaptor(DataMode.High, true)
        val o = a.step(sample(600_000.0))
        assertEquals(DataMode.High, o.mode); assertEquals(VideoTier.P540, o.video)
        assertEquals(CallQuality.Good, o.quality); assertNull(o.banner)
    }

    @Test fun degradesVideoThenAudio() {
        val a = QualityAdaptor(DataMode.High, true)
        settle(a)
        val o1 = a.step(sample(260_000.0))
        assertEquals(VideoTier.P270, o1.video); assertEquals(CallBanner.VideoLowered, o1.banner); assertEquals(DataMode.High, o1.mode)
        val o2 = a.step(sample(55_000.0))
        assertNull(o2.video); assertNull(o2.videoBitrate); assertEquals(CallBanner.AudioOnly, o2.banner); assertEquals(DataMode.DataSaver, o2.mode)
        val o3 = a.step(sample(20_000.0))
        assertEquals(DataMode.UltraLow, o3.mode); assertEquals(CallQuality.Weak, o3.quality); assertNull(o3.video)
    }

    @Test fun lossStepsDownAfterTwoSamples() {
        val a = QualityAdaptor(DataMode.High, false)
        assertEquals(DataMode.High, a.step(sample(600_000.0)).mode)
        assertEquals(DataMode.High, a.step(sample(600_000.0, 0.15)).mode)
        assertEquals(DataMode.Balanced, a.step(sample(600_000.0, 0.15)).mode)
    }

    @Test fun nonConsecutiveLossDoesNotStepDown() {
        val a = QualityAdaptor(DataMode.High, false)
        a.step(sample(600_000.0, 0.15)); a.step(sample(600_000.0, 0.0))
        assertEquals(DataMode.High, a.step(sample(600_000.0, 0.15)).mode)
    }

    @Test fun recoversAfterFiveGoodSamples() {
        val a = QualityAdaptor(DataMode.High, true)
        settle(a)
        assertEquals(DataMode.UltraLow, a.step(sample(20_000.0)).mode)
        a.step(sample(600_000.0))
        for (i in 1 until 4) assertEquals(DataMode.UltraLow, a.step(sample(600_000.0)).mode, "sample $i")
        var o = a.step(sample(600_000.0))
        assertEquals(DataMode.DataSaver, o.mode); assertNull(o.video)
        repeat(5) { o = a.step(sample(600_000.0)) }
        assertEquals(DataMode.Balanced, o.mode); assertNull(o.video)
        repeat(5) { o = a.step(sample(600_000.0)) }
        assertEquals(DataMode.High, o.mode); assertNull(o.video)
        repeat(5) { o = a.step(sample(600_000.0)) }
        assertEquals(DataMode.High, o.mode); assertEquals<VideoTier?>(VideoTier.P180, o.video)
    }

    @Test fun neverExceedsCeiling() {
        val rng = Random(42)
        val a = QualityAdaptor(DataMode.High, true)
        var ceiling = DataMode.High
        for (i in 0 until 2000) {
            if (i % 100 == 0) { ceiling = DataMode.entries.random(rng); a.setCeiling(ceiling) }
            val avail = if (rng.nextInt(10) == 0) null else rng.nextDouble(0.0, 800_000.0)
            val loss = if (rng.nextBoolean()) 0.0 else rng.nextDouble(0.0, 0.3)
            val o = a.step(sample(avail, loss))
            assertTrue(o.mode <= ceiling)
            o.video?.let { assertTrue(it <= VideoLadder.allowed(ceiling)) }
            assertEquals(o.video == null, o.videoBitrate == null)
        }
    }

    @Test fun videoNotWantedStaysOff() {
        val a = QualityAdaptor(DataMode.High, false)
        for (avail in listOf(600_000.0, 55_000.0, 20_000.0, 600_000.0)) {
            val o = a.step(sample(avail))
            assertNull(o.video); assertNotEquals(CallBanner.AudioOnly, o.banner)
        }
    }

    @Test fun raisingCeilingKeepsVideo() {
        val a = QualityAdaptor(DataMode.Balanced, true)
        assertEquals(VideoTier.P360, a.step(sample(600_000.0)).video)
        a.setCeiling(DataMode.High)
        val o = a.step(sample(600_000.0))
        assertNotNull(o.video); assertNotEquals(CallBanner.AudioOnly, o.banner); assertEquals(DataMode.High, o.mode)
    }

    @Test fun enablingVideoJumpsToBestFit() {
        val a = QualityAdaptor(DataMode.High, false)
        assertNull(a.step(sample(600_000.0)).video)
        a.setVideoWanted(true)
        val o = a.step(sample(600_000.0))
        assertEquals(VideoTier.P360, o.video); assertEquals(DataMode.High, o.mode)
        val b = QualityAdaptor(DataMode.High, false)
        b.step(sample(260_000.0))
        b.setVideoWanted(true)
        assertEquals(VideoTier.P270, b.step(sample(260_000.0)).video)
    }

    @Test fun nilAvailabilityHolds() {
        val a = QualityAdaptor(DataMode.High, false)
        a.step(sample(600_000.0))
        assertEquals(DataMode.UltraLow, a.step(sample(20_000.0)).mode)
        repeat(3) { a.step(sample(600_000.0)) }
        repeat(20) { assertEquals(DataMode.UltraLow, a.step(sample(null)).mode) }
        assertEquals(DataMode.UltraLow, a.step(sample(600_000.0)).mode)
        assertEquals(DataMode.DataSaver, a.step(sample(600_000.0)).mode)
    }

    @Test fun nilAvailabilityStillAppliesLoss() {
        val a = QualityAdaptor(DataMode.High, false)
        a.step(sample(null, 0.2))
        assertEquals(DataMode.Balanced, a.step(sample(null, 0.2)).mode)
    }

    @Test fun flappingAroundThresholdIsBounded() {
        val a = QualityAdaptor(DataMode.High, true)
        var last = a.step(sample(600_000.0))
        var changes = 0
        for (i in 0 until 200) {
            val o = a.step(sample(if (i % 2 == 0) 250_000.0 else 330_000.0))
            if (o.mode != last.mode || o.video != last.video) changes++
            last = o
        }
        assertTrue(changes <= 4, "changes=$changes")
    }

    // Capped estimate (the session caps the estimate at the level's wire budget)

    @Test fun capSaturationStepsBackUp() {
        val a = QualityAdaptor(DataMode.Balanced, videoWanted = false)
        a.step(sample(30_000.0))
        assertEquals(DataMode.UltraLow, a.currentMode)
        feedCapped(a, QualityAdaptor.GOOD_SAMPLES_TO_STEP_UP - 1)
        assertEquals(DataMode.UltraLow, a.currentMode)
        feedCapped(a, 1)
        assertEquals(DataMode.DataSaver, a.currentMode)
        feedCapped(a, QualityAdaptor.GOOD_SAMPLES_TO_STEP_UP)
        assertEquals(DataMode.Balanced, a.currentMode)
    }

    @Test fun capSaturationTurnsVideoBackOnAtTheLowestTier() {
        val a = QualityAdaptor(DataMode.High, videoWanted = true)
        settle(a)
        a.step(sample(50_000.0))
        assertNull(a.currentTier)
        repeat(20) { if (a.currentTier == null) feedCapped(a, 1) }
        assertEquals(DataMode.High, a.currentMode)
        assertEquals(VideoTier.P180, a.currentTier)
    }

    @Test fun capSaturationWithLossDoesNotStepUp() {
        val a = QualityAdaptor(DataMode.Balanced, videoWanted = false)
        a.step(sample(30_000.0))
        feedCapped(a, 30, loss = 0.05)
        assertEquals(DataMode.UltraLow, a.currentMode)
    }

    /** A step-up whose estimate is still under the new level's step-down line when the grace period ends. */
    private fun failAfterGrace(a: QualityAdaptor, avail: Double) {
        repeat(QualityAdaptor.STEP_UP_GRACE_SAMPLES) { a.step(sample(avail)) }
    }

    @Test fun slowlyRampingEstimateAfterAStepUpHolds() {
        val a = QualityAdaptor(DataMode.Balanced, videoWanted = false)
        a.step(sample(30_000.0))
        feedCapped(a, QualityAdaptor.GOOD_SAMPLES_TO_STEP_UP)
        assertEquals(DataMode.DataSaver, a.currentMode)
        // WebRTC ramps up over several seconds; Data saver's step-down line is 25.5k.
        for (est in listOf(22_000.0, 23_500.0, 25_000.0, 27_000.0, 30_000.0)) {
            a.step(MediaStats(availableOutgoingBitrate = est, bweCeiling = 30_000.0))
            assertEquals(DataMode.DataSaver, a.currentMode, "$est")
        }
        feedCapped(a, QualityAdaptor.GOOD_SAMPLES_TO_STEP_UP)
        assertEquals(DataMode.Balanced, a.currentMode) // the step-up held, so no hold-off
    }

    @Test fun lossDuringTheGracePeriodFallsBackAndHoldsOff() {
        val a = QualityAdaptor(DataMode.Balanced, videoWanted = false)
        a.step(sample(30_000.0))
        feedCapped(a, QualityAdaptor.GOOD_SAMPLES_TO_STEP_UP)
        assertEquals(DataMode.DataSaver, a.currentMode)
        feedCapped(a, 2, loss = 0.15) // two samples over the loss limit: down at once
        assertEquals(DataMode.UltraLow, a.currentMode)
        feedCapped(a, QualityAdaptor.STEP_UP_HOLD_OFF_SAMPLES + QualityAdaptor.GOOD_SAMPLES_TO_STEP_UP - 1)
        assertEquals(DataMode.UltraLow, a.currentMode)
        feedCapped(a, 1)
        assertEquals(DataMode.DataSaver, a.currentMode)
    }

    @Test fun failedStepUpHoldsOffAndBacksOff() {
        val a = QualityAdaptor(DataMode.Balanced, videoWanted = false)
        val up = QualityAdaptor.GOOD_SAMPLES_TO_STEP_UP
        val hold = QualityAdaptor.STEP_UP_HOLD_OFF_SAMPLES
        a.step(sample(30_000.0))
        feedCapped(a, up)
        assertEquals(DataMode.DataSaver, a.currentMode)
        failAfterGrace(a, 20_000.0) // the network cannot sustain it
        assertEquals(DataMode.UltraLow, a.currentMode)
        feedCapped(a, hold + up - 1)
        assertEquals(DataMode.UltraLow, a.currentMode)
        feedCapped(a, 1)
        assertEquals(DataMode.DataSaver, a.currentMode)
        failAfterGrace(a, 20_000.0) // fails again: the hold-off doubles
        feedCapped(a, 2 * hold + up - 1)
        assertEquals(DataMode.UltraLow, a.currentMode)
        feedCapped(a, 1)
        assertEquals(DataMode.DataSaver, a.currentMode)
        // A step-up that holds clears the back-off.
        feedCapped(a, up)
        assertEquals(DataMode.Balanced, a.currentMode)
        failAfterGrace(a, 40_000.0)
        assertEquals(DataMode.DataSaver, a.currentMode)
        feedCapped(a, hold + up)
        assertEquals(DataMode.Balanced, a.currentMode)
    }

    @Test fun estimateBelowTheCapIsNotSaturated() {
        val a = QualityAdaptor(DataMode.Balanced, videoWanted = false)
        a.step(sample(30_000.0))
        repeat(30) { a.step(MediaStats(availableOutgoingBitrate = 19_000.0, bweCeiling = 21_000.0)) }
        assertEquals(DataMode.UltraLow, a.currentMode)
    }

    @Test fun callStartCollapseIsNotAStepDown() {
        // iPhone, 1 s after answer: the first estimate is 75k. Video must stay on while the estimate ramps up.
        val a = QualityAdaptor(DataMode.High, true)
        var o = a.step(sample(75_000.0))
        assertEquals<VideoTier?>(VideoTier.P540, o.video); assertNull(o.banner)
        o = a.step(sample(211_000.0))
        assertEquals<VideoTier?>(VideoTier.P540, o.video)
        o = a.step(sample(347_000.0))
        assertEquals<VideoTier?>(VideoTier.P540, o.video); assertEquals(DataMode.High, o.mode)
        o = a.step(sample(800_000.0))
        assertEquals<VideoTier?>(VideoTier.P540, o.video); assertNull(o.banner)
    }

    @Test fun highStartsAtP540NotTheTopTier() {
        assertEquals<VideoTier?>(VideoTier.P540, QualityAdaptor(DataMode.High, true).currentTier)
        assertEquals<VideoTier?>(VideoTier.P360, QualityAdaptor(DataMode.Balanced, true).currentTier)
        assertEquals<VideoTier?>(VideoTier.P180, QualityAdaptor(DataMode.DataSaver, true).currentTier)
    }

    @Test fun videoOnMidCallStartsAtMostP360() {
        val a = QualityAdaptor(DataMode.High, false)
        a.setVideoWanted(true)
        assertEquals<VideoTier?>(VideoTier.P360, a.currentTier)
    }

    @Test fun startupEstimateStuckAt300kNeverGoesBelowTheStartTierInGrace() {
        val a = QualityAdaptor(DataMode.High, true)
        repeat(QualityAdaptor.STARTUP_GRACE_SAMPLES) {
            assertEquals<VideoTier?>(VideoTier.P540, a.step(sample(300_000.0)).video)
        }
    }

    @Test fun risingEstimateJumpsToTheTopTierWithinTheGrace() {
        val a = QualityAdaptor(DataMode.High, true)
        for (e in listOf(300_000.0, 700_000.0, 1_500_000.0, 2_800_000.0, 3_500_000.0)) a.step(sample(e))
        assertEquals<VideoTier?>(VideoTier.P1080, a.currentTier)
    }

    @Test fun afterTheGraceStepUpsAreOneRungAtATime() {
        val a = QualityAdaptor(DataMode.High, true)
        settle(a)
        repeat(QualityAdaptor.GOOD_SAMPLES_TO_STEP_UP) { a.step(sample(3_500_000.0)) }
        assertEquals<VideoTier?>(VideoTier.P720, a.currentTier)
    }

    @Test fun lossStillStepsDownDuringStartup() {
        val a = QualityAdaptor(DataMode.High, true)
        a.step(sample(75_000.0, 0.2))
        assertEquals<VideoTier?>(VideoTier.P360, a.step(sample(75_000.0, 0.2)).video)
    }

    @Test fun lowEstimateStepsDownAfterStartupGrace() {
        val a = QualityAdaptor(DataMode.High, true)
        repeat(QualityAdaptor.STARTUP_GRACE_SAMPLES) { a.step(sample(75_000.0)) }
        assertNotEquals<VideoTier?>(VideoTier.P1080, a.step(sample(75_000.0)).video)
    }

    @Test fun turningVideoOnGetsAGracePeriodToo() {
        val a = QualityAdaptor(DataMode.High, false)
        a.step(sample(600_000.0))
        a.setVideoWanted(true)
        assertNotNull(a.currentTier)
        assertNotNull(a.step(sample(75_000.0)).video)
    }

    @Test fun steadyEstimateAtTheNewCapHoldsTheTopTier() {
        // The estimate used to settle near 268k because the cap was ~300k total, under the top tier's need / 0.85.
        val a = QualityAdaptor(DataMode.High, true)
        settle(a)
        val total = cap(a)
        val need = AudioProfile.forMode(DataMode.High).wireBudget + VideoLadder.spec(VideoTier.P1080).minBps
        assertTrue(total * QualityAdaptor.STEP_DOWN_MARGIN >= need)
        feedCapped(a, 20)
        assertEquals<VideoTier?>(VideoTier.P1080, a.currentTier)
    }

    @Test fun steadyThreeAndAHalfMbpsReachesTheTopTier() {
        val a = QualityAdaptor(DataMode.High, true)
        settle(a)
        repeat(3) { a.step(sample(200_000.0)) } // a bad start: down to a low tier
        assertNotEquals<VideoTier?>(VideoTier.P1080, a.currentTier)
        repeat(80) { a.step(sample(3_500_000.0)) }
        assertEquals<VideoTier?>(VideoTier.P1080, a.currentTier)
    }

    @Test fun steady268kSettlesWithoutFlapping() {
        // The logged Mac: ~268k for 20+ s. It settles on the tier that fits and stays there.
        val a = QualityAdaptor(DataMode.High, true)
        var changes = 0
        var last = a.currentTier
        repeat(120) {
            a.step(sample(268_000.0))
            if (a.currentTier != last) { changes++; last = a.currentTier }
        }
        assertEquals<VideoTier?>(VideoTier.P270, a.currentTier)
        assertEquals(1, changes)
    }

    @Test fun stepsUpToTheTopTierFromAnEstimateAtTheNewCap() {
        val a = QualityAdaptor(DataMode.High, true)
        settle(a)
        repeat(4) { a.step(sample(200_000.0)) }
        assertTrue(a.currentTier == VideoTier.P270 || a.currentTier == VideoTier.P180)
        repeat(80) { a.step(sample(cap(a))) }
        assertEquals<VideoTier?>(VideoTier.P1080, a.currentTier)
    }

    @Test fun bweVideoCeilingMatchesTheiPhone() {
        assertEquals(0, VideoLadder.bweVideoCeiling(null, DataMode.High))
        assertEquals(4_500_000, VideoLadder.bweVideoCeiling(VideoTier.P180, DataMode.High))
        assertEquals(600_000, VideoLadder.bweVideoCeiling(VideoTier.P180, DataMode.Balanced))
        assertEquals(100_000, VideoLadder.bweVideoCeiling(VideoTier.P180, DataMode.DataSaver))
    }

    @Test fun bweCapLeavesRoomForTheTopTier() {
        for (mode in DataMode.entries) {
            val top = VideoLadder.spec(VideoLadder.allowed(mode))
            val audio = AudioProfile.forMode(mode).wireBudget
            val total = (audio + VideoLadder.bweVideoCeiling(VideoTier.P180, mode)).toDouble()
            assertTrue(total * QualityAdaptor.STEP_DOWN_MARGIN >= audio + top.minBps, "$mode holds")
            assertTrue(total >= (audio + top.minBps) * QualityAdaptor.STEP_UP_MARGIN, "$mode steps up")
        }
    }

    // The owner's "audio to video stays audio only": whatever the audio level was, turning video on starts video.

    @Test fun enablingVideoInAnAudioCallWithTheAudioCappedEstimateStartsVideo() {
        val a = QualityAdaptor(DataMode.High, false)
        a.step(MediaStats(availableOutgoingBitrate = 75_000.0, bweCeiling = 75_000.0))
        a.setVideoWanted(true)
        assertNotNull(a.currentTier); assertEquals(DataMode.High, a.currentMode)
        val o = a.step(MediaStats(availableOutgoingBitrate = 75_000.0, bweCeiling = 75_000.0))
        assertNotNull(o.video); assertNotEquals(CallBanner.AudioOnly, o.banner)
    }

    @Test fun enablingVideoAfterTheAudioModeDegradedStillStartsVideo() {
        val a = QualityAdaptor(DataMode.High, false)
        a.step(sample(600_000.0))
        assertEquals(DataMode.UltraLow, a.step(sample(20_000.0)).mode)
        a.setVideoWanted(true)
        assertEquals<VideoTier?>(VideoTier.P360, a.currentTier); assertEquals(DataMode.High, a.currentMode)
        repeat(QualityAdaptor.STARTUP_GRACE_SAMPLES - 1) { assertNotNull(a.step(sample(20_000.0)).video) }
    }

    @Test fun enablingVideoWithNoEstimateYetStartsVideo() {
        val a = QualityAdaptor(DataMode.High, false)
        a.setVideoWanted(true)
        assertNotNull(a.currentTier)
    }

    @Test fun enablingVideoStillStepsDownOnLoss() {
        val a = QualityAdaptor(DataMode.High, false)
        a.setVideoWanted(true)
        a.step(sample(600_000.0, 0.2))
        assertEquals<VideoTier?>(VideoTier.P270, a.step(sample(600_000.0, 0.2)).video)
    }
}
