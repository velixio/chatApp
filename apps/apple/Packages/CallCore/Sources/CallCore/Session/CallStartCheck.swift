import Foundation

/// Asked before a call is set up: does this server have call relays at all? A server without them answers
/// `calls_disabled` (`CallError.disabled`). Then no call screen opens and no call line is written; the screen that
/// started the call shows an alert instead. Anything else, a network error included, is not "calls off": the call
/// starts and goes on, or fails, as it always did.
public enum CallStartCheck: Equatable, Sendable {
    case go, callsOff, suspended

    /// Asks for the ICE servers. The answer is kept by `IceServerCache`, so the call's own setup does not ask again.
    /// A check that takes longer than `limit` gives way: the call proceeds as it did before the check existed.
    public static func run(_ signaling: CallSignaling, limit: Duration = .seconds(1)) async -> CallStartCheck {
        await withTaskGroup(of: CallStartCheck.self) { group in
            group.addTask {
                do {
                    _ = try await signaling.iceServers()
                    return .go
                } catch CallError.disabled {
                    return .callsOff
                } catch CallError.suspended {
                    return .suspended
                } catch {
                    return .go
                }
            }
            group.addTask {
                try? await Task.sleep(for: limit)
                return .go
            }
            let first = await group.next() ?? .go
            group.cancelAll()
            return first
        }
    }

    /// Starts the call only when the server has calls on; otherwise tells the caller's screen (`callsOff`).
    @MainActor
    public static func startIfAllowed(_ signaling: CallSignaling, start: @MainActor () -> Void,
                                      callsOff: @MainActor () -> Void,
                                      suspended: @MainActor () -> Void = {}) async {
        switch await run(signaling) {
        case .go: start()
        case .callsOff: callsOff()
        case .suspended: suspended()
        }
    }
}

/// Holds the ICE servers of the call being set up, so the check before the call and the call's own setup share one
/// request. Kept for a minute at most, and never past the credentials' life minus a safety margin.
public actor IceServerCache {
    private let now: @Sendable () -> Date
    private var servers: [IceServer]?
    private var lastGood: [IceServer]?   // the last fetch, kept past its expiry
    private var refreshAt = Date.distantPast
    private var inFlight: Task<[IceServer], Error>?

    public init(now: @escaping @Sendable () -> Date = { Date() }) { self.now = now }

    public func servers(fetch: @escaping @Sendable () async throws -> (servers: [IceServer], ttl: Int)) async throws -> [IceServer] {
        if let servers, now() < refreshAt { return servers }
        if let inFlight { return try await inFlight.value }
        let task = Task<[IceServer], Error> {
            let r = try await fetch()
            await self.store(r.servers, ttl: r.ttl)
            return r.servers
        }
        inFlight = task
        do {
            let result = try await task.value
            inFlight = nil
            return result
        } catch {
            inFlight = nil
            throw error
        }
    }

    private static let keepFor: TimeInterval = 60
    private static let margin: TimeInterval = 30

    /// The last servers fetched, valid or not: credentials near or past expiry may still be accepted by the relay.
    public func lastKnown() -> [IceServer]? { lastGood }

    private func store(_ s: [IceServer], ttl: Int) {
        lastGood = s
        // Never past the credentials' life: the shorter of a minute and the lifetime minus a safety margin; with
        // too little left, nothing is kept.
        let keep = min(Self.keepFor, TimeInterval(ttl) - Self.margin)
        guard keep > 0 else { servers = nil; return }
        servers = s
        refreshAt = now().addingTimeInterval(keep)
    }
}
