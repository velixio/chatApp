import Foundation

extension ServerClient {
    /// `data` is already encrypted by the caller.
    /// `progress` is told how much of `data` has gone out (0...1) where the transport can tell.
    /// `kind` is `nil` for a message attachment; `"profile"` for the full-size profile photo (query parameter `kind`).
    public func uploadAttachment(_ data: Data, kind: String? = nil, progress: (@Sendable (Double) -> Void)? = nil) async throws(ServerError) -> UploadedAttachment {
        let path = kind.map { "/v1/attachments?kind=\($0)" } ?? "/v1/attachments"
        let (body, _) = try await requestRaw("POST", path, body: data, contentType: "application/octet-stream",
                                             headers: ["Content-Length": String(data.count)], auth: .session, progress: progress)
        do { return try ServerJSON.decoder().decode(UploadedAttachment.self, from: body) } catch { throw ServerError.decoding() }
    }

    public func downloadAttachment(id: String, range: ClosedRange<Int>? = nil) async throws(ServerError) -> Data {
        var headers = ["Accept": "application/octet-stream"]
        if let range { headers["Range"] = "bytes=\(range.lowerBound)-\(range.upperBound)" }
        let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? id
        let (data, _) = try await requestRaw("GET", "/v1/attachments/\(escaped)", headers: headers, auth: .session)
        // A server (or anything in between) that sends more than was asked for is not believed.
        if let range, data.count > range.count { throw ServerError.decoding() }
        return data
    }

    /// Removes the account's full-size profile photo (rows and blobs) on the server.
    public func deleteProfileAttachment() async throws(ServerError) {
        try await requestNoContent("DELETE", "/v1/attachments/profile", auth: .session)
    }

    /// Uploads the account's small profile photo (the same JPEG the profile message carries) for the server operator to
    /// see. Not encrypted. Replaces an earlier one.
    public func uploadAccountPhoto(_ jpeg: Data) async throws(ServerError) {
        _ = try await requestRaw("PUT", "/v1/me/photo", body: jpeg, contentType: "image/jpeg",
                                 headers: ["Content-Length": String(jpeg.count)], auth: .session)
    }

    /// Removes the server-visible profile photo. Also succeeds when there was none.
    public func deleteAccountPhoto() async throws(ServerError) {
        try await requestNoContent("DELETE", "/v1/me/photo", auth: .session)
    }
}
