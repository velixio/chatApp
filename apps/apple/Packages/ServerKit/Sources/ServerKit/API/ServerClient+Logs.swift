import Foundation

extension ServerClient {
    /// App log lines. `body` is the JSON from `AppLogsBody.encode`; the server answers 204.
    public func uploadLogs(_ body: Data) async throws(ServerError) {
        _ = try await requestRaw("POST", "/v1/diagnostics/logs", body: body, contentType: "application/json",
                                 headers: [:], auth: .session)
    }
}
