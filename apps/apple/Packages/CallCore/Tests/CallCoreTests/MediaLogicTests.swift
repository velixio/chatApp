import XCTest
import AppCore
@testable import CallCore

final class MediaLogicTests: XCTestCase {
    func testIceStateMapping() {
        XCTAssertEqual(MediaLogic.iceState(fromRTCRaw: 2), .connected)
        XCTAssertEqual(MediaLogic.iceState(fromRTCRaw: 4), .failed)
        XCTAssertEqual(MediaLogic.iceState(fromRTCRaw: 5), .disconnected)
        XCTAssertNil(MediaLogic.iceState(fromRTCRaw: 7))
    }

    func testIceStateMappingIsComplete() {
        let want: [IceState] = [.new, .checking, .connected, .completed, .failed, .disconnected, .closed]
        XCTAssertEqual((0...6).compactMap { MediaLogic.iceState(fromRTCRaw: $0) }, want)
    }

    /// The video ladder (owner 2026-12-08: High streams up to 720p): 100k / 200k / 600k / 1.2M / 2.5M, never above
    /// what the ceiling allows.
    func testVideoCapsMatchLadderAndCeiling() {
        XCTAssertEqual(MediaLogic.videoParameters(.p180).maxBitrate, 100_000)
        XCTAssertEqual(MediaLogic.videoParameters(.p270).maxBitrate, 200_000)
        XCTAssertEqual(MediaLogic.videoParameters(.p360).maxBitrate, 600_000)
        XCTAssertEqual(MediaLogic.videoParameters(.p540).maxBitrate, 1_200_000)
        XCTAssertEqual(MediaLogic.videoParameters(.p720).maxBitrate, 2_500_000)
        XCTAssertEqual(MediaLogic.videoParameters(.p720).width, 1280)
        XCTAssertEqual(MediaLogic.videoParameters(.p720).fps, 30)
        XCTAssertEqual(MediaLogic.videoParameters(.p1080).maxBitrate, 4_500_000)
        XCTAssertEqual(MediaLogic.videoParameters(.p1080).width, 1920)
        XCTAssertEqual(MediaLogic.videoParameters(.p1080).fps, 30)
        XCTAssertLessThan(VideoTier.p720, VideoTier.p1080)
        let cap: [DataMode: Int] = [.ultraLow: 100_000, .dataSaver: 100_000, .balanced: 600_000, .high: 4_500_000]
        for mode in DataMode.allCases {
            let tier = VideoLadder.allowed(ceiling: mode)!
            XCTAssertLessThanOrEqual(MediaLogic.videoParameters(tier).maxBitrate, cap[mode]!, "\(mode)")
        }
        for tier in VideoTier.allCases {
            let spec = VideoLadder.spec(tier), p = MediaLogic.videoParameters(tier)
            XCTAssertEqual(p.height, spec.height); XCTAssertEqual(p.fps, spec.fps)
            XCTAssertLessThanOrEqual(p.maxBitrate, spec.maxBps)
        }
    }

    func testPoolAndTurn() {
        XCTAssertEqual(MediaLogic.candidatePoolSize(prewarm: true), 1)
        XCTAssertEqual(MediaLogic.candidatePoolSize(prewarm: false), 0)
        XCTAssertEqual(MediaLogic.candidatePoolSize(prewarm: false, caller: true), 2)
        XCTAssertFalse(MediaLogic.hasTurn([IceServer(urls: ["stun:a:3478"])]))
        XCTAssertTrue(MediaLogic.hasTurn([IceServer(urls: ["TURNS:a:443"])]))
    }

    func testSenderCap() {
        let p = AudioProfile.for(.ultraLow)
        XCTAssertEqual(MediaLogic.senderBitrateCap(requested: 50_000, profile: p), p.maxAverageBitrate)
        XCTAssertEqual(MediaLogic.senderBitrateCap(requested: 5_000, profile: p), 5_000)
    }

