import Testing
import Foundation
import AppCore
@testable import CallCore

/// A sample with every health field present. `capAt` makes the estimate sit at the session's cap.
private func stat(_ avail: Double?, sending: Bool? = true, limit: String? = "none", loss: Double? = 0,
                  rtt: Double? = 0.03, audioLoss: Double = 0, capAt: Double? = nil) -> MediaStats {
    MediaStats(availableOutgoingBitrate: avail, roundTripTime: rtt, inboundLossFraction: audioLoss, bweCeiling: capAt,
               sendLimit: limit, videoLossFraction: loss, videoSending: sending)
}

private let tenSeconds = SamplePeriod.samples(10), twentySeconds = SamplePeriod.samples(20)
private let sixtySeconds = SamplePeriod.samples(60), threeSeconds = SamplePeriod.samples(3)

private func cap(_ a: QualityAdaptor) -> Double {
    Double(MediaLogic.bweMaxBitrate(audioBitrate: AudioProfile.for(a.currentMode).maxAverageBitrate,
                                    videoBitrate: MediaLogic.bweVideoCeiling(tier: a.currentTier, ceiling: .high)))
}

/// An adaptor past its startup grace at p540, ceiling high.
private func settled() -> QualityAdaptor {
    var a = QualityAdaptor(ceiling: .high, videoWanted: true)
    for _ in 0..<QualityAdaptor.startupGraceSamples { _ = a.ingest(MediaStats(availableOutgoingBitrate: 900_000)) }   // no health fields yet
    return a
}

@Suite struct QualityStepsTests {
    @Test func samplePeriodConversion() {
        #expect(SamplePeriod.seconds == 2)
        let n: [Int] = [threeSeconds, tenSeconds, twentySeconds, sixtySeconds]
        #expect(n == [2, 5, 10, 30])
    }

