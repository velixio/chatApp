import Testing
import Foundation
import AppCore
@testable import CallCore

private func sample(_ avail: Double?, loss: Double = 0, healthy: Bool = false) -> MediaStats {
    MediaStats(availableOutgoingBitrate: avail, roundTripTime: healthy ? 0.03 : nil, inboundLossFraction: loss,
               sendLimit: healthy ? "none" : nil, videoLossFraction: healthy ? 0 : nil, videoSending: healthy ? true : nil)
}

/// The estimate WebRTC reports while the session caps it at `cap` (the current level's ceiling): it sits at the cap.
/// No health stats unless `healthy` (no limit, no video loss, steady rtt): an audio-only call has none.
private func capped(_ cap: Int, loss: Double = 0, healthy: Bool = false) -> MediaStats {
    MediaStats(availableOutgoingBitrate: Double(cap), roundTripTime: healthy ? 0.03 : nil, inboundLossFraction: loss,
               bweCeiling: Double(cap), sendLimit: healthy ? "none" : nil,
               videoLossFraction: healthy ? 0 : nil, videoSending: healthy ? true : nil)
}

/// The session's estimator ceiling for the adaptor's current level (`MediaLogic.bweMaxBitrate`).
private func cap(_ a: QualityAdaptor) -> Int {
    MediaLogic.bweMaxBitrate(audioBitrate: AudioProfile.for(a.currentMode).maxAverageBitrate,
                             videoBitrate: MediaLogic.bweVideoCeiling(tier: a.currentTier, ceiling: .high))
}

/// Feeds `n` samples of the capped estimate at the adaptor's current ceiling.
private func feedCapped(_ a: inout QualityAdaptor, _ n: Int, loss: Double = 0) {
    for _ in 0..<n { _ = a.ingest(capped(cap(a), loss: loss)) }
}

/// Gets past the startup grace period with healthy samples.
private func settle(_ a: inout QualityAdaptor) {
    for _ in 0..<QualityAdaptor.startupGraceSamples { _ = a.ingest(sample(1_000_000)) }
}

private struct SeededRNG: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

@Suite struct QualityAdaptorTests {
    @Test func ladderBasics() {
        #expect(VideoLadder.allowed(ceiling: .high) == .p1080)
        #expect(VideoLadder.allowed(ceiling: .balanced) == .p360)
        #expect(VideoLadder.allowed(ceiling: .dataSaver) == .p180)
        #expect(VideoLadder.allowed(ceiling: .ultraLow) == .p180)
        #expect(VideoLadder.pick(budget: 300_000, maxTier: .p360)?.tier == .p360)
        #expect(VideoLadder.pick(budget: 300_000, maxTier: .p360)?.maxBitrate == 300_000)
        #expect(VideoLadder.pick(budget: 700_000, maxTier: .p360)?.maxBitrate == 600_000)
        #expect(VideoLadder.pick(budget: 3_000_000, maxTier: .p1080)?.tier == .p1080)
        #expect(VideoLadder.pick(budget: 150_000, maxTier: .p360)?.tier == .p270)
        #expect(VideoLadder.pick(budget: 150_000, maxTier: .p180)?.tier == .p180)
        #expect(VideoLadder.pick(budget: 30_000, maxTier: .p360) == nil)
        #expect(VideoLadder.pick(budget: 500_000, maxTier: nil) == nil)
        var s = CallSettings()
        #expect(!VideoLadder.startsOff(ceiling: .high, network: .mobile, settings: s))   // default: video on over mobile data
        s.videoOffOnMobile = true
        #expect(VideoLadder.startsOff(ceiling: .high, network: .mobile, settings: s))
        #expect(!VideoLadder.startsOff(ceiling: .high, network: .wifi, settings: s))
        s.videoOffOnMobile = false
        #expect(!VideoLadder.startsOff(ceiling: .high, network: .mobile, settings: s))
        #expect(VideoLadder.startsOff(ceiling: .dataSaver, network: .wifi, settings: s))
        #expect(VideoLadder.startsOff(ceiling: .ultraLow, network: .wifi, settings: s))
    }

