import Foundation

public final class FakeCallSignaling: CallSignaling, @unchecked Sendable {
    public let events: AsyncStream<CallServerEvent>
    private let continuation: AsyncStream<CallServerEvent>.Continuation
    private let lock = NSLock()
    private var _sent: [(frame: String, callID: String, payload: Data?)] = []
    private var _ice: [IceServer] = []
    private var _statusResult: CallStatus = .ringing

    public init() {
        (events, continuation) = AsyncStream.makeStream(of: CallServerEvent.self)
    }
    public var sent: [(frame: String, callID: String, payload: Data?)] { lock.lock(); defer { lock.unlock() }; return _sent }
    public var ice: [IceServer] {
        get { lock.lock(); defer { lock.unlock() }; return _ice }
        set { lock.lock(); _ice = newValue; lock.unlock() }
    }
    public var statusResult: CallStatus {
        get { lock.lock(); defer { lock.unlock() }; return _statusResult }
        set { lock.lock(); _statusResult = newValue; lock.unlock() }
    }
    private var _hangupFailures = 0
    private var _hangupAttempts = 0
    private var _hangupError: Error?
    private var _holdSignals = false
    private var _dead = false
    private var _reconnects = 0
    private var _signalFailures = 0
    private var _signalError: Error?
    public var signalAttempts: Int { lock.lock(); defer { lock.unlock() }; return _signalAttemptCount }
    private var _signalAttemptCount = 0
    /// While true, hang-ups and signals get no reply at all (a silently dead socket) until `reconnect()`.
    public var socketDead: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _dead }
        set { lock.lock(); _dead = newValue; lock.unlock() }
    }
    public var reconnects: Int { lock.lock(); defer { lock.unlock() }; return _reconnects }
    /// The next `n` signals fail at once (socket reconnecting).
    public func failSignals(_ n: Int, with error: Error? = nil) { lock.lock(); _signalFailures = n; _signalError = error; lock.unlock() }
    public func reconnect() async { lock.withLock { _reconnects += 1; _dead = false } }
    /// The next `n` hang-ups fail with `error` (default: a transport failure) before one succeeds.
    public func failHangups(_ n: Int, with error: Error? = nil) { lock.lock(); _hangupFailures = n; _hangupError = error; lock.unlock() }
    public var hangupAttempts: Int { lock.lock(); defer { lock.unlock() }; return _hangupAttempts }
    /// While true, `signal` waits (a slow server reply), so later signals queue up behind it.
    public var holdSignals: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _holdSignals }
        set { lock.lock(); _holdSignals = newValue; lock.unlock() }
    }
    public struct Unreachable: Error {}
    public func emit(_ event: CallServerEvent) { continuation.yield(event) }
    private func record(_ frame: String, _ callID: String, _ payload: Data?) {
        lock.lock(); _sent.append((frame, callID, payload)); lock.unlock()
    }

    public func invite(callID: String, to accountID: String, video: Bool, payload: Data) async throws { record("call.invite", callID, payload) }
    public func answer(callID: String, payload: Data) async throws { record("call.answer", callID, payload) }
    public func signal(callID: String, payload: Data) async throws {
        while holdSignals || socketDead { try await Task.sleep(for: .milliseconds(2)) }
        let failure: Error?? = lock.withLock {
            _signalAttemptCount += 1
            guard _signalFailures > 0 else { return .none }
            _signalFailures -= 1; return .some(_signalError)
        }
        if let failure { throw failure ?? Unreachable() }
        record("call.signal", callID, payload)
    }
    public func decline(callID: String) async throws { record("call.decline", callID, nil) }
    public func hangup(callID: String) async throws {
        while socketDead { try await Task.sleep(for: .milliseconds(2)) }
        let failure: Error?? = lock.withLock {
            _hangupAttempts += 1
            guard _hangupFailures > 0 else { return .none }
            _hangupFailures -= 1
            return .some(_hangupError)
        }
        if let failure { throw failure ?? Unreachable() }
        record("call.hangup", callID, nil)
    }
    private var _ringingError: Error?
    public var ringingError: Error? {
        get { lock.lock(); defer { lock.unlock() }; return _ringingError }
        set { lock.lock(); _ringingError = newValue; lock.unlock() }
    }
    public func ringing(callID: String) async throws {
        if let e = ringingError { throw e }
        record("call.ringing", callID, nil)
    }
    public func status(callID: String) async throws -> CallStatus { statusResult }
    public func iceServers() async throws -> [IceServer] { ice }
}
