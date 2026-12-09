import XCTest
@testable import CallCore

final class StatsTests: XCTestCase {
    private final class Stub: StatsSource, @unchecked Sendable {
        var samples: [[RawStat]]
        init(_ s: [[RawStat]]) { samples = s }
        func rawStats() async -> [RawStat] { samples.isEmpty ? [] : samples.removeFirst() }
    }

    private func inbound(received: Double, lost: Double) -> [RawStat] {
        [RawStat(id: "I", type: "inbound-rtp", numbers: ["packetsReceived": received, "packetsLost": lost, "jitter": 0.02],
                 strings: ["kind": "audio"])]
    }

    func testLossFractionIsDelta() async {
        let sampler = StatsSampler(source: Stub([inbound(received: 100, lost: 0), inbound(received: 190, lost: 10)]))
        let first = await sampler.sample()
        XCTAssertEqual(first.inboundLossFraction, 0, accuracy: 1e-9)
        let second = await sampler.sample()
        XCTAssertEqual(second.inboundLossFraction, 10.0 / 100.0, accuracy: 1e-9)
        XCTAssertEqual(second.jitter, 0.02)
    }

    func testNominatedPairWithoutTransportSelection() async {
        let report = [
            RawStat(id: "P1", type: "candidate-pair", numbers: ["nominated": 0], strings: ["state": "succeeded"]),
            RawStat(id: "P2", type: "candidate-pair", numbers: ["nominated": 1, "availableOutgoingBitrate": 24000, "currentRoundTripTime": 0.08],
                    strings: ["state": "succeeded", "localCandidateId": "L"]),
            RawStat(id: "L", type: "local-candidate", strings: ["candidateType": "host"]),
            RawStat(id: "T", type: "transport", numbers: ["bytesSent": 10]),
        ]
        let s = await StatsSampler(source: Stub([report])).sample()
        XCTAssertEqual(s.availableOutgoingBitrate, 24000)
        XCTAssertEqual(s.roundTripTime, 0.08)
        XCTAssertFalse(s.usingRelay)
    }

    func testTransportTotalsAreUsed() async {
        let report = [
            RawStat(id: "T", type: "transport", numbers: ["bytesSent": 1000, "bytesReceived": 2000, "packetsSent": 10, "packetsReceived": 20]),
            RawStat(id: "O", type: "outbound-rtp", numbers: ["bytesSent": 400, "packetsSent": 4], strings: ["kind": "audio"]),
        ]
        let s = await StatsSampler(source: Stub([report])).sample()
        XCTAssertEqual(s.bytesSent, 1000)
        XCTAssertEqual(s.bytesReceived, 2000)
        XCTAssertEqual(s.packetsSent, 10)
        XCTAssertEqual(s.packetsReceived, 20)
    }

    func testVideoParametersFollowLadder() {
        for tier in VideoTier.allCases {
            let p = MediaLogic.videoParameters(tier), l = VideoLadder.spec(tier)
            XCTAssertEqual(p.width, l.width); XCTAssertEqual(p.height, l.height)
            XCTAssertEqual(p.fps, l.fps); XCTAssertEqual(p.maxBitrate, l.maxBps)
        }
    }

    func testTierNeverExceedsCeiling() {
        XCTAssertEqual(MediaLogic.clampTier(.p720, ceiling: .balanced), .p360)
        XCTAssertEqual(MediaLogic.clampTier(.p720, ceiling: .ultraLow), .p180)
        XCTAssertEqual(MediaLogic.clampTier(.p270, ceiling: .high), .p270)
        XCTAssertEqual(MediaLogic.clampTier(.p720, ceiling: .high), .p720)
    }

    func testEffectiveTierAtSetVideoBoundary() {
        XCTAssertNil(MediaLogic.effectiveTier(nil, ceiling: .high))
        XCTAssertEqual(MediaLogic.effectiveTier(.p720, ceiling: .balanced), .p360)
        XCTAssertEqual(MediaLogic.effectiveTier(.p360, ceiling: .dataSaver), .p180)
    }

    func testVideoTierFormat() {
        let sizes = [VideoSize(width: 192, height: 144), VideoSize(width: 352, height: 288), VideoSize(width: 480, height: 270),
                     VideoSize(width: 640, height: 360), VideoSize(width: 1280, height: 720)]
        XCTAssertEqual(VideoFormatPicker.index(in: sizes, for: .p270), 2)
        XCTAssertEqual(VideoFormatPicker.index(in: sizes, for: .p360), 3)
        // No exact 320x180: the nearest larger (352x288 is larger in both dimensions).
        XCTAssertEqual(VideoFormatPicker.index(in: sizes, for: .p180), 1)
        // Nothing large enough: the largest available.
        XCTAssertEqual(VideoFormatPicker.index(in: [VideoSize(width: 192, height: 144)], for: .p270), 0)
        XCTAssertNil(VideoFormatPicker.index(in: [], for: .p270))
    }

    func testTopTiersGetAFormatThatDeliversTheirSizeAndRate() {
        // A 720p format that tops out at 24 fps must lose to one that runs 30 fps: otherwise 720p30 is not delivered.
        let sizes = [VideoSize(width: 640, height: 480, maxFps: 30), VideoSize(width: 1280, height: 720, maxFps: 24),
                     VideoSize(width: 1280, height: 720, maxFps: 60), VideoSize(width: 1920, height: 1080, maxFps: 30)]
        XCTAssertEqual(VideoFormatPicker.index(in: sizes, for: .p720), 2)
        XCTAssertEqual(VideoFormatPicker.index(in: sizes, for: .p540), 2)   // smallest at least 960x540 at 30 fps
        // No format reaches the rate: the size rule alone decides.
        let slow = [VideoSize(width: 640, height: 480, maxFps: 15), VideoSize(width: 1280, height: 720, maxFps: 24)]
        XCTAssertEqual(VideoFormatPicker.index(in: slow, for: .p720), 1)
    }

    func testQualityFieldsFromTheReport() async {
        let report = [
            RawStat(id: "T", type: "transport", strings: ["selectedCandidatePairId": "P"]),
            RawStat(id: "P", type: "candidate-pair", strings: ["localCandidateId": "L", "remoteCandidateId": "R"]),
            RawStat(id: "L", type: "local-candidate", strings: ["candidateType": "relay", "protocol": "udp", "relayProtocol": "tls", "address": "203.0.113.9"]),
            RawStat(id: "R", type: "remote-candidate", strings: ["candidateType": "srflx"]),
            RawStat(id: "V", type: "inbound-rtp", numbers: ["freezeCount": 3, "totalFreezesDuration": 1.5], strings: ["kind": "video"]),
            RawStat(id: "O", type: "outbound-rtp", strings: ["kind": "video", "qualityLimitationReason": "bandwidth"]),
        ]
        let s = await StatsSampler(source: Stub([report])).sample()
        XCTAssertEqual(s.pathLocal, "relay")
        XCTAssertEqual(s.pathRemote, "srflx")
        XCTAssertEqual(s.relayProto, "tls")
        XCTAssertEqual(s.videoFreezeCount, 3)
        XCTAssertEqual(s.videoFreezeSeconds, 1.5)
        XCTAssertEqual(s.sendLimit, "bandwidth")
    }

    func testQualityFieldsAbsentWithoutVideoOrPair() async {
        let s = await StatsSampler(source: Stub([inbound(received: 1, lost: 0)])).sample()
        XCTAssertNil(s.pathLocal)
        XCTAssertNil(s.videoFreezeCount)
        XCTAssertNil(s.sendLimit)
    }
}
