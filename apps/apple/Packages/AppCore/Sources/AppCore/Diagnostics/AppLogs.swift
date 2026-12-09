import Foundation

/// App logs on the server (spec 2026-12-08-app-logs-upload). Pure decisions; the app reads OSLogStore.

public enum AppLogLevel: String, Codable, Sendable {
    case debug, info, notice, error, fault
    /// An app crash from MetricKit (`CrashLogLine`).
    case crash

    /// Maps `OSLogEntryLog.Level.rawValue` (undefined 0, debug 1, info 2, notice 3, error 4, fault 5).
    /// Undefined and unknown values are `info`; anything above fault stays `fault`.
    public init(osLogRaw: Int) {
        switch osLogRaw {
        case 1: self = .debug
        case 3: self = .notice
        case 4: self = .error
        case 5...: self = .fault
        default: self = .info
        }
    }

    public var isErrorOrWorse: Bool { self == .error || self == .fault || self == .crash }
}

/// One log line. `msg` is cut at 2,000 characters.
public struct AppLogLine: Codable, Equatable, Sendable {
    public static let maxMessageLength = 2000
    /// Crash lines carry a call stack, so they may be longer.
    public static let maxCrashMessageLength = 30_000
    public var at: Date
    public var level: AppLogLevel
    public var cat: String
    public var msg: String

    public init(at: Date, level: AppLogLevel, cat: String, msg: String) {
        self.at = at; self.level = level; self.cat = cat
        let limit = level == .crash ? Self.maxCrashMessageLength : Self.maxMessageLength
        self.msg = msg.count > limit ? String(msg.prefix(limit)) : msg
    }
}

public enum AppLogFilter {
    /// Keeps entries of the bundle identifier, `app.messenger`, or a subsystem under the bundle identifier, at any
    /// level. Lines of other subsystems (system frameworks, WebRTC) only at fault level (spec
    /// 2026-12-08-app-logging-coverage), so system noise does not crowd out our own lines.
    public static func keep(subsystem: String, level: AppLogLevel, bundleID: String) -> Bool {
        if subsystem == "app.messenger" { return true }
        if !bundleID.isEmpty, subsystem == bundleID || subsystem.hasPrefix(bundleID) { return true }
        return level == .fault || level == .crash
    }

    /// `subsystem/category`, or the subsystem alone when the category is empty.
    public static func cat(subsystem: String, category: String) -> String {
        if subsystem.isEmpty { return category }
        return category.isEmpty ? subsystem : "\(subsystem)/\(category)"
    }
}

public enum AppLogTrigger: Sendable { case foreground, background, callEnd }

/// The on-device queue, the read cursor and the upload schedule.
public struct AppLogQueue: Codable, Equatable, Sendable {
    public static let cap = 20_000
    public static let batchSize = 2_000
    public static let foregroundInterval: TimeInterval = 120
    public static let retryInterval: TimeInterval = 60
    public static let callEndDelay: TimeInterval = 10

    public private(set) var lines: [AppLogLine] = []
    /// Date of the newest entry read so far; the next read starts here.
    public private(set) var cursor: Date?
    public private(set) var lastSuccess: Date?
    public private(set) var lastFailure: Date?

    public init() {}

    /// Adds lines read from the log; the cap drops the oldest. `newest` moves the cursor forward only.
    public mutating func add(_ new: [AppLogLine], newest: Date?) {
        lines.append(contentsOf: new)
        if lines.count > Self.cap { lines.removeFirst(lines.count - Self.cap) }
        if let newest, cursor.map({ newest > $0 }) ?? true { cursor = newest }
    }

    public func uploadDue(now: Date, trigger: AppLogTrigger) -> Bool {
        guard !lines.isEmpty else { return false }
        if let lastFailure, now.timeIntervalSince(lastFailure) < Self.retryInterval { return false }
        switch trigger {
        case .background, .callEnd: return true
        case .foreground:
            guard let lastSuccess else { return true }
            return now.timeIntervalSince(lastSuccess) >= Self.foregroundInterval
        }
    }

    /// Up to 2,000 lines, oldest first.
    public func nextBatch() -> [AppLogLine]? {
        lines.isEmpty ? nil : Array(lines.prefix(Self.batchSize))
    }

    public mutating func sent(_ batch: [AppLogLine]) {
        lines.removeFirst(min(batch.count, lines.count))
    }

    /// Sign-out: forget every waiting line. The cursor moves to `now`, so lines logged before it (the old account's)
    /// are never read into the queue again.
    public mutating func clear(now: Date) {
        lines = []
        lastFailure = nil
        if cursor.map({ now > $0 }) ?? true { cursor = now }
    }

    public mutating func uploadSucceeded(at: Date) { lastSuccess = at; lastFailure = nil }
    public mutating func uploadFailed(at: Date) { lastFailure = at }

    public func encoded() throws -> Data { try JSONEncoder().encode(self) }
    public static func decode(_ data: Data) -> AppLogQueue? { try? JSONDecoder().decode(AppLogQueue.self, from: data) }
}

public struct AppLogsInfo: Equatable, Sendable {
    public var platform: String, appVersion: String, appBuild: String
    public init(platform: String, appVersion: String, appBuild: String) {
        self.platform = platform; self.appVersion = appVersion; self.appBuild = appBuild
    }
}

/// The POST body: `{"platform","appVersion","appBuild","lines":[{"at","level","cat","msg"}]}`.
public enum AppLogsBody {
    public static func timestamp(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    /// The server accepts at most 2 MiB after decompression; the app stays well under it.
    public static let maxBodyBytes = 1_500_000
    public static let maxCatLength = 200

    /// The server's limits: no NUL characters, `cat` 1 to 200 characters, `msg` cut by level.
    static func sanitized(_ line: AppLogLine) -> AppLogLine {
        var cat = line.cat.replacingOccurrences(of: "\0", with: "")
        if cat.isEmpty { cat = "unknown" }
        if cat.count > maxCatLength { cat = String(cat.prefix(maxCatLength)) }
        return AppLogLine(at: line.at, level: line.level, cat: cat, msg: line.msg.replacingOccurrences(of: "\0", with: ""))
    }

    /// Encodes the longest start of `lines` whose body fits `maxBodyBytes` (at least one line) and says how many
    /// lines it holds. The rest goes in the next batch, so a noisy call never makes a body the server refuses.
    public static func encodeFitting(_ lines: [AppLogLine], info: AppLogsInfo) throws -> (body: Data, count: Int) {
        var count = lines.count
        while true {
            let body = try encode(Array(lines.prefix(count)), info: info)
            if body.count <= maxBodyBytes || count <= 1 { return (body, count) }
            count = max(1, count / 2)
        }
    }

    public static func encode(_ lines: [AppLogLine], info: AppLogsInfo) throws -> Data {
        let items: [[String: String]] = lines.map(sanitized).map {
            ["at": timestamp($0.at), "level": $0.level.rawValue, "cat": $0.cat, "msg": $0.msg]
        }
        let body: [String: Any] = [
            "platform": info.platform, "appVersion": info.appVersion, "appBuild": info.appBuild, "lines": items,
        ]
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }
}
