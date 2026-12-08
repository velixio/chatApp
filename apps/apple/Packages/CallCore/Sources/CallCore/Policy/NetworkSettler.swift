import Foundation
import AppCore

/// Debounces the network type the data-mode ceiling is built from. `NWPath.isExpensive` can flip on a Wi-Fi path for a
/// moment; each flip moved the ceiling between `high` and the mobile-data limit, which re-sent the video tier and
/// signalled the peer. Going offline, and the first report, apply at once; a change between wifi and mobile applies
/// only after it has lasted `settleSeconds`.
public struct NetworkSettler: Sendable, Equatable {
    public static let settleSeconds: TimeInterval = 3

    public struct Report: Sendable, Equatable {
        public var network: NetworkType
        public var meaningful: Bool
    }

    private var settled: NetworkType?
    private var pending: (type: NetworkType, since: Date, meaningful: Bool)?

    public init() {}

    public static func == (a: Self, b: Self) -> Bool {
        a.settled == b.settled && a.pending?.type == b.pending?.type && a.pending?.since == b.pending?.since
    }

    /// True while a change waits to settle: the caller should call `poll` again after `settleSeconds`.
    public var isPending: Bool { pending != nil }

    /// A raw path report. Returns what to apply now, if anything.
    public mutating func observe(_ type: NetworkType, meaningful: Bool, at now: Date) -> Report? {
        guard let current = settled else {
            settled = type
            return Report(network: type, meaningful: meaningful)
        }
        if type == current {
            // Back where we were: the flap is over. A real interface change still goes through.
            pending = nil
            return meaningful ? Report(network: type, meaningful: true) : nil
        }
        if type == .offline || current == .offline {
            pending = nil
            settled = type
            return Report(network: type, meaningful: meaningful)
        }
        if let p = pending, p.type == type {
            pending = (type, p.since, false)
        } else {
            pending = (type, now, false)
        }
        // Only the network type waits. A real handover (ICE restart) is reported at once, with the settled type, and
        // is never carried over to a later report.
        return meaningful ? Report(network: current, meaningful: true) : nil
    }

    /// Applies a pending change that has lasted long enough.
    public mutating func poll(at now: Date) -> Report? {
        guard let p = pending, now.timeIntervalSince(p.since) >= Self.settleSeconds else { return nil }
        pending = nil
        settled = p.type
        return Report(network: p.type, meaningful: p.meaningful)
    }
}
