import Foundation
import CallCore
import ServerKit

/// `CallSignaling` over the server's WebSocket and `GET /v1/turn`.
/// `LiveConnection.events` has one consumer (AppModel), so AppModel forwards each event here with `ingest(_:)`.
final class LiveCallSignaling: CallSignaling {
    let events: AsyncStream<CallServerEvent>
    private let continuation: AsyncStream<CallServerEvent>.Continuation
    private let connection: LiveConnection
    private let client: ServerClient
    private let turn: IceServerCache

    init(connection: LiveConnection, client: ServerClient, now: @escaping @Sendable () -> Date = { Date() }) {
        (events, continuation) = AsyncStream.makeStream(of: CallServerEvent.self)
        self.connection = connection
        self.client = client
        self.turn = IceServerCache(now: now)
    }

    deinit { continuation.finish() }

    /// Maps call events and yields them; other events are ignored.
    func ingest(_ event: ServerEvent) {
        if let mapped = FrameMapping.event(Self.wire(event)) { continuation.yield(mapped) }
    }

    static func wire(_ e: ServerEvent) -> CallWireEvent {
        switch e {
        case let .callRing(callID, from, device, video, payload):
            return .ring(callID: callID, fromAccountID: from, fromDeviceID: device, video: video, payload: payload)
        case let .callAnswered(callID, device, payload): return .answered(callID: callID, deviceID: device, payload: payload)
        case let .callSignal(callID, device, payload): return .signal(callID: callID, fromDeviceID: device, payload: payload)
        case let .callEnded(callID, reason): return .ended(callID: callID, reason: reason)
        case let .callRinging(callID): return .ringing(callID: callID)
        case .inbox, .deviceRevoked, .conversationEphemeral: return .other
        }
    }

    func invite(callID: String, to accountID: String, video: Bool, payload: Data) async throws {
        let f = FrameMapping.frame(invite: callID, to: accountID, video: video, payload: payload)
        try await send(f)
    }

    func answer(callID: String, payload: Data) async throws { try await send(FrameMapping.frame(answer: callID, payload: payload)) }
    func signal(callID: String, payload: Data) async throws { try await sendFinalReply(FrameMapping.frame(signal: callID, payload: payload)) }
    func decline(callID: String) async throws { try await send(FrameMapping.frame("call.decline", callID: callID)) }
    /// A server answer of "bad request" means the call is already over there (a hang-up sent twice): done, not an error.
    func hangup(callID: String) async throws {
        // Only "bad request" means the call is over there. A server failure ("internal") is retried by the runner; not
        // found, calls off and suspended are final and logged as what they are; any other reply is a final failure.
        try await sendFinalReply(FrameMapping.frame("call.hangup", callID: callID), doneOn: "bad_request")
    }

    /// A send got no reply: the socket may be dead without knowing it. Closes it if it is connected, and the one
    /// connection loop connects afresh at once. Never starts a connection that was stopped.
    func reconnect() async { await connection.reconnectIfConnected() }

    /// Any reply, error or not, is ignored by the caller of this: an old server that does not know the frame says
    /// `bad_request`, which must cause no error and no retry.
    func ringing(callID: String) async throws { try await send(FrameMapping.frame("call.ringing", callID: callID)) }

    func status(callID: String) async throws -> CallStatus {
        let f = FrameMapping.frame("call.status", callID: callID)
        do {
            guard let ack = try await connection.send(f.type, f.data) else { return .unknown }
            return FrameMapping.status(fromAck: ack)
        } catch let e as ServerError {
            if e.code == "network" { throw e }
            return FrameMapping.status(fromErrorCode: e.code)
        }
    }

    func cachedIceServers() async -> [CallCore.IceServer]? { await turn.lastKnown() }

    func iceServers() async throws -> [CallCore.IceServer] {
        // One request per call: the check before the call (`CallStartCheck`) and the call's own setup share it.
        let client = client
        do {
            return try await turn.servers {
                let creds = try await client.turnCredentials()
                let servers = creds.iceServers.map { CallCore.IceServer(urls: $0.urls, username: $0.username, credential: $0.credential) }
                return (servers, creds.ttl)
            }
        } catch {
            throw Self.callError(error)
        }
    }

    private func send(_ f: (type: String, data: [String: FrameValue])) async throws {
        do { _ = try await connection.send(f.type, f.data) } catch { throw Self.callError(error) }
    }

    /// For calls that are retried on a transport failure: a reply from the server (any error code but `network` and
    /// `timeout`) becomes a `CallError`, which the runner never retries.
    private func sendFinalReply(_ f: (type: String, data: [String: FrameValue]), doneOn: String? = nil) async throws {
        do { _ = try await connection.send(f.type, f.data) } catch {
            if let e = error as? ServerError, e.code == doneOn { return }
            guard let e = error as? ServerError, let reply = HangupRetry.serverReply(code: e.code) else { throw error }
            let mapped = Self.callError(error)
            throw mapped is CallError ? mapped : reply
        }
    }

    private static func callError(_ error: Error) -> Error {
        guard let e = error as? ServerError else { return error }
        switch e.code {
        case "calls_disabled": return CallError.disabled
        case "not_found": return CallError.notFound
        case ServerError.suspended.code: return CallError.suspended
        default: return e
        }
    }
}
