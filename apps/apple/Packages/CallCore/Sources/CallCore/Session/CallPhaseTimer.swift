import Foundation

/// Phase-timing lines for one call: `call.tap`, `ring.received`, `ice.connected` and so on, each logged once as
/// `call.phase <name> call=<first 8 of id> role=<caller|callee> t=<ms since the first mark>`. The category is
/// the call log's, so the lines are uploaded with the app logs. Used to find where a call's setup time goes.
public struct CallPhaseTimer: Sendable {
    public static let names: [String] = [
        "call.tap", "turn.fetched", "pc.configured", "camera.first_local_frame", "invite.sent", "ring.received",
        "offer.ready", "answer.tapped", "answer.sent", "answered.received", "ice.checking", "ice.connected",
        "audio.activated", "audio.first_packet", "remote.first_frame",
    ]

    private let short: String
    private let role: String
    private let clock: Clock
    private var origin: Date?
    private var seen: Set<String> = []

    public init(callID: String, caller: Bool, clock: Clock) {
        short = String(callID.prefix(8))
        role = caller ? "caller" : "callee"
        self.clock = clock
    }

    /// The log line for `name`, or nil when it was logged already. The first mark is t=0.
    /// `at` is when the phase really happened (the button press), when that is earlier than now.
    public mutating func mark(_ name: String, at when: Date? = nil) -> String? {
        guard seen.insert(name).inserted else { return nil }
        let now = when ?? clock.now
        let start = origin ?? now
        origin = start
        let ms = Int((now.timeIntervalSince(start) * 1000).rounded())
        return "call.phase \(name) call=\(short) role=\(role) t=\(ms)"
    }
}
