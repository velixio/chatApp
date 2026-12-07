import Foundation
import Testing
@testable import AppCore

@Suite struct ReportDSNTests {
    static let good = "https://testkey@reports.example.org/7"

    @Test func parsesAGoodAddress() throws {
        let dsn = try #require(ReportDSN(Self.good))
        #expect(dsn.key == "testkey")
        #expect(dsn.host == "reports.example.org")
        #expect(dsn.project == 7)
        #expect(dsn.endpoint == "https://reports.example.org/api/7/envelope/")
        #expect(dsn.authHeader == "Sentry sentry_version=7, sentry_key=testkey, sentry_client=app-reporter/1")
    }

    @Test func keepsAPort() throws {
        let dsn = try #require(ReportDSN("https://abc@reports.example.org:8443/12"))
        #expect(dsn.endpoint == "https://reports.example.org:8443/api/12/envelope/")
    }

    @Test(arguments: [
        "",
        "http://abc@reports.example.org/7",
        "https://reports.example.org/7",
        "https://@reports.example.org/7",
        "https://abc@reports.example.org/x7",
        "https://abc@reports.example.org/",
        "https://abc@reports.example.org",
        "https://abc@reports.example.org/0",
        "https://abc:secret@reports.example.org/7",
        "https://abc@reports.example.org/7?x=1",
        "https://abc@reports.example.org/7#frag",
        "https://abc@reports.example.org/7/extra",
        "https://abc@reports.example.org/7/",
        "https://abc@@reports.example.org/7",
        "https://abc@/7",
        "https://abc@reports.example.org:0/7",
        "https://abc@reports.example.org:99999/7",
        "https://abc@rep orts.example.org/7",
        "https://a/b@reports.example.org/7",
    ])
    func rejectsABadAddress(_ text: String) {
        #expect(ReportDSN(text) == nil)
    }
}

@Suite struct ReportEnvelopeTests {
    static let dsn = ReportDSN(ReportDSNTests.good)!
    static let now = Date(timeIntervalSince1970: 1_796_640_123)   // 2026-12-07T10:42:03Z

    static func crash(frames: [ReportFrame] = []) -> ReportEvent {
        ReportEvent(
            kind: .crash, code: "SIGSEGV", exceptionType: "EXC_BAD_ACCESS", frames: frames, platform: .ios,
            appVersion: "0.5.0", build: "42", osName: "iOS", osVersion: "17.4", deviceModel: "iPhone16,2",
            time: now, id: "0123456789abcdef0123456789abcdef")
    }

    static func lines(_ request: ReportRequest) -> [String] {
        String(decoding: request.body, as: UTF8.self).components(separatedBy: "\n")
    }

