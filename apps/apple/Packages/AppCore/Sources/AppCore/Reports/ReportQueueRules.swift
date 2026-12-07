import Foundation

/// A report kept in the app's own storage until it is sent.
public struct QueuedReport: Equatable, Sendable {
    public let name: String
    public let created: Date
    /// Sends already tried.
    public let attempts: Int

    public init(name: String, created: Date, attempts: Int) {
        self.name = name
        self.created = created
        self.attempts = attempts
    }
}

/// Limits of the report queue: 20 reports, 64 KB each, 7 days; one attempt plus one retry at the next launch.
public enum ReportQueueRules {
    public static let maxReports = 20
    public static let maxBytes = 64 * 1024
    public static let maxAge: TimeInterval = 7 * 24 * 3600
    public static let maxAttempts = 2

    /// A report over the size limit is dropped, never cut.
    public static func accepts(byteCount: Int) -> Bool { byteCount > 0 && byteCount <= maxBytes }

    /// Names to delete now: reports older than 7 days or already tried twice, then the oldest ones until
    /// there is room for `adding` new reports.
    public static func deletions(from entries: [QueuedReport], now: Date, adding: Int = 0) -> [String] {
        var gone: [String] = []
        var kept: [QueuedReport] = []
        for entry in entries {
            if now.timeIntervalSince(entry.created) > maxAge || entry.attempts >= maxAttempts {
                gone.append(entry.name)
            } else {
                kept.append(entry)
            }
        }
        let room = max(0, maxReports - adding)
        if kept.count > room {
            let oldestFirst = kept.sorted { ($0.created, $0.name) < ($1.created, $1.name) }
            gone += oldestFirst.prefix(kept.count - room).map(\.name)
        }
        return gone
    }
}