    // Rule 1
    @Test func noStartupJumpBeforeVideoIsSent() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: true)
        for _ in 0..<(QualityAdaptor.goodSamplesToStepUp - 1) { _ = a.ingest(stat(2_520_000, sending: false)) }
        #expect(a.currentTier == .p540)
        var b = QualityAdaptor(ceiling: .high, videoWanted: true)
        _ = b.ingest(MediaStats(availableOutgoingBitrate: 2_520_000))   // nothing reported: not met
        #expect(b.currentTier == .p540)
    }

    @Test func startupJumpAfterThreeSecondsOneTierAtATime() {
        // The first sample with sent video may cover only part of a period: 3 s needs that sample plus 2 more.
        #expect(QualityAdaptor.startupJumpSamples == 3)
        var a = QualityAdaptor(ceiling: .high, videoWanted: true)
        for _ in 0..<2 {
            let out = a.ingest(stat(4_000_000))
            #expect(a.currentTier == .p540 && out.change == nil)
        }
        let out = a.ingest(stat(4_000_000))                            // the third sample: at least 4 s of video
        #expect(a.currentTier == .p720)                                // one tier, not p1080
        #expect(out.change == TierChange(from: .p540, to: .p720, reason: .startup))
    }

    // Rule 2
    @Test func cappedEstimateAloneIsNotRoom() {
        var a = settled()
        for _ in 0..<5 { _ = a.ingest(MediaStats(availableOutgoingBitrate: cap(a), bweCeiling: cap(a))) }
        #expect(a.currentTier == .p540)
        // Within 2% of the cap counts as capped too.
        for _ in 0..<5 { _ = a.ingest(MediaStats(availableOutgoingBitrate: cap(a) * 0.985, bweCeiling: cap(a))) }
        #expect(a.currentTier == .p540)
    }

    @Test func cappedEstimateStepsUpAfterTenHealthySeconds() {
        var a = settled()
        for i in 1...tenSeconds {
            let out = a.ingest(stat(cap(a), capAt: cap(a)))
            #expect((a.currentTier == .p720) == (i == tenSeconds))
            if i == tenSeconds { #expect(out.change?.reason == .cap) }
        }
    }

    @Test func eachMissingConditionBlocksCappedStepUp() {
        let cases: [(String, MediaStats)] = [
            ("limit", stat(4_575_000, limit: "bandwidth", capAt: 4_575_000)),
            ("limit missing", stat(4_575_000, limit: nil, capAt: 4_575_000)),
            ("loss", stat(4_575_000, loss: 0.02, capAt: 4_575_000)),
            ("loss missing", stat(4_575_000, loss: nil, capAt: 4_575_000)),
            ("rtt missing", stat(4_575_000, rtt: nil, capAt: 4_575_000)),
        ]
        for (name, s) in cases {
            var a = settled()
            for _ in 0..<(SamplePeriod.samples(QualityAdaptor.blindSeconds) - QualityAdaptor.startupGraceSamples - 2) { _ = a.ingest(s) }
            #expect(a.currentTier == .p540, Comment(rawValue: name))
        }
    }

    @Test func risingRttBlocksStepUp() {
        var d = settled()
        for i in 0..<(tenSeconds * 3) { _ = d.ingest(stat(4_575_000, rtt: i % 2 == 0 ? 0.01 : 0.05, capAt: 4_575_000)) }
        #expect(d.currentTier == .p540)   // every other sample is far above 1.25 x the median: never 5 in a row
    }

    // Safety net: loss, rtt or the encoder limit never reported
    @Test func missingLossAndRttFallBackToTheEstimateAfterThirtySeconds() {
        let blindSamples = SamplePeriod.samples(QualityAdaptor.blindSeconds)
        func blindCapped(_ a: QualityAdaptor) -> MediaStats { stat(cap(a), limit: "none", loss: nil, rtt: nil, capAt: cap(a)) }
        var a = settled()                                    // 5 samples without loss or rtt already
        for _ in 0..<(blindSamples - QualityAdaptor.startupGraceSamples - 1) { _ = a.ingest(blindCapped(a)) }
        #expect(a.currentTier == .p540)                      // under 30 s: still waiting for health
        var n = 0
        while a.currentTier == .p540, n < 40 { n += 1; _ = a.ingest(blindCapped(a)) }
        #expect(a.currentTier == .p720 && n == QualityAdaptor.goodSamplesToStepUp)   // at 30 s the estimate rule starts
        // Rule 4 still holds afterwards: nothing in the next 10 s.
        for _ in 0..<(tenSeconds - 1) { _ = a.ingest(blindCapped(a)) }
        #expect(a.currentTier == .p720)
        // Loss reported but rtt missing is blind too.
        var c = settled()
        for _ in 0..<(blindSamples + tenSeconds) { _ = c.ingest(stat(cap(c), limit: "none", loss: 0, rtt: nil, capAt: cap(c))) }
        #expect(c.currentTier != .p540)
        // Reported but bad: no fallback.
        var d = settled()
        for _ in 0..<(blindSamples * 3) { _ = d.ingest(stat(4_575_000, limit: "bandwidth", capAt: 4_575_000)) }
        #expect(d.currentTier == .p540)
    }

    @Test func missingLimitFallsBackAndClimbsToP1080() {
        var a = settled()
        var seen: [VideoTier] = []
        for _ in 0..<120 {
            _ = a.ingest(stat(cap(a), limit: nil, loss: 0, rtt: 0.03, capAt: cap(a)))
            if let t = a.currentTier, seen.last != t { seen.append(t) }
        }
        #expect(seen == [.p540, .p720, .p1080])
    }

    @Test func onlySamplesWithSentVideoCountTowardsTheSafetyNet() {
        var a = settled()
        for _ in 0..<60 { _ = a.ingest(stat(cap(a), sending: false, limit: nil, loss: nil, rtt: nil, capAt: cap(a))) }
        #expect(a.currentTier == .p540)
    }

    @Test func oneCompleteSampleDoesNotLeaveTheSafetyNet() {
        let almost = SamplePeriod.samples(QualityAdaptor.blindSeconds) - QualityAdaptor.startupGraceSamples - 1
        func blindCapped(_ a: QualityAdaptor) -> MediaStats { stat(cap(a), limit: "none", loss: nil, rtt: nil, capAt: cap(a)) }
        // One complete (but not healthy) sample in the gap: the gap is not reset, the fallback comes on time.
        var a = settled()
        for _ in 0..<almost { _ = a.ingest(blindCapped(a)) }
        _ = a.ingest(stat(cap(a), limit: "bandwidth", loss: 0, rtt: 0.03, capAt: cap(a)))
        for _ in 0..<QualityAdaptor.goodSamplesToStepUp { _ = a.ingest(blindCapped(a)) }
        #expect(a.currentTier == .p720)
        // Three complete samples in a row do reset it: the wait starts over.
        var b = settled()
        for _ in 0..<almost { _ = b.ingest(blindCapped(b)) }
        for _ in 0..<QualityAdaptor.completeSamplesToLeaveSafetyNet {
            _ = b.ingest(stat(cap(b), limit: "bandwidth", loss: 0, rtt: 0.03, capAt: cap(b)))
        }
        for _ in 0..<almost { _ = b.ingest(blindCapped(b)) }
        #expect(b.currentTier == .p540)
    }

    // Rule 3
    @Test func healthyLinkStepsUpBelowTheMargin() {
        var a = settled()
        // p720 needs 1.275 Mbps; 1.3 x that is 1.66 Mbps. 1.356 Mbps is between.
        for i in 1...tenSeconds {
            let out = a.ingest(stat(1_356_000))
            #expect((a.currentTier == .p720) == (i == tenSeconds))
            if i == tenSeconds { #expect(out.change?.reason == .healthy) }
        }
        var b = settled()   // below the next tier's minimum: no step
        for _ in 0..<(tenSeconds * 3) { _ = b.ingest(stat(1_200_000)) }
        #expect(b.currentTier == .p540)
    }

    @Test func estimateAboveMarginStepsAfterFiveGoodSamplesWithoutHealthFields() {
        var a = settled()
        for _ in 0..<tenSeconds { _ = a.ingest(MediaStats(availableOutgoingBitrate: 2_000_000)) }
        #expect(a.currentTier == .p720)
    }

    // Rule 4
    @Test func holdOffAfterStepUp() {
        var a = settled()
        for _ in 0..<tenSeconds { _ = a.ingest(stat(1_356_000)) }
        #expect(a.currentTier == .p720)
        // Even a p1080-worthy estimate waits: nothing in the 10 s after the step.
        for _ in 0..<(tenSeconds - 1) { _ = a.ingest(stat(5_000_000, capAt: 5_000_000)) }
        #expect(a.currentTier == .p720)
    }

    @Test func stepDownWithinTwentySecondsBlocksTheTierForSixtySeconds() {
        var a = settled()
        for _ in 0..<tenSeconds { _ = a.ingest(stat(1_356_000)) }
        #expect(a.currentTier == .p720)
        // Loss two samples running steps down 4 s after the step.
        for _ in 0..<2 { _ = a.ingest(stat(1_356_000, audioLoss: 0.2)) }
        #expect(a.currentTier == .p540)
        // Healthy again: the tier stays blocked for 60 s, however healthy.
        for _ in 0..<(sixtySeconds - 3) { _ = a.ingest(stat(1_356_000)) }
        #expect(a.currentTier == .p540)
        for _ in 0..<(tenSeconds * 2) { _ = a.ingest(stat(1_356_000)) }
        #expect(a.currentTier == .p720)
    }

    @Test func failedStartupJumpStartsAHoldOff() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: true)
        for _ in 0..<3 { _ = a.ingest(stat(4_000_000)) }
        #expect(a.currentTier == .p720)
        for _ in 0..<2 { _ = a.ingest(stat(4_000_000, audioLoss: 0.2)) }
        #expect(a.currentTier == .p540)
        for _ in 0..<(QualityAdaptor.stepUpHoldOffSamples - 1) { _ = a.ingest(stat(4_000_000)) }
        #expect(a.currentTier == .p540)
    }

    // Rule 5
    @Test func p1080NeedsTwentyHealthySeconds() {
        var a = settled()
        for _ in 0..<tenSeconds { _ = a.ingest(stat(2_000_000)) }
        #expect(a.currentTier == .p720)
        for i in 1...twentySeconds {
            _ = a.ingest(stat(4_575_000, capAt: 4_575_000))
            #expect((a.currentTier == .p1080) == (i == twentySeconds))
        }
        // A good-looking estimate without the health conditions is not enough either.
        var b = settled()
        for _ in 0..<tenSeconds { _ = b.ingest(stat(2_000_000)) }
        for _ in 0..<(twentySeconds * 3) { _ = b.ingest(stat(4_000_000, limit: "bandwidth")) }
        #expect(b.currentTier == .p720)
    }

    // Rule 6
    @Test func stepDownRulesUnchanged() {
        var a = settled()
        let out = a.ingest(stat(300_000))
        #expect(a.currentTier == .p270 && out.change == TierChange(from: .p540, to: .p270, reason: .estimate))
        var b = settled()
        let lim = b.ingest(stat(300_000, limit: "bandwidth"))
        #expect(lim.change?.reason == .limit)
    }

    @Test func changesByTheUserAndTheCeilingAreLoggedWithAReason() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: true)
        #expect(a.setCeiling(.balanced) == TierChange(from: .p540, to: .p360, reason: .clamp))   // p360 tops Balanced
        #expect(a.setCeiling(.high) == nil)                      // raising keeps the running tier
        #expect(a.setVideoWanted(false) == TierChange(from: .p360, to: nil, reason: .user))
        #expect(a.setVideoWanted(true)?.reason == .user)
    }

    // The 10:54 call (0.4.14, Wi-Fi), as estimates per 2 s sample.
    @Test func replayOfTheOwnersCall() {
        var a = QualityAdaptor(ceiling: .high, videoWanted: true)
        var changes: [TierChange] = []
        var tick = 0
        var at: [VideoTier: Int] = [:]
        func feed(_ s: MediaStats) {
            tick += 1
            if let c = a.ingest(s).change { changes.append(c); if let t = c.to { at[t] = tick } }
        }
        // 2.52 Mbps before any media was sent: no jump.
        feed(stat(2_520_000, sending: false, limit: nil, loss: nil, rtt: nil))
        #expect(a.currentTier == .p540)
        // Then 0.53 Mbps while the video starts, up to ~1.03 Mbps at sample 5.
        for e in [530_000.0, 600_000, 800_000, 1_030_000] { feed(stat(e, rtt: 0.03)) }
        #expect(a.currentTier == .p540)
        #expect(changes.isEmpty)           // no p720 and so no p720 -> p540 fallback
        // 1.356 Mbps for a minute while the quiet picture sends 300-650 kbps, no limit, no loss.
        for _ in 0..<sixtySeconds { feed(stat(1_356_000, rtt: 0.03)) }
        #expect(changes == [TierChange(from: .p540, to: .p720, reason: .healthy)])
        #expect(at[.p720]! - 5 <= tenSeconds)       // within 10 s of healthy samples
        // The estimate pins at 4,575,000 after the cap is raised. A capped estimate alone (no health data, under 30 s)
        // is no room, so no p1080 from it.
        var capOnly = a
        for _ in 0..<tenSeconds { _ = capOnly.ingest(MediaStats(availableOutgoingBitrate: 4_575_000, bweCeiling: 4_575_000)) }
        #expect(capOnly.currentTier == .p720)
        // With health, p1080 comes after 20 s of it at p720, not before.
        while a.currentTier == .p720, tick < 500 { feed(stat(4_575_000, rtt: 0.03, capAt: 4_575_000)) }
        #expect(at[.p1080]! - at[.p720]! >= twentySeconds)
        #expect(changes.last == TierChange(from: .p720, to: .p1080, reason: .cap))
        #expect(!changes.contains { $0.from == .p720 && $0.to == .p540 })
    }
}