    /// The bandwidth estimator's ceiling is the mode's wire budget, so loss-driven padding and probes cannot exceed it.
    func testBweCapIsTheModeWireBudget() {
        XCTAssertEqual(MediaLogic.bweMaxBitrate(audioBitrate: 10_000), 21_000)
        XCTAssertEqual(MediaLogic.bweMaxBitrate(audioBitrate: 16_000), 30_000)
        XCTAssertEqual(MediaLogic.bweMaxBitrate(audioBitrate: 24_000), 51_000)
        XCTAssertEqual(MediaLogic.bweMaxBitrate(audioBitrate: 40_000), 75_000)
        for mode in DataMode.allCases {
            let p = AudioProfile.for(mode)
            XCTAssertEqual(MediaLogic.bweMaxBitrate(audioBitrate: p.maxAverageBitrate), p.wireBudget, "\(mode)")
        }
        XCTAssertEqual(MediaLogic.bweMaxBitrate(audioBitrate: 6_000), 21_000)    // below the lowest mode
        XCTAssertEqual(MediaLogic.bweMaxBitrate(audioBitrate: 12_000), 30_000)   // the lowest mode that covers it
        XCTAssertEqual(MediaLogic.bweMaxBitrate(audioBitrate: 64_000), 75_000)   // above the highest mode
        XCTAssertEqual(MediaLogic.bweMaxBitrate(audioBitrate: 10_000, videoBitrate: 150_000), 171_000)
    }

    func testStatsAggregation() {
        var agg = MediaStatsAggregator()
        let base: [RawStat] = [
            RawStat(id: "T", type: "transport", strings: ["selectedCandidatePairId": "P"]),
            RawStat(id: "P", type: "candidate-pair", numbers: ["availableOutgoingBitrate": 30000, "currentRoundTripTime": 0.05],
                    strings: ["localCandidateId": "L"]),
            RawStat(id: "L", type: "local-candidate", strings: ["candidateType": "relay"]),
            RawStat(id: "C", type: "codec", strings: ["mimeType": "audio/opus"]),
            RawStat(id: "I", type: "inbound-rtp", numbers: ["packetsReceived": 90, "packetsLost": 10, "jitter": 0.01, "bytesReceived": 900],
                    strings: ["kind": "audio", "codecId": "C"]),
            RawStat(id: "O", type: "outbound-rtp", numbers: ["bytesSent": 500, "packetsSent": 50], strings: ["kind": "audio"]),
        ]
        let s = agg.aggregate(base)
        XCTAssertEqual(s.availableOutgoingBitrate, 30000)
        XCTAssertEqual(s.roundTripTime, 0.05)
        XCTAssertTrue(s.usingRelay)
        XCTAssertEqual(s.audioCodec, "audio/opus")
        XCTAssertEqual(s.bytesSent, 500)
        XCTAssertEqual(s.bytesReceived, 900)
        XCTAssertEqual(s.inboundLossFraction, 0.1, accuracy: 1e-9)
        // Second sample: no new loss.
        var next = base
        next[4].numbers["packetsReceived"] = 190
        XCTAssertEqual(agg.aggregate(next).inboundLossFraction, 0, accuracy: 1e-9)
    }

    func testRemoteVideoDetector() {
        var d = RemoteVideoDetector(stallLimit: 2)
        XCTAssertNil(d.sample(frames: nil))
        XCTAssertNil(d.sample(frames: 0))
        XCTAssertEqual(d.sample(frames: 10), true)
        XCTAssertNil(d.sample(frames: 25))
        XCTAssertNil(d.sample(frames: 25))          // one stall
        XCTAssertEqual(d.sample(frames: 25), false) // second stall
        XCTAssertNil(d.sample(frames: 25))          // already off
        XCTAssertEqual(d.sample(frames: 40), true)  // comes back
    }

    func testBweVideoCeilingUsesHighestAllowedTier() {
        XCTAssertEqual(MediaLogic.bweVideoCeiling(tier: nil, ceiling: .high), 0)
        XCTAssertEqual(MediaLogic.bweVideoCeiling(tier: .p180, ceiling: .high), 4_500_000)   // the top tier's max; 1.3 x (75k + 2.5M) - 75k is lower
        XCTAssertEqual(MediaLogic.bweVideoCeiling(tier: .p180, ceiling: .balanced), 600_000)
        XCTAssertEqual(MediaLogic.bweVideoCeiling(tier: .p180, ceiling: .dataSaver), 100_000)
        XCTAssertEqual(MediaLogic.bweVideoCeiling(tier: .p180, ceiling: .ultraLow), 100_000)
        // At p180 under .high the estimator can reach the p1080 budget, not just 75k audio + 100k.
        let audio = AudioProfile.for(.high).maxAverageBitrate
        XCTAssertEqual(MediaLogic.bweMaxBitrate(audioBitrate: audio, videoBitrate: MediaLogic.bweVideoCeiling(tier: .p180, ceiling: .high)), 4_575_000)
    }

