import Foundation

extension ServerClient {
    public func serverInfo() async throws(ServerError) -> ServerInfo {
        try await request("GET", "/v1/server", auth: .none)
    }

    /// `GET /v1/updates`. An older server answers 404: that is `nil` ("no update"), not an error.
    public func updates() async throws(ServerError) -> UpdateInfo? {
        do throws(ServerError) {
            let info: UpdateInfo = try await request("GET", "/v1/updates", auth: .none)
            return info
        } catch {
            if error.status == 404 { return nil }
            throw error
        }
    }
}
