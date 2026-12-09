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
    /// The longest one attempt may wait for the server's reply: a silently dead socket gives no error, so the first
    /// attempt must not use the whole budget.
    public var attemptLimit: Duration
    public init(budget: Duration = .seconds(10), interval: Duration = .milliseconds(500), attemptLimit: Duration = .seconds(3)) {
        self.budget = budget; self.interval = interval; self.attemptLimit = attemptLimit
    }
    public static let standard = HangupRetry()
    /// A call signal sent while the socket is reconnecting waits this long for it, trying again every 100 ms.
    public static let signal = HangupRetry(budget: .seconds(5), interval: .milliseconds(100), attemptLimit: .seconds(5))

    /// True only for a transport failure: the server never got the frame (socket down, no reply in time). Any reply
    /// from the server is final (`CallError`, except `.notConnected`), for signals and hang-ups alike.
    public static func shouldRetry(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let e = error as? CallError { return e == .notConnected }
        return true
    }

    /// Sorts an error code from the signaling layer: nil for a transport failure (`network`, `timeout`), otherwise the
    /// server's reply as a `CallError`, which is final.
    public static func serverReply(code: String) -> CallError? {
        switch code {
        case "network", "timeout": nil
        case "internal", "unavailable", "server_error", "bad_gateway": nil   // the server failed: try again
        case "calls_disabled": .disabled
        case "not_found": .notFound
        case "account_suspended": .suspended
        default: .rejected
        }
    }

    /// The wait before the next attempt, or nil when the budget has run out.
    public func wait(elapsed: Duration) -> Duration? {
        elapsed + interval < budget ? interval : nil
    }

    /// What is left of the budget for the next attempt itself.
    public func remaining(elapsed: Duration) -> Duration { max(.zero, budget - elapsed) }

    /// How long the next attempt may take: what is left of the budget, at most `attemptLimit`.
    public func limit(elapsed: Duration) -> Duration { min(remaining(elapsed: elapsed), attemptLimit) }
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