    static func object(_ line: String) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    }

    @Test func hasExactlyThreeLinesAndTheRightLength() throws {
        let request = ReportEnvelope.encode(Self.crash(), dsn: Self.dsn, now: Self.now)
        let lines = Self.lines(request)
        #expect(lines.count == 3)
        let header = try Self.object(lines[0])
        #expect(Set(header.keys) == ["event_id", "sent_at"])
        #expect(header["event_id"] as? String == "0123456789abcdef0123456789abcdef")
        let item = try Self.object(lines[1])
        #expect(Set(item.keys) == ["type", "length"])
        #expect(item["type"] as? String == "event")
        #expect(item["length"] as? Int == lines[2].utf8.count)
        #expect(request.url == "https://reports.example.org/api/7/envelope/")
        #expect(request.headers["Content-Type"] == "application/x-sentry-envelope")
        #expect(request.headers["X-Sentry-Auth"] == Self.dsn.authHeader)
    }

    @Test func roundsTimesToTheMinute() throws {
        let request = ReportEnvelope.encode(Self.crash(), dsn: Self.dsn, now: Self.now)
        let lines = Self.lines(request)
        #expect(try Self.object(lines[0])["sent_at"] as? String == "2026-12-07T10:42:00Z")
        #expect(try Self.object(lines[2])["timestamp"] as? String == "2026-12-07T10:42:00Z")
    }

    @Test func onlyAllowListedKeysAreWritten() throws {
        let frame = ReportFrame(module: "App", function: "main", filename: "/Users/someone/code/Main.swift", line: 12, inApp: true)
        let event = try Self.object(Self.lines(ReportEnvelope.encode(Self.crash(frames: [frame]), dsn: Self.dsn, now: Self.now))[2])
        #expect(Set(event.keys) == ["event_id", "timestamp", "platform", "level", "release", "environment", "tags", "contexts", "exception"])
        #expect(event["platform"] as? String == "native")
        #expect(event["level"] as? String == "fatal")
        #expect(event["release"] as? String == "app@0.5.0+42")
        #expect(event["environment"] as? String == "release")
        let tags = try #require(event["tags"] as? [String: String])
        #expect(tags == ["app.platform": "ios", "report.kind": "crash", "report.code": "SIGSEGV"])
        let contexts = try #require(event["contexts"] as? [String: [String: String]])
        #expect(contexts == ["os": ["name": "iOS", "version": "17.4"], "device": ["model": "iPhone16,2"]])
        let values = try #require((event["exception"] as? [String: Any])?["values"] as? [[String: Any]])
        #expect(values.count == 1)
        #expect(Set(values[0].keys) == ["type", "value", "stacktrace"])
        #expect(values[0]["type"] as? String == "EXC_BAD_ACCESS")
        #expect(values[0]["value"] as? String == "SIGSEGV")
        let frames = try #require((values[0]["stacktrace"] as? [String: Any])?["frames"] as? [[String: Any]])
        #expect(Set(frames[0].keys) == ["module", "function", "filename", "lineno", "in_app"])
        #expect(frames[0]["filename"] as? String == "Main.swift")
        #expect(frames[0]["lineno"] as? Int == 12)
    }

    @Test func anErrorIsLevelErrorWithoutStacktrace() throws {
        let event = ReportEvent(
            kind: .error, code: ReportCode.sendRejectedNoPeerDevice.rawValue, platform: .macos, appVersion: "0.5.0", build: "42",
            osName: "macOS", osVersion: "26.0", deviceModel: "Mac15,6", debug: true, time: Self.now)
        let json = try Self.object(Self.lines(ReportEnvelope.encode(event, dsn: Self.dsn, now: Self.now))[2])
        #expect(json["level"] as? String == "error")
        #expect(json["environment"] as? String == "debug")
        let value = try #require(((json["exception"] as? [String: Any])?["values"] as? [[String: Any]])?.first)
        #expect(value["value"] as? String == "send_rejected:no_peer_device")
        #expect(value["stacktrace"] == nil)
        #expect(ReportEvent.newID().count == 32)
        #expect(ReportText.isEventID(event.id))
    }

    @Test func textIsCleanedAndNeverFreeForm() throws {
        let event = ReportEvent(
            kind: .error, code: "bad code\nwith \"quotes\" and spaces", platform: .ios, appVersion: "1.0\n", build: "",
            osName: "iOS", osVersion: "17", deviceModel: "iPhone\u{0}16", time: Self.now, id: "not an id")
        #expect(event.code == "badcodewithquotesandspaces")
        #expect(event.build == "unknown")
        #expect(event.deviceModel == "iPhone16")
        #expect(ReportText.isEventID(event.id))
        // Every line still parses.
        for line in Self.lines(ReportEnvelope.encode(event, dsn: Self.dsn, now: Self.now)) { _ = try Self.object(line) }
    }

    @Test func fileNamesAreReducedToTheBaseName() {
        #expect(ReportFrame(module: "App", function: "f", filename: "/Users/a/b/File.swift", inApp: true).filename == "File.swift")
        #expect(ReportFrame(module: "App", function: "f", filename: "C:\\Users\\a\\File.swift", inApp: true).filename == "File.swift")
        #expect(ReportFrame(module: "/private/var/App.app/App", function: "f", inApp: true).module == "App")
        #expect(ReportFrame(module: "App", function: "f", filename: "File.swift", inApp: true).filename == "File.swift")
    }

    @Test func timeIsRoundedDownToTheMinute() {
        let event = Self.crash()
        #expect(event.time.timeIntervalSince1970 == 1_796_640_120)
        #expect(ReportText.rfc3339(Date(timeIntervalSince1970: 0)) == "1970-01-01T00:00:00Z")
        #expect(ReportText.rfc3339(Date(timeIntervalSince1970: 951_781_259)) == "2000-02-28T23:40:00Z")
    }

    @Test func framesAreLimited() {
        let many = (0..<500).map { ReportFrame(module: "M", function: "f\($0)", inApp: false) }
        #expect(Self.crash(frames: many).frames.count == ReportEvent.maxFrames)
        let bytes = ReportEnvelope.encode(Self.crash(frames: many), dsn: Self.dsn, now: Self.now).body.count
        #expect(ReportQueueRules.accepts(byteCount: bytes))
    }

    @Test func namesComeFromFixedTables() {
        #expect(CrashNames.exception(1) == "EXC_BAD_ACCESS")
        #expect(CrashNames.exception(nil) == "EXC_UNKNOWN")
        #expect(CrashNames.signal(11) == "SIGSEGV")
        #expect(CrashNames.signal(999) == "SIGUNKNOWN")
    }

    @Test func unknownServerCodesBecomeOther() {
        #expect(ReportCode(sendRejected: "no_peer_device") == .sendRejectedNoPeerDevice)
        #expect(ReportCode(sendRejected: "alice@example.org") == .sendRejectedOther)
        #expect(ReportCode(sendRejected: "stale_epoch") == .sendRejectedStaleEpoch)
    }

    @Test func errorsAreLimitedPerLaunch() {
        var limit = ReportRateLimit()
        let codes: [ReportCode] = [.chatsNoDataFolder, .chatsNoDataFolder, .mlsEngineUnavailable, .chatsDatabaseFailed,
                                   .chatsLocalDataFailed, .chatsMediaFolderFailed, .mlsStorageFailed]
        let allowed = codes.map { limit.allow($0) }
        #expect(allowed == [true, false, true, true, true, true, false])
    }
}

