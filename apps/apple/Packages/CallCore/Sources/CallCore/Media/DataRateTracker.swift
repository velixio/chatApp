import Foundation

/// Live data rates in bytes per second.
public struct DataRate: Sendable, Equatable {
    public var sendingBytesPerSecond: Int64
    public var receivingBytesPerSecond: Int64
    public static let zero = DataRate(sendingBytesPerSecond: 0, receivingBytesPerSecond: 0)
    public init(sendingBytesPerSecond: Int64, receivingBytesPerSecond: Int64) {
        self.sendingBytesPerSecond = sendingBytesPerSecond; self.receivingBytesPerSecond = receivingBytesPerSecond
    }
}

/// Turns the media stats' running byte counters into a rate, from the change since the previous sample.
public struct DataRateTracker: Sendable {
    private var previous: (sent: Int64, received: Int64, at: Date)?
    public init() {}

    public mutating func reset() { previous = nil }

    /// The first sample, a zero or backwards interval and a counter that went back give zero.
    public mutating func ingest(_ stats: MediaStats, at: Date) -> DataRate {
        let sent = stats.wireBytesSent, received = stats.wireBytesReceived
        defer { previous = (sent, received, at) }
        guard let p = previous else { return .zero }
        let seconds = at.timeIntervalSince(p.at)
        guard seconds > 0, sent >= p.sent, received >= p.received else { return .zero }
        return DataRate(sendingBytesPerSecond: Int64((Double(sent - p.sent) / seconds).rounded()),
                        receivingBytesPerSecond: Int64((Double(received - p.received) / seconds).rounded()))
    }
}
