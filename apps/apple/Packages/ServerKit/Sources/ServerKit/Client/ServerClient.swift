import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum Auth: Sendable { case none, session }

/// Why the server ended the session. Ruling (decision log, 2026-10-28): only `revoked` wipes local data. It is a 4003
/// close, or a 401 whose body is the server's own `unauthorized` error and that a second authenticated call
/// (`GET /v1/me`) confirms; for a 401 on the WebSocket upgrade, whose body is not read, the second call decides.
/// Any other 401 is `sessionEnded`: signed out, data kept.
public enum SignOutReason: Equatable, Sendable { case revoked, sessionEnded }

public actor ServerClient {
    let baseURL: URL
    let session: SessionStore
    private let transport: HTTPTransport
    private var onUnauthorized: (@Sendable (SignOutReason) async -> Void)?
    /// Set once a 401 has been handled; stays set until the next `SessionStore.save`.
    private var signedOutAtGeneration: Int?
    /// The reason given for that sign-out; nil while its confirming call is in flight.
    private var signedOutReason: SignOutReason?
    /// A 4003 arrived while the confirming call was in flight: the sign-out wipes whatever the call says.
    private var revokedWhileConfirming = false
    /// The server answered `account_suspended` and nothing has succeeded since. Transient, like being offline: nothing
    /// is signed out or wiped, and signed-in requests are paced to one a minute (`suspendedPacing`).
    private var suspended = false
    private var lastSuspendedSend: Date?
    /// The session generation the suspension was seen under: a new sign-in starts clean.
    private var suspendedGeneration = 0
    private var onSuspendedChange: (@Sendable (Bool) async -> Void)?
    private let now: @Sendable () -> Date
    /// The `X-App-Version` value (see `AppVersionHeader`); nil sends no header.
    let appVersion: String?
    /// While suspended, a signed-in request goes out at most this often (seconds).
    static let suspendedPacing: TimeInterval = 60

    public init(host: String, session: SessionStore, transport: HTTPTransport = URLSessionTransport(),
                now: @escaping @Sendable () -> Date = { Date() }, appVersion: String? = nil) {
        self.appVersion = appVersion
        var c = URLComponents()
        c.scheme = "https"
        c.host = host
        self.baseURL = c.url ?? URL(string: "https://invalid.invalid")!
        self.session = session
        self.transport = transport
        self.now = now
    }

    #if DEBUG
    @_spi(Testing) public init(baseURL: URL, session: SessionStore, transport: HTTPTransport,
                               now: @escaping @Sendable () -> Date = { Date() }, appVersion: String? = nil) {
        self.appVersion = appVersion
        self.baseURL = baseURL
        self.session = session
        self.transport = transport
        self.now = now
    }
    #endif

    public func setOnUnauthorized(_ f: @escaping @Sendable (SignOutReason) async -> Void) {
        onUnauthorized = f
    }

    /// Told on every change of the suspended state (true: the server says this account is suspended; false: a request
    /// succeeded again).
    public func setOnSuspendedChange(_ f: @escaping @Sendable (Bool) async -> Void) {
        onSuspendedChange = f
    }

    public var isSuspended: Bool { suspended }

    func markSuspended() async {
        guard !suspended else { return }
        suspended = true
        suspendedGeneration = session.generation
        lastSuspendedSend = now()   // the answer just seen counts as the last request
        await onSuspendedChange?(true)
    }

    /// Any success clears the suspended state.
    func clearSuspended() async {
        guard suspended else { return }
        suspended = false
        lastSuspendedSend = nil
        await onSuspendedChange?(false)
    }

    /// One signed-in request to find out whether the account is suspended (a refused socket upgrade does not say).
    /// Paced like every signed-in request while suspended.
    func probeSuspension() async {
        _ = try? await requestRaw("GET", "/v1/me", headers: [:], auth: .session)
    }

    func request<Response: Decodable>(
        _ method: String, _ path: String, body: (some Encodable)?, auth: Auth
    ) async throws(ServerError) -> Response {
        let payload = try Self.encode(body)
        let (data, _) = try await perform(method, path, body: payload, contentType: "application/json", headers: [:], auth: auth)
        do {
            return try ServerJSON.decoder().decode(Response.self, from: data)
        } catch {
            throw ServerError.decoding()
        }
    }

    func request<Response: Decodable>(
        _ method: String, _ path: String, auth: Auth
    ) async throws(ServerError) -> Response {
        try await request(method, path, body: Optional<Data>.none, auth: auth)
    }

    func requestNoContent(
        _ method: String, _ path: String, body: (some Encodable)?, auth: Auth
    ) async throws(ServerError) {
        let payload = try Self.encode(body)
        _ = try await perform(method, path, body: payload, contentType: "application/json", headers: [:], auth: auth)
    }

    func requestNoContent(_ method: String, _ path: String, auth: Auth) async throws(ServerError) {
        try await requestNoContent(method, path, body: Optional<Data>.none, auth: auth)
    }

    func requestRaw(
        _ method: String, _ path: String, body: Data, contentType: String,
        headers: [String: String], auth: Auth, progress: (@Sendable (Double) -> Void)? = nil
    ) async throws(ServerError) -> (Data, HTTPURLResponse) {
        try await perform(method, path, body: body, contentType: contentType, headers: headers, auth: auth, progress: progress)
    }

    /// Raw request without a body (downloads).
    func requestRaw(
        _ method: String, _ path: String, headers: [String: String], auth: Auth
    ) async throws(ServerError) -> (Data, HTTPURLResponse) {
        try await perform(method, path, body: nil, contentType: "", headers: headers, auth: auth)
    }

    // MARK: - Pipeline

    private static func encode(_ body: (some Encodable)?) throws(ServerError) -> Data? {
        guard let body else { return nil }
        do { return try ServerJSON.encoder().encode(body) } catch { throw ServerError.decoding() }
    }

    private func perform(
        _ method: String, _ path: String, body: Data?, contentType: String,
        headers: [String: String], auth: Auth, progress: (@Sendable (Double) -> Void)? = nil
    ) async throws(ServerError) -> (Data, HTTPURLResponse) {
        guard let url = URL(string: path, relativeTo: baseURL)?.absoluteURL else { throw ServerError.network }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let appVersion { req.setValue(appVersion, forHTTPHeaderField: AppVersionHeader.name) }
        if let os = DeviceOSHeader.current { req.setValue(os, forHTTPHeaderField: DeviceOSHeader.name) }
        if let body {
            req.httpBody = body
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if auth == .session {
            guard let s = session.current else { throw ServerError(status: 401, code: "unauthorized") }
            req.setValue("Bearer \(s.token)", forHTTPHeaderField: "Authorization")
        }

        if suspended && suspendedGeneration != session.generation {
            suspended = false   // another sign-in: the app already reset its own state
            lastSuspendedSend = nil
        }
        if auth == .session && suspended {
            // Paced, never rejected: too early is the same "not now" as the suspension itself.
            if let last = lastSuspendedSend, now().timeIntervalSince(last) < Self.suspendedPacing { throw ServerError.suspended }
            lastSuspendedSend = now()
        }
        let sentAt = session.generation
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(req, progress: progress)
        } catch is CancellationError {
            throw ServerError.cancelled
        } catch let e as URLError where e.code == .cancelled {
            throw ServerError.cancelled
        } catch {
            throw ServerError.network
        }

        if (200..<300).contains(response.statusCode) {
            if auth == .session { await clearSuspended() }
            return (data, response)
        }

        let err = Self.mapError(data: data, response: response)
        if response.statusCode == 403 && err.code == "account_suspended" {
            // Signed in: transient (status 0 like "network"), so every retry path treats it as "not now".
            // Signed out (sign-in): the code goes up as it is, for `AccountError.suspended`.
            guard auth == .session else { throw err }
            await markSuspended()
            throw ServerError.suspended
        }
        if response.statusCode == 401 && auth == .session {
            await handleUnauthorized(sentAt: sentAt, serverError: err.code == "unauthorized")
        }
        throw err
    }

    /// Signs out once per session generation and tells the app why (`SignOutReason`). The confirming call runs
    /// before the session is cleared, with the same token, and never comes back here.
    @discardableResult
    func handleUnauthorized(sentAt: Int, serverError: Bool, revoked: Bool = false) async -> SignOutReason {
        // A login (save) since the request was sent means the 401 is about an old token.
        guard session.generation == sentAt else { return .sessionEnded }
        if signedOutAtGeneration == sentAt {
            // Already handled. A 4003 still upgrades it to a wipe: the pending one, or one that ended without.
            guard revoked else { return .sessionEnded }
            switch signedOutReason {
            case nil: revokedWhileConfirming = true
            case .sessionEnded?:
                signedOutReason = .revoked
                await onUnauthorized?(.revoked)
            case .revoked?: break
            }
            return .revoked
        }
        // Set before the confirming call suspends this actor: a second 401 meanwhile does not sign out again.
        signedOutAtGeneration = sentAt
        signedOutReason = nil
        revokedWhileConfirming = false
        var reason: SignOutReason
        if revoked {
            reason = .revoked
        } else if serverError, await confirmUnauthorized() {
            reason = .revoked
        } else {
            reason = .sessionEnded
        }
        // A login during the confirming call: the 401 was about the old token.
        guard session.generation == sentAt else { return .sessionEnded }
        if revokedWhileConfirming { reason = .revoked }
        signedOutReason = reason
        // If the storage delete fails the cache is kept consistent with disk; the app is still
        // told to sign out and may retry clear().
        try? session.clear()
        await onUnauthorized?(reason)
        return reason
    }

    /// True only when `GET /v1/me` with the current token is also the server's own 401 `unauthorized`.
    private func confirmUnauthorized() async -> Bool {
        guard let s = session.current, let url = URL(string: "/v1/me", relativeTo: baseURL)?.absoluteURL else {
            return false
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let appVersion { req.setValue(appVersion, forHTTPHeaderField: AppVersionHeader.name) }
        if let os = DeviceOSHeader.current { req.setValue(os, forHTTPHeaderField: DeviceOSHeader.name) }
        req.setValue("Bearer \(s.token)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await transport.send(req) else { return false }
        return response.statusCode == 401 && Self.mapError(data: data, response: response).code == "unauthorized"
    }

    private static func mapError(data: Data, response: HTTPURLResponse) -> ServerError {
        let retry = response.value(forHTTPHeaderField: "Retry-After").flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        if let env = try? JSONDecoder().decode(ErrorEnvelope.self, from: data) {
            return ServerError(status: response.statusCode, code: env.error.code, retryAfter: retry, details: env.error.details)
        }
        return ServerError(status: response.statusCode, code: "unknown", retryAfter: retry, details: nil)
    }
}