@Suite struct ReportQueueRulesTests {
    static let now = Date(timeIntervalSince1970: 2_000_000_000)

    @Test func sizeLimitIs64KB() {
        #expect(ReportQueueRules.accepts(byteCount: 64 * 1024))
        #expect(!ReportQueueRules.accepts(byteCount: 64 * 1024 + 1))
        #expect(!ReportQueueRules.accepts(byteCount: 0))
    }

    @Test func reportsOlderThanSevenDaysAreDeleted() {
        let fresh = QueuedReport(name: "a", created: Self.now.addingTimeInterval(-6 * 86400), attempts: 0)
        let old = QueuedReport(name: "b", created: Self.now.addingTimeInterval(-7 * 86400 - 1), attempts: 0)
        #expect(ReportQueueRules.deletions(from: [fresh, old], now: Self.now) == ["b"])
    }

    @Test func aReportTriedTwiceIsDeleted() {
        let once = QueuedReport(name: "a", created: Self.now, attempts: 1)
        let twice = QueuedReport(name: "b", created: Self.now, attempts: 2)
        #expect(ReportQueueRules.deletions(from: [once, twice], now: Self.now) == ["b"])
    }

    @Test func atMostTwentyKeptOldestGoFirst() {
        let entries = (0..<20).map { QueuedReport(name: "r\($0)", created: Self.now.addingTimeInterval(Double(-$0)), attempts: 0) }
        #expect(ReportQueueRules.deletions(from: entries, now: Self.now).isEmpty)
        // Room for one more: the oldest (r19) goes.
        #expect(ReportQueueRules.deletions(from: entries, now: Self.now, adding: 1) == ["r19"])
        let extra = entries + [QueuedReport(name: "x", created: Self.now.addingTimeInterval(-100), attempts: 0)]
        #expect(ReportQueueRules.deletions(from: extra, now: Self.now) == ["x"])
    }
}
