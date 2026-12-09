import Testing
import Foundation
@testable import CallCore

@Suite struct VideoSendStatsTests {
    private func report(sent: Double, bytes: Double, lost: Double?, limit: String = "none", target: Double = 500_000) -> [RawStat] {
        var r = [RawStat(id: "ov", type: "outbound-rtp", numbers: ["bytesSent": bytes, "packetsSent": sent, "targetBitrate": target],
                         strings: ["kind": "video", "qualityLimitationReason": limit])]
        if let lost { r.append(RawStat(id: "rv", type: "remote-inbound-rtp", numbers: ["packetsLost": lost], strings: ["kind": "video"])) }
        return r
    }

    @Test func videoSendFields() {
        var agg = MediaStatsAggregator()
        let a = agg.aggregate(report(sent: 100, bytes: 100_000, lost: 0))
        #expect(a.videoSending == true && a.sendLimit == "none" && a.videoTargetBps == 500_000)
        #expect(a.videoSentBps == 100_000 * 8 / SamplePeriod.seconds)
        #expect(a.videoLossFraction == nil)              // no earlier sample to compare with
        let b = agg.aggregate(report(sent: 200, bytes: 100_000, lost: 5))
        #expect(b.videoSending == false && b.videoSentBps == 0)
        #expect(abs((b.videoLossFraction ?? -1) - 0.05) < 1e-9)
    }

    @Test func lossWindowCoversTenSeconds() {
        var agg = MediaStatsAggregator()
        var last = MediaStats()
        // Loss in sample 1 leaves the window once SamplePeriod.samples(10) later samples have arrived.
        for i in 0...(SamplePeriod.samples(10) + 2) {
            last = agg.aggregate(report(sent: Double(100 * (i + 1)), bytes: Double(1000 * (i + 1)), lost: i >= 1 ? 50 : 0))
        }
        #expect(last.videoLossFraction == 0)
    }

    @Test func noVideoMeansNil() {
        var agg = MediaStatsAggregator()
        let s = agg.aggregate([RawStat(id: "o", type: "outbound-rtp", numbers: ["bytesSent": 5], strings: ["kind": "audio"])])
        #expect(s.videoSending == nil && s.sendLimit == nil && s.videoLossFraction == nil && s.videoSentBps == nil)
    }

    @Test func roundTripTimeFallsBackToTheRemoteReport() {
        var agg = MediaStatsAggregator()
        let r = [RawStat(id: "rv", type: "remote-inbound-rtp", numbers: ["roundTripTime": 0.045], strings: ["kind": "video"])]
        #expect(agg.aggregate(r).roundTripTime == 0.045)
        let pair = [RawStat(id: "T", type: "transport", strings: ["selectedCandidatePairId": "P"]),
                    RawStat(id: "P", type: "candidate-pair", numbers: ["currentRoundTripTime": 0.02])] + r
        #expect(agg.aggregate(pair).roundTripTime == 0.02)
    }

    /// A whole report as WebRTC gives it, flattened: every adaptor input comes out of one parse.
    @Test func everyAdaptorInputFromOneReport() {
        var agg = MediaStatsAggregator()
        func report(_ n: Double) -> [RawStat] { [
            RawStat(id: "T", type: "transport", strings: ["selectedCandidatePairId": "P"]),
            RawStat(id: "P", type: "candidate-pair", numbers: ["availableOutgoingBitrate": 1_356_000, "currentRoundTripTime": 0.031]),
            RawStat(id: "ia", type: "inbound-rtp", numbers: ["packetsReceived": 100 * n, "packetsLost": 0, "jitter": 0.007], strings: ["kind": "audio"]),
            RawStat(id: "ov", type: "outbound-rtp", numbers: ["bytesSent": 60_000 * n, "packetsSent": 100 * n, "targetBitrate": 480_000],
                    strings: ["kind": "video", "qualityLimitationReason": "none"]),
            RawStat(id: "rv", type: "remote-inbound-rtp", numbers: ["packetsLost": n == 3 ? 2 : 0], strings: ["kind": "video"]),
        ] }
        _ = agg.aggregate(report(1)); _ = agg.aggregate(report(2))
        let s = agg.aggregate(report(3))
        #expect(s.availableOutgoingBitrate == 1_356_000 && s.roundTripTime == 0.031 && s.jitter == 0.007)
        #expect(s.sendLimit == "none" && s.videoTargetBps == 480_000 && s.videoSending == true)
        #expect(s.videoSentBps == 60_000 * 8 / SamplePeriod.seconds)
        #expect(abs((s.videoLossFraction ?? -1) - 2.0 / 200) < 1e-9)
    }
}
