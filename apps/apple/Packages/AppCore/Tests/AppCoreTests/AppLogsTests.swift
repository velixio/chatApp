import Foundation
import Testing
@testable import AppCore

@Suite struct AppLogsTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func line(_ n: Int, _ level: AppLogLevel = .info) -> AppLogLine {
        AppLogLine(at: t0.addingTimeInterval(Double(n)), level: level, cat: "c", msg: "m\(n)")
    }

    @Test func levelMapping() {
        #expect(AppLogLevel(osLogRaw: 0) == .info)
        #expect(AppLogLevel(osLogRaw: 1) == .debug)
        #expect(AppLogLevel(osLogRaw: 2) == .info)
        #expect(AppLogLevel(osLogRaw: 3) == .notice)
        #expect(AppLogLevel(osLogRaw: 4) == .error)
        #expect(AppLogLevel(osLogRaw: 5) == .fault)
        #expect(AppLogLevel(osLogRaw: 9) == .fault)
    }

    @Test func filter() {
        let id = "com.example.app"
        #expect(AppLogFilter.keep(subsystem: id, level: .info, bundleID: id))
        #expect(AppLogFilter.keep(subsystem: id + ".calls", level: .debug, bundleID: id))
        #expect(AppLogFilter.keep(subsystem: "app.messenger", level: .info, bundleID: id))
        #expect(!AppLogFilter.keep(subsystem: "com.apple.network", level: .notice, bundleID: id))
        #expect(!AppLogFilter.keep(subsystem: "com.apple.network", level: .error, bundleID: id))
        #expect(AppLogFilter.keep(subsystem: "com.apple.network", level: .fault, bundleID: id))
        #expect(AppLogFilter.keep(subsystem: id, level: .error, bundleID: id))
        #expect(AppLogFilter.keep(subsystem: "", level: .fault, bundleID: id))
        #expect(!AppLogFilter.keep(subsystem: "x", level: .info, bundleID: ""))
        #expect(AppLogFilter.cat(subsystem: "a", category: "b") == "a/b")
        #expect(AppLogFilter.cat(subsystem: "a", category: "") == "a")
    }

    @Test func messageCutAt2000() {
        let l = AppLogLine(at: t0, level: .info, cat: "c", msg: String(repeating: "x", count: 2500))
        #expect(l.msg.count == 2000)
        #expect(AppLogLine(at: t0, level: .info, cat: "c", msg: "short").msg == "short")
    }

    @Test func clearForgetsLinesAndNeverReadsOlderOnesAgain() {
        var q = AppLogQueue()
        let t = Date(timeIntervalSince1970: 1_800_000_100)
        q.add([line(1), line(2)], newest: Date(timeIntervalSince1970: 1_800_000_050))
        q.uploadFailed(at: t)
        q.clear(now: t)
        #expect(q.lines.isEmpty)
        #expect(q.nextBatch() == nil)
        #expect(q.cursor == t)
        #expect(q.lastFailure == nil)
        // A cursor already past `now` is not moved back.
        var q2 = AppLogQueue()
        q2.add([], newest: t.addingTimeInterval(10))
        q2.clear(now: t)
        #expect(q2.cursor == t.addingTimeInterval(10))
    }

    @Test func capDropsOldest() {
        var q = AppLogQueue()
        q.add((0..<AppLogQueue.cap).map { line($0) }, newest: t0)
        q.add([line(99_999)], newest: t0.addingTimeInterval(5))
        #expect(q.lines.count == 20_000)
        #expect(q.lines.first?.msg == "m1")
        #expect(q.lines.last?.msg == "m99999")
        #expect(q.cursor == t0.addingTimeInterval(5))
    }

    @Test func cursorOnlyMovesForward() {
        var q = AppLogQueue()
        q.add([line(1)], newest: t0.addingTimeInterval(10))
        q.add([line(2)], newest: t0.addingTimeInterval(3))
        #expect(q.cursor == t0.addingTimeInterval(10))
    }

    @Test func batchesOf2000() {
        var q = AppLogQueue()
        q.add((0..<4500).map { line($0) }, newest: t0)
        var sizes: [Int] = []
        while let b = q.nextBatch() { sizes.append(b.count); q.sent(b) }
        #expect(sizes == [2000, 2000, 500])
        #expect(q.nextBatch() == nil)
    }

    @Test func schedule() {
        var q = AppLogQueue()
        #expect(!q.uploadDue(now: t0, trigger: .background))
        q.add([line(1)], newest: t0)
        #expect(q.uploadDue(now: t0, trigger: .foreground))
        q.uploadSucceeded(at: t0)
        #expect(!q.uploadDue(now: t0.addingTimeInterval(119), trigger: .foreground))
        #expect(q.uploadDue(now: t0.addingTimeInterval(120), trigger: .foreground))
        #expect(q.uploadDue(now: t0.addingTimeInterval(1), trigger: .background))
        #expect(q.uploadDue(now: t0.addingTimeInterval(1), trigger: .callEnd))
    }

    @Test func failureBacksOffForOneMinute() {
        var q = AppLogQueue()
        q.add([line(1)], newest: t0)
        q.uploadFailed(at: t0)
        #expect(!q.uploadDue(now: t0.addingTimeInterval(59), trigger: .background))
        #expect(!q.uploadDue(now: t0.addingTimeInterval(59), trigger: .foreground))
        #expect(q.uploadDue(now: t0.addingTimeInterval(60), trigger: .background))
        q.uploadSucceeded(at: t0.addingTimeInterval(60))
        #expect(q.lastFailure == nil)
    }

    @Test func queueRoundTrips() throws {
        var q = AppLogQueue()
        q.add([line(1, .error)], newest: t0)
        #expect(AppLogQueue.decode(try q.encoded()) == q)
        #expect(AppLogQueue.decode(Data("junk".utf8)) == nil)
    }

    @Test func bodyShape() throws {
        let info = AppLogsInfo(platform: "iphone", appVersion: "0.5.0", appBuild: "12")
        let l = AppLogLine(at: Date(timeIntervalSince1970: 1_800_000_000.123), level: .error, cat: "s/c", msg: "hi")
        let data = try AppLogsBody.encode([l], info: info)
        let o = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(o["platform"] as? String == "iphone")
        #expect(o["appVersion"] as? String == "0.5.0")
        #expect(o["appBuild"] as? String == "12")
        let lines = try #require(o["lines"] as? [[String: String]])
        #expect(lines.count == 1)
        #expect(lines[0]["at"] == "2027-01-15T08:00:00.123Z")
        #expect(lines[0]["level"] == "error")
        #expect(lines[0]["cat"] == "s/c")
        #expect(lines[0]["msg"] == "hi")
    }

    private let limitsInfo = AppLogsInfo(platform: "iphone", appVersion: "0.5.0", appBuild: "12")

    @Test func bodyFollowsServerLimits() throws {
        let odd = [
            AppLogLine(at: t0, level: .fault, cat: "", msg: "a\0b"),
            AppLogLine(at: t0, level: .info, cat: String(repeating: "x", count: 300), msg: "m"),
        ]
        let o = try #require(JSONSerialization.jsonObject(with: AppLogsBody.encode(odd, info: limitsInfo)) as? [String: Any])
        let lines = try #require(o["lines"] as? [[String: String]])
        #expect(lines[0]["cat"] == "unknown")
        #expect(lines[0]["msg"] == "ab")
        #expect(lines[1]["cat"]?.count == 200)
    }

    @Test func noisyBatchIsSplitToFitTheBodyLimit() throws {
        // 2,000 lines of 2,000 characters is about 4 MB: over the server's 2 MiB.
        let big = (0..<2000).map { _ in AppLogLine(at: t0, level: .info, cat: "c", msg: String(repeating: "v", count: 2000)) }
        let (body, count) = try AppLogsBody.encodeFitting(big, info: limitsInfo)
        #expect(body.count <= AppLogsBody.maxBodyBytes)
        #expect(count > 0 && count < big.count)
        let o = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect((o["lines"] as? [Any])?.count == count)
        // A small batch goes whole.
        #expect(try AppLogsBody.encodeFitting([line(1), line(2)], info: limitsInfo).count == 2)
    }
}
