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
        #expect(a.videoSending == true && a.videoLimitReason == "none" && a.videoTargetBps == 500_000)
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
        #expect(s.videoSending == nil && s.videoLimitReason == nil && s.videoLossFraction == nil && s.videoSentBps == nil)
    }
}
