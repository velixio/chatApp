import Foundation

extension ServerClient {
    /// Device health metrics. `body` is the JSON from `DeviceMetricsBody.encode`; the server answers 204.
    public func postDeviceDiagnostics(body: Data) async throws(ServerError) {
        _ = try await requestRaw("POST", "/v1/diagnostics/device", body: body, contentType: "application/json",
                                 headers: [:], auth: .session)
    }
}
