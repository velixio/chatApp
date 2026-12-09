import Foundation

extension ServerClient {
    /// One call quality record. `body` is the JSON from `CallQualityRecord.body()`; the server answers 204.
    /// The server also needs the `X-App-Version` header and rejects the record without it (`bad_request`).
    public func uploadCallRecord(_ body: Data) async throws(ServerError) {
        _ = try await requestRaw("POST", "/v1/diagnostics/call", body: body, contentType: "application/json",
                                 headers: [:], auth: .session)
    }

    /// Whether this client sends `X-App-Version`. A build whose version is not digits and dots sends none, and the
    /// server rejects call records from it for good, so such a build does not send them.
    public nonisolated var sendsAppVersion: Bool { appVersion != nil }
}
