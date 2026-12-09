import Foundation

public enum CallServerEvent: Sendable, Equatable {
    case ring(callID: String, fromAccountID: String, fromDeviceID: String, video: Bool, payload: Data)
    case answered(callID: String, deviceID: String, payload: Data)
    case signal(callID: String, fromDeviceID: String, payload: Data)   // server spec §7.3: signals carry their sender device
    case ended(callID: String, reason: String)
    /// A device of the callee reports that its ring UI is showing (a notice only; no call state changes).
    case ringing(callID: String)
}
public enum CallStatus: Sendable, Equatable { case ringing, answered, ended(reason: String), unknown }
public enum CallError: Error, Equatable { case disabled, fingerprintMismatch, notFound, notConnected, suspended
    /// The server answered and said no (any other error reply). Final: sending again changes nothing.
    case rejected
}

public protocol CallSignaling: Sendable {
    var events: AsyncStream<CallServerEvent> { get }
    func invite(callID: String, to accountID: String, video: Bool, payload: Data) async throws
    func answer(callID: String, payload: Data) async throws
    func signal(callID: String, payload: Data) async throws
    func decline(callID: String) async throws
    func hangup(callID: String) async throws
    /// Callee device: tells the caller this device is ringing. Best effort: the caller ignores a failure.
    func ringing(callID: String) async throws
    func status(callID: String) async throws -> CallStatus
    func iceServers() async throws -> [IceServer]
    /// The last servers fetched, even when their credentials are about to expire or have; nil when none were fetched.
    /// A call whose fetch failed tries these before going on without any.
    func cachedIceServers() async -> [IceServer]?
    /// Forces the socket to connect afresh. Called after a send got no reply (a silently dead socket); a no-op by default.
    func reconnect() async
}

public extension CallSignaling {
    func cachedIceServers() async -> [IceServer]? { nil }
    func reconnect() async {}
    func ringing(callID: String) async throws {}
}
