import Foundation

/// Reconnect through the relay (spec 2026-12-09-reconnect-through-relay). The first two restarts of a call use the
/// normal policy; from the third on, the call is relay-only until it ends. Without a relay nothing changes.
public struct RelayEscalation: Sendable, Equatable {
    public static let relayOnlyFromAttempt = 3

    public private(set) var relayAvailable: Bool
    public private(set) var attempts = 0
    public private(set) var isRelayOnly = false

    public init(relayAvailable: Bool = false) { self.relayAvailable = relayAvailable }

    public mutating func setRelayAvailable(_ on: Bool) { relayAvailable = on }

    /// The call connected again: the next reconnect starts a new episode. Relay-only, once on, stays on.
    public mutating func recovered() { attempts = 0 }

    /// Counts one reconnect restart. Returns the attempt number when the call must switch to relay-only now
    /// (once per call), otherwise nil.
    public mutating func restartStarted() -> Int? {
        attempts += 1
        guard relayAvailable, !isRelayOnly, attempts >= Self.relayOnlyFromAttempt else { return nil }
        isRelayOnly = true
        return attempts
    }
}