    /// The cap always leaves the adaptor room to hold and to step up to the top tier of every ceiling.
    func testBweCapLeavesRoomForTheTopTier() {
        for mode in DataMode.allCases {
            let top = VideoLadder.spec(VideoLadder.allowed(ceiling: mode)!)
            let audio = AudioProfile.for(mode).wireBudget
            let total = Double(audio + MediaLogic.bweVideoCeiling(tier: .p180, ceiling: mode))
            XCTAssertGreaterThanOrEqual(total * QualityAdaptor.stepDownMargin, Double(audio + top.minBps), "\(mode) holds")
            XCTAssertGreaterThanOrEqual(total, Double(audio + top.minBps) * QualityAdaptor.stepUpMargin, "\(mode) steps up")
        }
    }

    // MARK: capture plan (no camera restart on tier changes)

    func testCaptureTierIsTheCeilingsTopTier() {
        XCTAssertEqual(MediaLogic.captureTier(ceiling: .high), .p1080)
        XCTAssertEqual(MediaLogic.captureTier(ceiling: .balanced), .p360)
        XCTAssertEqual(MediaLogic.captureTier(ceiling: .dataSaver), .p180)
        XCTAssertEqual(MediaLogic.captureTier(ceiling: .ultraLow), .p180)
    }

    func testTierChangesWithinCeilingNeverRestartCapture() {
        for ceiling in DataMode.allCases {
            let cap = MediaLogic.captureTier(ceiling: ceiling)
            for tier in VideoTier.allCases {
                let plan = MediaLogic.capturePlan(running: true, capturedTier: cap, tier: tier, ceiling: ceiling)
                XCTAssertFalse(plan.restart, "\(ceiling) \(tier)")
                XCTAssertEqual(plan.captureTier, cap)
            }
        }
    }

    func testOutputSizeFollowsEffectiveTier() {
        let plan = MediaLogic.capturePlan(running: true, capturedTier: .p1080, tier: .p360, ceiling: .high)
        XCTAssertEqual(plan.width, 640); XCTAssertEqual(plan.height, 360); XCTAssertEqual(plan.fps, 20)
        // A tier above the ceiling is clamped.
        let clamped = MediaLogic.capturePlan(running: true, capturedTier: .p360, tier: .p1080, ceiling: .balanced)
        XCTAssertEqual(clamped.height, 360); XCTAssertFalse(clamped.restart)
    }

    func testRestartWhenVideoTurnsOnOrCeilingNeedsAnotherFormat() {
        XCTAssertTrue(MediaLogic.capturePlan(running: false, capturedTier: nil, tier: .p360, ceiling: .high).restart)
        XCTAssertEqual(MediaLogic.capturePlan(running: false, capturedTier: nil, tier: .p360, ceiling: .high).captureTier, .p1080)
        // Stopped capture restarts even if the old tier matches.
        XCTAssertTrue(MediaLogic.capturePlan(running: false, capturedTier: .p1080, tier: .p360, ceiling: .high).restart)
        // Ceiling dropped from high to balanced.
        XCTAssertTrue(MediaLogic.capturePlan(running: true, capturedTier: .p1080, tier: .p360, ceiling: .balanced).restart)
        XCTAssertEqual(MediaLogic.capturePlan(running: true, capturedTier: .p1080, tier: .p360, ceiling: .balanced).captureTier, .p360)
        // Same capture tier for dataSaver and ultraLow: no restart between them.
        XCTAssertFalse(MediaLogic.capturePlan(running: true, capturedTier: .p180, tier: .p180, ceiling: .ultraLow).restart)
    }

    func testFollowerScaleDividesByTheOwnersOutputHeight() {
        XCTAssertEqual(MediaLogic.followerScale(ownerOutputHeight: 360, tierHeight: 180), 2)
        XCTAssertEqual(MediaLogic.followerScale(ownerOutputHeight: 1080, tierHeight: 180), 6)
        XCTAssertEqual(MediaLogic.followerScale(ownerOutputHeight: 180, tierHeight: 360), 1)
        XCTAssertEqual(MediaLogic.followerScale(ownerOutputHeight: nil, tierHeight: 360), 1)
    }

    func testOutputHeightIsLimitedByTheRealCameraFormat() {
        XCTAssertEqual(MediaLogic.outputHeight(planHeight: 1080, formatHeight: 720), 720)
        XCTAssertEqual(MediaLogic.outputHeight(planHeight: 360, formatHeight: 720), 360)
        XCTAssertEqual(MediaLogic.outputHeight(planHeight: 360, formatHeight: nil), 360)
    }
}
