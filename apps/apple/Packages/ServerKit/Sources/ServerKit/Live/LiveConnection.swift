import AppCore
import Foundation

public actor LiveConnection {
    public nonisolated let events: AsyncStream<ServerEvent>
    public nonisolated let states: AsyncStream<ConnectionState>
    private let eventsOut: AsyncStream<ServerEvent>.Continuation
    private let statesOut: AsyncStream<ConnectionState>.Continuation

    private let client: ServerClient
    private let transport: any WebSocketTransport
    private let clock: any Clock<Duration>
    private var backoff: Backoff

    private var state: ConnectionState = .idle
    private var runTask: Task<Void, Never>?
    private var runID = 0
    private var channel: (any WebSocketChannel)?
    private var stable = false
    /// Set when this device itself closes a socket it found dead: the first reconnect after it has no back-off wait.
    private var reconnectAtOnce = false

    private var nextID = 0
    private var pending: [String: CheckedContinuation<Data?, Error>] = [:]
    private var timers: [String: Task<Void, Never>] = [:]
    private var sending: Set<String> = []
    private var early: [String: Result<Data?, Error>] = [:]

    /// While the account is suspended the socket is tried again this often (seconds).
    static let suspendedRetry = 60.0

    private enum Outcome: Sendable { case closed(Int?), pingTimeout }

    public init(
        client: ServerClient,
        transport: any WebSocketTransport,
        clock: any Clock<Duration> = ContinuousClock(),
        random: @escaping @Sendable (ClosedRange<Double>) -> Double = { Double.random(in: $0) }
    ) {
        self.client = client
        self.transport = transport
        self.clock = clock
        self.backoff = Backoff(random: random)
        (events, eventsOut) = AsyncStream.makeStream()
        (states, statesOut) = AsyncStream.makeStream()
    }

    public func start() {
        guard runTask == nil else { return }
        runID += 1
        let id = runID
        runTask = Task { await self.run(id) }
    }

    public func stop() async {
        reconnectAtOnce = false
        runID += 1
        runTask?.cancel()
        runTask = nil
        let ch = channel
        channel = nil
        failAllPending()
        await ch?.close(code: 1000)
        setState(.idle)
    }

    public func send(_ type: String, _ data: some Encodable & Sendable) async throws -> Data? {
        guard state == .connected, let ch = channel else { throw ServerError.network }
        nextID += 1
        let id = "c\(nextID)"
        let text: String
        do { text = try encodeFrame(type: type, id: id, data: data) } catch { throw ServerError.decoding() }
        sending.insert(id)
        do { try await ch.send(text) } catch {
            sending.remove(id)
            early[id] = nil
            throw ServerError.network
        }
        sending.remove(id)
        if let r = early.removeValue(forKey: id) { return try r.get() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data?, Error>) in
                if Task.isCancelled { cont.resume(throwing: CancellationError()); return }
                pending[id] = cont
                let clock = self.clock
                timers[id] = Task {
                    try? await clock.sleep(for: .seconds(10))
                    if !Task.isCancelled { await self.expire(id) }
                }
            }
        } onCancel: {
            Task { await self.cancelSend(id) }
        }
    }

    /// Checks that the open socket still works (a network change may have killed it): one ping, answered within
    /// 2 s. False when there is no connected socket; a socket that does not answer is closed, so the run loop
    /// reconnects it at once.
    public func probe() async -> Bool {
        guard state == .connected, let ch = channel else { return false }
        reconnectAtOnce = true
        let ok = await Self.pong(ch, clock, seconds: 2)
        if ok { reconnectAtOnce = false } else { await ch.close(code: 1001) }   // a ping that failed at once, like one that timed out
        return ok
    }

    /// For a caller whose send got no reply: closes the connected socket so the run loop connects afresh, with no
    /// wait. Does nothing unless the loop is running and a socket is connected: a connect in progress is not
    /// interrupted, and a connection that was stopped (sign-out, `stop()`) is never revived.
    public func reconnectIfConnected() async {
        guard runTask != nil, state == .connected, let ch = channel else { return }
        reconnectAtOnce = true
        await ch.close(code: 1001)
    }

    // MARK: - Run loop

    private func isCurrent(_ id: Int) -> Bool { id == runID && !Task.isCancelled }

    private func setState(_ s: ConnectionState) {
        guard s != state else { return }
        state = s
        statesOut.yield(s)
    }

    private func finish(_ id: Int, _ s: ConnectionState) {
        guard id == runID else { return }
        runTask = nil
        setState(s)
    }

    private func run(_ id: Int) async {
        var attempts = 0
        while isCurrent(id) {
            guard let endpoint = await client.liveEndpoint() else { return finish(id, .idle) }
            guard isCurrent(id) else { return }
            setState(.connecting)
            var code: Int?
            var suspendedUpgrade = false
            let generation = endpoint.generation
            let connectStarted = Date()
            do {
                let ch = try await transport.connect(url: endpoint.url, headers: endpoint.headers)
                guard isCurrent(id) else { await ch.close(code: 1000); return }
                channel = ch
                stable = false
                setState(.connected)
                AppEvent.log(.socket, attempts > 0 ? "resume" : "connect", .ok, .ms(since: connectStarted), .attempt(attempts))
                let clock = self.clock
                let stableTimer = Task {
                    try? await clock.sleep(for: .seconds(30))
                    if !Task.isCancelled { await self.markStable(id) }
                }
                let outcome = await runChannel(ch)
                stableTimer.cancel()
                guard isCurrent(id) else { return }
                channel = nil
                failAllPending()
                if case .closed(let c) = outcome { code = c }
                if case .pingTimeout = outcome {
                    AppEvent.log(.socket, "ping_timeout", .retry)
                } else {
                    AppEvent.log(.socket, "disconnect", code == 1000 ? .ok : .retry, .code(code ?? 0), .clean(code == 1000))
                }
            } catch {
                guard isCurrent(id) else { return }
                if let e = error as? ServerError {
                    AppEvent.log(.socket, "connect", .fail, .ms(since: connectStarted), .code(e.status), .err(error))
                } else {
                    AppEvent.log(.socket, "connect", .fail, .ms(since: connectStarted), .err(error))
                }
                if let e = error as? ServerError, e.status == 401 {
                    // Revoked only when a second call confirms it (SignOutReason); otherwise signed out, data kept.
                    let reason = await client.handleUpgradeUnauthorized(generation: generation)
                    return finish(id, reason == .revoked ? .revoked : .idle)
                }
                if let e = error as? ServerError, e.status == 403 {
                    // The upgrade's body may be unreadable (URLSession): without the code, one signed-in call decides.
                    if e.code == "account_suspended" {
                        await client.markSuspended()
                    } else {
                        await client.probeSuspension()
                    }
                    if await client.isSuspended { suspendedUpgrade = true }
                }
            }
            if suspendedUpgrade || code == 4004 {
                // Suspended is "not now": keep everything, try again in a minute, normal reconnect once it works.
                await client.markSuspended()
                guard isCurrent(id) else { return }
                stable = false
                setState(.suspended)
                do { try await clock.sleep(for: .seconds(Self.suspendedRetry)) } catch { return }
                continue
            }
            switch code {
            case 4001:
                return finish(id, .replaced)
            case 4003:
                finish(id, .revoked)
                await client.handleRevoked(generation: generation)
                return
            default: break
            }
            if stable { backoff.reset(); stable = false }
            if reconnectAtOnce {
                // We closed the dead socket ourselves (a failed probe): the server is not to blame, so no wait this once.
                reconnectAtOnce = false
                attempts += 1
                AppEvent.log(.socket, "reconnect", .retry, .attempt(attempts), .waitMs(0))
                continue
            }
            let wait = backoff.next()
            attempts += 1
            AppEvent.log(.socket, "reconnect", .retry, .attempt(attempts), .waitMs(Int(wait * 1000)))
            setState(.waiting(seconds: wait))
            do { try await clock.sleep(for: .seconds(wait)) } catch { return }
        }
    }

    /// Thirty seconds on an open socket: the server is not closing it with 4004, so a suspension is over.
    private func markStable(_ id: Int) async {
        guard id == runID else { return }
        stable = true
        await client.clearSuspended()
    }

    private func runChannel(_ ch: any WebSocketChannel) async -> Outcome {
        let clock = self.clock
        return await withTaskGroup(of: Outcome.self) { group in
            group.addTask {
                while !Task.isCancelled {
                    do { await self.handle(try await ch.receive()) } catch { break }
                }
                return .closed(await ch.closeCode)
            }
            group.addTask {
                while !Task.isCancelled {
                    do { try await clock.sleep(for: .seconds(25)) } catch { break }
                    if !(await Self.pong(ch, clock)) {
                        return Task.isCancelled ? .closed(nil) : .pingTimeout
                    }
                }
                return .closed(nil)
            }
            let first = await group.next() ?? .closed(nil)
            if case .pingTimeout = first { await ch.close(code: 1001) }
            group.cancelAll()
            return first
        }
    }

    /// True when the pong arrived within 10 s.
    private static func pong(_ ch: any WebSocketChannel, _ clock: any Clock<Duration>, seconds: Int = 10) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { (try? await ch.ping()) != nil }
            group.addTask {
                try? await clock.sleep(for: .seconds(seconds))
                // Close so a ping that ignores cancellation (a real socket) fails now, not at the TCP timeout.
                if !Task.isCancelled { await ch.close(code: 1001) }
                return false
            }
            let ok = await group.next() ?? false
            group.cancelAll()
            return ok
        }
    }

    // MARK: - Incoming frames and pending sends

    private func handle(_ text: String) {
        switch decodeFrame(text) {
        case .event(let e)?: eventsOut.yield(e)
        case .ack(let id, let data)?: resolve(id, .success(data))
        case .error(let id, let code)?: resolve(id, .failure(ServerError(status: 0, code: code)))
        case .malformed?, nil: break  // known-bad and unknown frames are dropped; nothing is logged
        }
    }

    private func resolve(_ id: String, _ result: Result<Data?, Error>) {
        if let c = pending.removeValue(forKey: id) {
            timers.removeValue(forKey: id)?.cancel()
            c.resume(with: result)
        } else if sending.contains(id) {
            early[id] = result
        }
    }

    private func cancelSend(_ id: String) {
        resolve(id, .failure(CancellationError()))
    }

    private func expire(_ id: String) {
        resolve(id, .failure(ServerError(status: 0, code: "timeout")))
    }

    private func failAllPending() {
        for id in Array(pending.keys) { resolve(id, .failure(ServerError.network)) }
        for id in sending { early[id] = .failure(ServerError.network) }
    }
}

/// What to do with the socket when the network path changes.
public enum SocketAfterNetworkChange: Equatable, Sendable {
    /// A connected socket may still work: probe it, and let the probe close it if it does not answer.
    case probe
    /// No working socket (connecting, or waiting out a back-off): start the connection loop again now.
    case restart
    /// Signed out, replaced, revoked, suspended: leave it.
    case leave

    public static func decide(_ state: ConnectionState) -> SocketAfterNetworkChange {
        switch state {
        case .connected: .probe
        case .connecting, .waiting: .restart
        default: .leave
        }
    }
}