    @Test func startsAtCeilingWithHeadroom() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: true)
        let o = a.ingest(sample(600_000))
        #expect(o.mode == .high && o.video == .p540 && o.quality == .good && o.banner == nil)
    }

    @Test func dropsVideoTierFirst() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: true)
        settle(&a)
        let o = a.ingest(sample(260_000))
        #expect(o.video == .p270 && o.banner == .videoLowered && o.mode == .high)
    }

    @Test func videoOffBelow60k() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: true)
        settle(&a)
        let o = a.ingest(sample(55_000))
        #expect(o.video == nil && o.videoBitrate == nil && o.banner == .audioOnly && o.mode == .dataSaver)
    }

    @Test func audioStepsDownLast() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: true)
        settle(&a)
        let o = a.ingest(sample(20_000))
        #expect(o.mode == .ultraLow && o.quality == .weak && o.video == nil)
    }

    @Test func lossStepsDownAfterTwoSamples() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: false)
        #expect(a.ingest(sample(600_000)).mode == .high)
        #expect(a.ingest(sample(600_000, loss: 0.15)).mode == .high)
        #expect(a.ingest(sample(600_000, loss: 0.15)).mode == .balanced)
    }

    @Test func nonConsecutiveLossDoesNotStepDown() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: false)
        _ = a.ingest(sample(600_000, loss: 0.15))
        _ = a.ingest(sample(600_000, loss: 0.0))
        #expect(a.ingest(sample(600_000, loss: 0.15)).mode == .high)
    }

    @Test func hysteresisUp() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: true)
        settle(&a)
        #expect(a.ingest(sample(20_000)).mode == .ultraLow)
        // Audio comes back one level per 5 good samples; video only after audio is at the ceiling.
        var lastOut = a.ingest(sample(600_000))
        for i in 1..<4 { // 4 good samples in total so far: no change
            lastOut = a.ingest(sample(600_000))
            #expect(lastOut.mode == .ultraLow, "sample \(i)")
        }
        lastOut = a.ingest(sample(600_000))
        #expect(lastOut.mode == .dataSaver && lastOut.video == nil)
        for _ in 0..<5 { lastOut = a.ingest(sample(600_000)) }
        #expect(lastOut.mode == .balanced && lastOut.video == nil)
        for _ in 0..<5 { lastOut = a.ingest(sample(600_000)) }
        #expect(lastOut.mode == .high && lastOut.video == nil)
        for _ in 0..<5 { lastOut = a.ingest(sample(600_000)) }
        #expect(lastOut.mode == .high && lastOut.video == .p180)
    }

    @Test func neverExceedsCeiling() {
        var rng = SeededRNG(state: 42)
        var a = QualityAdaptor(ceiling: .high, videoWanted: true)
        var ceiling = DataMode.high
        for i in 0..<2000 {
            if i % 100 == 0 {
                ceiling = DataMode.allCases.randomElement(using: &rng)!
                a.setCeiling(ceiling)
            }
            let avail: Double? = Int.random(in: 0..<10, using: &rng) == 0 ? nil : Double.random(in: 0...800_000, using: &rng)
            let loss = Bool.random(using: &rng) ? 0 : Double.random(in: 0...0.3, using: &rng)
            let o = a.ingest(sample(avail, loss: loss))
            #expect(o.mode <= ceiling)
            if let v = o.video { #expect(v <= VideoLadder.allowed(ceiling: ceiling)!) }
            #expect((o.video == nil) == (o.videoBitrate == nil))
        }
    }

    @Test func videoNotWantedStaysOff() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: false)
        for avail in [600_000.0, 55_000, 20_000, 600_000] {
            let o = a.ingest(sample(avail))
            #expect(o.video == nil && o.banner != .audioOnly)
        }
    }

    @Test func raisingCeilingKeepsVideo() {
        var a = QualityAdaptor(ceiling: .balanced, videoWanted: true)
        #expect(a.ingest(sample(600_000)).video == .p360)
        a.setCeiling(.high)
        let o = a.ingest(sample(600_000))
        #expect(o.video != nil && o.banner != .audioOnly && o.mode == .high)
    }

    @Test func enablingVideoJumpsToBestFit() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: false)
        #expect(a.ingest(sample(600_000)).video == nil)
        a.setVideoWanted(true)
        let o = a.ingest(sample(600_000))
        #expect(o.video == .p360 && o.mode == .high)

        var b = QualityAdaptor(ceiling: .high, videoWanted: false)
        _ = b.ingest(sample(260_000))
        b.setVideoWanted(true)
        #expect(b.ingest(sample(260_000)).video == .p270)
    }

    @Test func enablingVideoFromAudioOnlyWorksUnderAudioBudgetCap() {
        // During an audio call the estimate is capped at the audio budget (75 kbps in high mode).
        var a = QualityAdaptor(ceiling: .high, videoWanted: false)
        for _ in 0..<3 { _ = a.ingest(capped(cap(a))) }
        #expect(a.currentTier == nil)
        a.setVideoWanted(true)
        #expect(a.currentTier == .p360 && a.currentMode == .high)
        // The cap is still 75k for the next sample: the grace period keeps video on.
        let o = a.ingest(MediaStats(availableOutgoingBitrate: 75_000, inboundLossFraction: 0, bweCeiling: 75_000))
        #expect(o.video == .p360)
    }

    @Test func enablingVideoUnderCapStepsDownOnLoss() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: false)
        a.setVideoWanted(true)
        #expect(a.currentTier == .p360)
        _ = a.ingest(sample(75_000, loss: 0.3))
        #expect(a.ingest(sample(75_000, loss: 0.3)).video == .p270)
    }

    @Test func nilAvailabilityHolds() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: false)
        _ = a.ingest(sample(600_000))
        #expect(a.ingest(sample(20_000)).mode == .ultraLow)
        for _ in 0..<3 { _ = a.ingest(sample(600_000)) }          // 3 good samples
        for _ in 0..<20 { #expect(a.ingest(sample(nil)).mode == .ultraLow) }  // nil neither counts nor resets
        #expect(a.ingest(sample(600_000)).mode == .ultraLow)       // 4th good
        #expect(a.ingest(sample(600_000)).mode == .dataSaver)      // 5th good
    }

    @Test func nilAvailabilityStillAppliesLoss() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: false)
        _ = a.ingest(sample(nil, loss: 0.2))
        #expect(a.ingest(sample(nil, loss: 0.2)).mode == .balanced)
    }

    @Test func flappingAroundThresholdIsBounded() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: true)
        var last = a.ingest(sample(600_000))
        var changes = 0
        for i in 0..<200 {
            let o = a.ingest(sample(i % 2 == 0 ? 250_000 : 330_000))
            if o.mode != last.mode || o.video != last.video { changes += 1 }
            last = o
        }
        #expect(changes <= 4)
    }

    // MARK: capped estimate (the session caps the estimate at the level's wire budget)

    @Test func capSaturationStepsBackUp() {
        var a = QualityAdaptor(ceiling: .balanced, videoWanted: false)
        _ = a.ingest(sample(30_000))
        #expect(a.currentMode == .ultraLow)
        feedCapped(&a, QualityAdaptor.goodSamplesToStepUp - 1)
        #expect(a.currentMode == .ultraLow)
        feedCapped(&a, 1)
        #expect(a.currentMode == .dataSaver)
        feedCapped(&a, QualityAdaptor.goodSamplesToStepUp)
        #expect(a.currentMode == .balanced)
    }

    @Test func capSaturationTurnsVideoBackOnAtTheLowestTier() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: true)
        settle(&a)
        _ = a.ingest(sample(50_000))
        #expect(a.currentTier == nil)
        for _ in 0..<20 where a.currentTier == nil { feedCapped(&a, 1) }
        #expect(a.currentMode == .high)
        #expect(a.currentTier == .p180)
    }

    /// Audio-only recovery keeps the old rule: the estimate sits at the audio budget, with no video stats at all.
    @Test(arguments: [DataMode.high, .balanced, .dataSaver])
    func videoComesBackFromAudioOnlyWithoutVideoStats(ceiling: DataMode) {
        var a = QualityAdaptor(ceiling: ceiling, videoWanted: true)
        settle(&a)
        _ = a.ingest(sample(50_000))
        #expect(a.currentTier == nil)
        var sinceChange = 0, worstWait = 0
        var level = (a.currentMode, a.currentTier)
        while a.currentTier == nil, sinceChange < 30 {
            sinceChange += 1
            let cap = MediaLogic.bweMaxBitrate(audioBitrate: AudioProfile.for(a.currentMode).maxAverageBitrate)
            _ = a.ingest(MediaStats(availableOutgoingBitrate: Double(cap), bweCeiling: Double(cap)))
            if (a.currentMode, a.currentTier) != level {
                level = (a.currentMode, a.currentTier); worstWait = max(worstWait, sinceChange); sinceChange = 0
            }
        }
        #expect(a.currentTier != nil)
        #expect(worstWait <= QualityAdaptor.goodSamplesToStepUp)   // every step takes the old 5 good samples (10 s)
    }

    @Test func capSaturationWithLossDoesNotStepUp() {
        var a = QualityAdaptor(ceiling: .balanced, videoWanted: false)
        _ = a.ingest(sample(30_000))
        feedCapped(&a, 30, loss: 0.05)
        #expect(a.currentMode == .ultraLow)
    }

    /// A step-up whose estimate is still under the new level's step-down line when the grace period ends.
    private func failAfterGrace(_ a: inout QualityAdaptor, _ avail: Double) {
        for _ in 0..<QualityAdaptor.stepUpGraceSamples { _ = a.ingest(sample(avail)) }
    }

    @Test func slowlyRampingEstimateAfterAStepUpHolds() {
        var a = QualityAdaptor(ceiling: .balanced, videoWanted: false)
        _ = a.ingest(sample(30_000))
        feedCapped(&a, QualityAdaptor.goodSamplesToStepUp)
        #expect(a.currentMode == .dataSaver)
        // WebRTC ramps up over several seconds; Data saver's step-down line is 25.5k.
        for est in [22_000.0, 23_500, 25_000, 27_000, 30_000] {
            _ = a.ingest(MediaStats(availableOutgoingBitrate: est, bweCeiling: 30_000))
            #expect(a.currentMode == .dataSaver, "\(est)")
        }
        feedCapped(&a, QualityAdaptor.goodSamplesToStepUp)
        #expect(a.currentMode == .balanced)   // the step-up held, so no hold-off
    }

    @Test func lossDuringTheGracePeriodFallsBackAndHoldsOff() {
        var a = QualityAdaptor(ceiling: .balanced, videoWanted: false)
        _ = a.ingest(sample(30_000))
        feedCapped(&a, QualityAdaptor.goodSamplesToStepUp)
        #expect(a.currentMode == .dataSaver)
        feedCapped(&a, 2, loss: 0.15)   // two samples over the loss limit: down at once
        #expect(a.currentMode == .ultraLow)
        feedCapped(&a, QualityAdaptor.stepUpHoldOffSamples + QualityAdaptor.goodSamplesToStepUp - 1)
        #expect(a.currentMode == .ultraLow)
        feedCapped(&a, 1)
        #expect(a.currentMode == .dataSaver)
    }

    @Test func failedStepUpHoldsOffAndBacksOff() {
        var a = QualityAdaptor(ceiling: .balanced, videoWanted: false)
        let up = QualityAdaptor.goodSamplesToStepUp, hold = QualityAdaptor.stepUpHoldOffSamples
        _ = a.ingest(sample(30_000))
        feedCapped(&a, up)
        #expect(a.currentMode == .dataSaver)
        failAfterGrace(&a, 20_000)   // the network cannot sustain it
        #expect(a.currentMode == .ultraLow)
        feedCapped(&a, hold + up - 1)
        #expect(a.currentMode == .ultraLow)
        feedCapped(&a, 1)
        #expect(a.currentMode == .dataSaver)
        failAfterGrace(&a, 20_000)   // fails again: the hold-off doubles
        feedCapped(&a, 2 * hold + up - 1)
        #expect(a.currentMode == .ultraLow)
        feedCapped(&a, 1)
        #expect(a.currentMode == .dataSaver)
        // A step-up that holds clears the back-off.
        feedCapped(&a, up)
        #expect(a.currentMode == .balanced)
        failAfterGrace(&a, 40_000)
        #expect(a.currentMode == .dataSaver)
        feedCapped(&a, hold + up)
        #expect(a.currentMode == .balanced)
    }

    @Test func estimateBelowTheCapIsNotSaturated() {
        var a = QualityAdaptor(ceiling: .balanced, videoWanted: false)
        _ = a.ingest(sample(30_000))
        for _ in 0..<30 { _ = a.ingest(MediaStats(availableOutgoingBitrate: 19_000, bweCeiling: 21_000)) }
        #expect(a.currentMode == .ultraLow)
    }

    @Test func videoWantedAtHighStepsUpWhenEstimateRisesPastNextTier() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: true)
        // The start tier p540 fits 900k and is held.
        for _ in 0..<3 { _ = a.ingest(sample(160_000)) }
        for _ in 0..<60 { _ = a.ingest(sample(900_000)) }
        #expect(a.currentTier == .p540)
    }

    @Test func callStartCollapseIsNotAStepDown() {
        // iPhone, 1 s after answer: the first estimate is 75k. Video must stay on while the estimate ramps up.
        var a = QualityAdaptor(ceiling: .high, videoWanted: true)
        var o = a.ingest(sample(75_000))
        #expect(o.video == .p540 && o.banner == nil)
        o = a.ingest(sample(211_000))
        #expect(o.video == .p540)
        o = a.ingest(sample(347_000))
        #expect(o.video == .p540 && o.mode == .high)
        o = a.ingest(sample(500_000))
        #expect(o.video == .p540 && o.banner == nil)
    }

    @Test func highStartsAtP540NotTheTopTier() {
        #expect(QualityAdaptor(ceiling: .high, videoWanted: true).currentTier == .p540)
        #expect(QualityAdaptor(ceiling: .balanced, videoWanted: true).currentTier == .p360)
        #expect(QualityAdaptor(ceiling: .dataSaver, videoWanted: true).currentTier == .p180)
    }

    @Test func videoOnMidCallStartsAtMostP360() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: false)
        a.setVideoWanted(true)
        #expect(a.currentTier == .p360)
    }

    @Test func startupEstimateStuckAt300kNeverGoesBelowTheStartTierInGrace() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: true)
        for _ in 0..<QualityAdaptor.startupGraceSamples {
            #expect(a.ingest(sample(300_000)).video == .p540)
        }
    }

    @Test func risingEstimateJumpsOneTierWithinTheGrace() {
        // 300k to 3.5M over 10 s (five samples, 2 s apart): after 3 s of sent video the jump is one tier (rule 1), then
        // the 10 s hold-off (rule 4) and the 20 s for p1080 (rule 5) apply.
        var a = QualityAdaptor(ceiling: .high, videoWanted: true)
        for e in [300_000.0, 700_000, 1_500_000, 2_800_000, 3_500_000] { _ = a.ingest(sample(e, healthy: true)) }
        #expect(a.currentTier == .p720)
    }

    @Test func afterTheGraceStepUpsAreOneRungAtATime() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: true)
        settle(&a)
        for _ in 0..<QualityAdaptor.goodSamplesToStepUp { _ = a.ingest(sample(3_500_000)) }
        #expect(a.currentTier == .p720)
    }

    @Test func lossStillStepsDownDuringStartup() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: true)
        _ = a.ingest(sample(75_000, loss: 0.2))
        let o = a.ingest(sample(75_000, loss: 0.2))
        #expect(o.video == .p360)
    }

    @Test func lowEstimateStepsDownAfterStartupGrace() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: true)
        for _ in 0..<QualityAdaptor.startupGraceSamples { _ = a.ingest(sample(75_000)) }
        #expect(a.ingest(sample(75_000)).video != .p1080)
    }

    @Test func turningVideoOnGetsAGracePeriodToo() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: false)
        _ = a.ingest(sample(600_000))
        a.setVideoWanted(true)
        #expect(a.currentTier != nil)
        #expect(a.ingest(sample(75_000)).video != nil)
    }

    @Test func steadyEstimateAtTheNewCapHoldsTheTopTier() {
        // The estimate used to settle near 268k because the cap was ~300k total, under the top tier's need / 0.85.
        var a = QualityAdaptor(ceiling: .high, videoWanted: true)
        settle(&a)
        let total = Double(cap(a))
        let need = Double(AudioProfile.for(.high).wireBudget + VideoLadder.spec(.p1080).minBps)
        #expect(total * QualityAdaptor.stepDownMargin >= need)
        for _ in 0..<40 { _ = a.ingest(capped(Int(total), healthy: true)) }
        #expect(a.currentTier == .p1080)
    }

    @Test func steadyThreeAndAHalfMbpsReachesTheTopTier() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: true)
        settle(&a)
        for _ in 0..<3 { _ = a.ingest(sample(200_000)) }   // a bad start: down to a low tier
        #expect(a.currentTier != .p1080)
        for _ in 0..<80 { _ = a.ingest(sample(3_500_000, healthy: true)) }
        #expect(a.currentTier == .p1080)
    }

    @Test func steady268kSettlesWithoutFlapping() {
        // The logged Mac: ~268k for 20+ s. It settles on the tier that fits and stays there.
        var a = QualityAdaptor(ceiling: .high, videoWanted: true)
        var changes = 0
        var last = a.currentTier
        for _ in 0..<120 {
            _ = a.ingest(sample(268_000))
            if a.currentTier != last { changes += 1; last = a.currentTier }
        }
        #expect(a.currentTier == .p270)
        #expect(changes == 1)
    }

    @Test func stepsUpToTheTopTierFromAnEstimateAtTheNewCap() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: true)
        settle(&a)
        for _ in 0..<4 { _ = a.ingest(sample(200_000)) }
        #expect(a.currentTier == .p270 || a.currentTier == .p180)
        for _ in 0..<80 { _ = a.ingest(capped(cap(a), healthy: true)) }   // a capped estimate steps up only on a healthy link
        #expect(a.currentTier == .p1080)
    }

    // The owner's "audio to video stays audio only": whatever the audio level was, turning video on starts video.

    @Test func enablingVideoInAnAudioCallWithTheAudioCappedEstimateStartsVideo() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: false)
        _ = a.ingest(MediaStats(availableOutgoingBitrate: 75_000, bweCeiling: 75_000))
        a.setVideoWanted(true)
        #expect(a.currentTier != nil && a.currentMode == .high)
        let o = a.ingest(MediaStats(availableOutgoingBitrate: 75_000, bweCeiling: 75_000))
        #expect(o.video != nil && o.banner != .audioOnly)
    }

    @Test func enablingVideoAfterTheAudioModeDegradedStillStartsVideo() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: false)
        _ = a.ingest(sample(600_000))
        #expect(a.ingest(sample(20_000)).mode == .ultraLow)
        a.setVideoWanted(true)
        #expect(a.currentTier == .p360 && a.currentMode == .high)
        for _ in 0..<QualityAdaptor.startupGraceSamples - 1 {
            #expect(a.ingest(sample(20_000)).video != nil)
        }
    }

    @Test func enablingVideoWithNoEstimateYetStartsVideo() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: false)
        a.setVideoWanted(true)
        #expect(a.currentTier != nil)
    }

    @Test func enablingVideoStillStepsDownOnLoss() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: false)
        a.setVideoWanted(true)
        _ = a.ingest(sample(600_000, loss: 0.2))
        #expect(a.ingest(sample(600_000, loss: 0.2)).video == .p270)
    }
}
