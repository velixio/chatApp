import Foundation
import AppCore

/// How a hang-up is delivered: it goes ahead of the signals queued before it, and is retried for a short while.
public enum HangupOrdering {
    /// The effects of one batch with the hang-up taken out. `hangup` is true when the batch asked for one.
    public static func split(_ effects: [CallEffect]) -> (hangup: Bool, rest: [CallEffect]) {
        var found = false
        let rest = effects.filter { if case .sendHangup = $0 { found = true; return false }; return true }
        return (found, rest)
    }

    /// Queued effects that no longer matter once the call has ended locally: offers, candidates and restarts to the
    /// peer, and the work that produces an offer. Everything else (answer, decline, media close, history) stays.
    public static func pruned(_ effects: [CallEffect]) -> [CallEffect] {
        effects.filter { effect in
            switch effect {
            case .sendSignal(let p):
                switch p.kind {
                case .offer, .candidate, .renegotiate, .renegotiateAnswer, .modeChange: return false
                default: return true
                }
            case .makeOffer, .acceptOffer: return false
            default: return true
            }
        }
    }
}

/// How long and how often a failed hang-up is sent again. A server answer (even "no such call") ends it at once.
public struct HangupRetry: Sendable, Equatable {
    public var budget: Duration
    public var interval: Duration
    public init(budget: Duration = .seconds(10), interval: Duration = .milliseconds(500)) {
        self.budget = budget; self.interval = interval
    }
    public static let standard = HangupRetry()

    /// True for a failure that means the server never got the hang-up (socket down, no reply in time). A `CallError`
    /// is an answer from our own layer or the server's: sending again would not change it.
    public static func shouldRetry(_ error: Error) -> Bool { !(error is CallError) && !(error is CancellationError) }

    /// The wait before the next attempt, or nil when the budget has run out.
    public func wait(elapsed: Duration) -> Duration? {
        elapsed + interval < budget ? interval : nil
    }

    /// What is left of the budget for the next attempt itself.
    public func remaining(elapsed: Duration) -> Duration { max(.zero, budget - elapsed) }
}

/// The words of the once-per-call `calls.end` line.
public enum CallEndLog {
    public static func reason(_ r: CallEndReason) -> StaticString {
        switch r {
        case .hungUp: "hung_up"
        case .connectionLost: "connection_lost"
        case .declined: "declined"
        case .missed: "missed"
        case .answeredElsewhere: "answered_elsewhere"
        case .failed: "failed"
        }
    }

    /// Who ended the call: the connection timeout, the peer (the server told us), or this device.
    public static func by(reason: CallEndReason, input: CallInput) -> StaticString {
        if reason == .connectionLost { return "timeout" }
        switch input {
        case .server: return "remote"
        case .tick: return "timeout"
        default: return "local"
        }
    }
}
