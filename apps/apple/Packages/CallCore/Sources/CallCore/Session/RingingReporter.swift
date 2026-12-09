import Foundation
import AppCore

/// Callee side: tells the caller that this device's ring UI is showing (`call.ringing`), once per call.
/// A notice only: a failure is logged by kind and dropped. No retry, and it never starts the connection
/// (a push-woken device that is not connected within the ring just skips it).
public final class RingingReporter: @unchecked Sendable {
    private let signaling: any CallSignaling
    private let connection: any CallConnection
    private let window: Duration
    private let poll: Duration
    private let lock = NSLock()
    private var sent: [String] = []   // newest last, capped
    private static let remembered = 16

    public init(signaling: any CallSignaling, connection: any CallConnection,
                window: Duration = .seconds(45), poll: Duration = .milliseconds(250)) {
        self.signaling = signaling; self.connection = connection; self.window = window; self.poll = poll
    }

    /// Call when the ring UI has been shown for a verified incoming call. `stillRinging` is asked before sending, so
    /// a call that was answered, declined or ended while waiting for the socket sends nothing.
    public func ringing(callID: String, stillRinging: @escaping @Sendable () async -> Bool) async {
        let first = lock.withLock { () -> Bool in
            if sent.contains(callID) { return false }
            sent.append(callID)
            if sent.count > Self.remembered { sent.removeFirst() }
            return true
        }
        guard first else { return }
        var waited = Duration.zero
        while !(await connection.isConnected) {
            guard waited < window, (try? await Task.sleep(for: poll)) != nil else { return }
            waited += poll
        }
        guard !Task.isCancelled, await stillRinging() else { return }
        do { try await signaling.ringing(callID: callID) } catch {
            AppEvent.log(.calls, "ringing", .fail, .err(error))
        }
    }
}

/// Whether a ringing report may go out for a caller. Shared by the socket and push paths, so both apply the rule
/// `ChatStore.incomingCall` applies to the socket ring (not blocked, a saved contact), without its side effects
/// (it records missed calls and creates message requests). It never decides whether the call itself rings.
public enum RingingReportRule {
    /// - savedContact: the caller as the store knows them; nil when the store cannot tell yet (not ready) or the
    ///   caller is a stranger. Both mean no report.
    public static func shouldReport(callerID: String, blockedIDs: Set<String>, savedContact: Contact?) -> Bool {
        guard let savedContact, savedContact.id == callerID else { return false }
        return !blockedIDs.contains(callerID)
    }
}
