import Foundation
import Testing
@testable import AppCore

@Suite struct DeviceMetricsTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func sample(_ n: Int = 0, event: MetricEvent = .tick) -> MetricSample {
        MetricSample(at: t0.addingTimeInterval(Double(n)), event: event, activity: .chat, thermal: 0, batteryPct: 80,
                     charging: false, lowPower: false, cpuMs: 10, memMb: 120)
    }

    #if canImport(Darwin)
    @Test func clearForgetsSamplesAndMetricKit() {
        var q = DeviceMetricsQueue()
        q.add(sample(1))
        q.addMetricKit(Data(#"{"a":1}"#.utf8))
        q.uploadFailed(at: Date(timeIntervalSince1970: 1_800_000_000))
        q.clear()
        #expect(q.samples.isEmpty)
        #expect(q.metrickit.isEmpty)
        #expect(q.nextBatch() == nil)
        #expect(q.lastFailure == nil)
    }

    @Test func thermalMapping() {
        #expect(DeviceMetrics.thermal(.nominal) == 0)
        #expect(DeviceMetrics.thermal(.fair) == 1)
        #expect(DeviceMetrics.thermal(.serious) == 2)
        #expect(DeviceMetrics.thermal(.critical) == 3)
    }
    #endif

    @Test func activity() {
        #expect(DeviceMetrics.activity(foreground: false, call: nil) == .idle)
        #expect(DeviceMetrics.activity(foreground: true, call: nil) == .chat)
        #expect(DeviceMetrics.activity(foreground: true, call: .audio) == .callAudio)
        #expect(DeviceMetrics.activity(foreground: false, call: .video) == .callVideo)
    }

    @Test func tickEveryFiveMinutesInForegroundOnly() {
        #expect(DeviceMetrics.tickInterval == 300)
        #expect(DeviceMetrics.tickDue(now: t0, lastTick: nil, foreground: true))
        #expect(!DeviceMetrics.tickDue(now: t0, lastTick: nil, foreground: false))
        #expect(!DeviceMetrics.tickDue(now: t0.addingTimeInterval(299), lastTick: t0, foreground: true))
        #expect(DeviceMetrics.tickDue(now: t0.addingTimeInterval(300), lastTick: t0, foreground: true))
        #expect(!DeviceMetrics.tickDue(now: t0.addingTimeInterval(900), lastTick: t0, foreground: false))
    }

    @Test func cpuDelta() {
        #expect(DeviceMetrics.cpuDeltaMs(total: 500, previous: nil) == 0)
        #expect(DeviceMetrics.cpuDeltaMs(total: 500, previous: 200) == 300)
        #expect(DeviceMetrics.cpuDeltaMs(total: 100, previous: 200) == 0)
    }

    @Test func capDropsOldest() {
        var q = DeviceMetricsQueue()
        for i in 0..<(DeviceMetricsQueue.sampleCap + 5) { q.add(sample(i)) }
        #expect(DeviceMetricsQueue.sampleCap == 2000)
        #expect(q.samples.count == 2000)
        #expect(q.samples.first?.at == t0.addingTimeInterval(5))
    }

    @Test func batchesOf200() {
        var q = DeviceMetricsQueue()
        for i in 0..<450 { q.add(sample(i)) }
        let b1 = q.nextBatch()!
        #expect(b1.samples.count == 200)
        q.sent(b1)
        #expect(q.samples.count == 250)
        #expect(q.samples.first?.at == t0.addingTimeInterval(200))
        #expect(DeviceMetricsQueue().nextBatch() == nil)
    }

    @Test func uploadRules() {
        var q = DeviceMetricsQueue()
        #expect(!q.uploadDue(now: t0, trigger: .background))
        q.add(sample())
        #expect(q.uploadDue(now: t0, trigger: .background))
        #expect(q.uploadDue(now: t0, trigger: .foreground))
        q.uploadSucceeded(at: t0)
        q.add(sample(1))
        #expect(!q.uploadDue(now: t0.addingTimeInterval(3599), trigger: .foreground))
        #expect(q.uploadDue(now: t0.addingTimeInterval(3600), trigger: .foreground))
        #expect(q.uploadDue(now: t0.addingTimeInterval(10), trigger: .background))
        q.uploadFailed(at: t0.addingTimeInterval(7200))
        #expect(!q.uploadDue(now: t0.addingTimeInterval(7200 + 299), trigger: .background))
        #expect(!q.uploadDue(now: t0.addingTimeInterval(7200 + 299), trigger: .foreground))
        #expect(q.uploadDue(now: t0.addingTimeInterval(7200 + 300), trigger: .background))
    }

    @Test func metrickitCapAndValidation() {
        var q = DeviceMetricsQueue()
        for i in 0..<(DeviceMetricsQueue.metrickitCap + 3) { q.addMetricKit(Data(#"{"n":\#(i)}"#.utf8)) }
        #expect(q.metrickit.count == DeviceMetricsQueue.metrickitCap)
        #expect(q.nextBatch()?.metrickit.count == DeviceMetricsQueue.metrickitCap)
        q.addMetricKit(Data(repeating: 0x20, count: DeviceMetricsQueue.metrickitMaxBytes + 1))
        q.addMetricKit(Data("not json".utf8))
        #expect(q.metrickit.count == DeviceMetricsQueue.metrickitCap)
    }

    @Test func sentRemovesOnlyThatBatch() {
        var q = DeviceMetricsQueue()
        q.add(sample(0)); q.addMetricKit(Data("{}".utf8))
        let b = q.nextBatch()!
        q.add(sample(1))
        q.sent(b)
        #expect(q.samples.count == 1)
        #expect(q.metrickit.isEmpty)
    }

    @Test func bodyShape() throws {
        var q = DeviceMetricsQueue()
        q.add(MetricSample(at: t0, event: .callStart, activity: .callVideo, thermal: 2, batteryPct: nil, charging: nil,
                           lowPower: true, cpuMs: 0, memMb: 99))
        q.addMetricKit(Data(#"{"a":1}"#.utf8))
        let info = DeviceMetricsInfo(platform: "iphone", model: "iPhone15,2", os: "27.0", appVersion: "0.5.0", appBuild: "12")
        let body = try DeviceMetricsBody.encode(q.nextBatch()!, info: info)
        let o = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(o["platform"] as? String == "iphone")
        #expect(o["model"] as? String == "iPhone15,2")
        #expect(o["os"] as? String == "27.0")
        #expect(o["appVersion"] as? String == "0.5.0")
        #expect(o["appBuild"] as? String == "12")
        #expect((o["metrickit"] as? [[String: Any]])?.first?["a"] as? Int == 1)
        let s = try #require((o["samples"] as? [[String: Any]])?.first)
        #expect(s["event"] as? String == "call_start")
        #expect(s["activity"] as? String == "call_video")
        #expect(s["thermal"] as? Int == 2)
        #expect(s["battery_pct"] is NSNull)
        #expect(s["charging"] is NSNull)
        #expect(s["battery_temp_c"] is NSNull)
        #expect(s["low_power"] as? Bool == true)
        #expect(s["cpu_ms"] as? Int == 0)
        #expect(s["mem_mb"] as? Int == 99)
        #expect((s["at"] as? String)?.hasSuffix("Z") == true)
    }

    @Test func callTotalsInBodyOnlyWhenSet() throws {
        var q = DeviceMetricsQueue()
        q.add(MetricSample(at: t0, event: .callEnd, activity: .callAudio, thermal: 0, batteryPct: 50, charging: false,
                           lowPower: false, cpuMs: 1, memMb: 2, callBytesSent: 1_200_000, callBytesReceived: 3_400_000, callSeconds: 61))
        q.add(sample(1))
        let info = DeviceMetricsInfo(platform: "mac", model: "Mac15,3", os: "27.0", appVersion: "0.5.0", appBuild: "1")
        let body = try DeviceMetricsBody.encode(q.nextBatch()!, info: info)
        let o = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let ss = try #require(o["samples"] as? [[String: Any]])
        #expect(ss[0]["call_bytes_sent"] as? Int == 1_200_000)
        #expect(ss[0]["call_bytes_received"] as? Int == 3_400_000)
        #expect(ss[0]["call_seconds"] as? Int == 61)
        #expect(ss[1]["call_bytes_sent"] == nil)
        #expect(ss[1]["call_bytes_received"] == nil)
        #expect(ss[1]["call_seconds"] == nil)
        // The queue file round trip keeps them.
        let back = try #require(DeviceMetricsQueue.decode(try q.encoded()))
        #expect(back.samples[0].callBytesSent == 1_200_000)
        #expect(back.samples[1].callSeconds == nil)
    }

    @Test func totalsGoOnCallEndAndCallTicksOnly() {
        let t = MetricCallTotals(bytesSent: 1, bytesReceived: 2, seconds: 3)
        #expect(DeviceMetrics.totals(for: .callEnd, call: .audio, latest: t) == t)
        #expect(DeviceMetrics.totals(for: .tick, call: .video, latest: t) == t)
        #expect(DeviceMetrics.totals(for: .tick, call: nil, latest: t) == nil)
        #expect(DeviceMetrics.totals(for: .callStart, call: .audio, latest: t) == nil)
        #expect(DeviceMetrics.totals(for: .thermal, call: .audio, latest: t) == nil)
        #expect(DeviceMetrics.totals(for: .callEnd, call: .audio, latest: nil) == nil)
    }

    @Test func callTotalsClampedToZero() {
        let t = MetricCallTotals(bytesSent: -5, bytesReceived: 7, seconds: -1)
        #expect(t.bytesSent == 0 && t.bytesReceived == 7 && t.seconds == 0)
    }

    @Test func persistenceRoundTrip() throws {
        var q = DeviceMetricsQueue()
        q.add(sample()); q.addMetricKit(Data("{}".utf8)); q.uploadSucceeded(at: t0)
        #expect(try DeviceMetricsQueue.decode(q.encoded()) == q)
        #expect(DeviceMetricsQueue.decode(Data("junk".utf8)) == nil)
    }
}
