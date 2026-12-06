import Foundation

/// `GET /v1/updates`: which versions the server runs and the newest Mac release it knows of.
/// Tolerant: a missing `server` or `mac` is `nil`, and a malformed `mac` counts as no Mac release.
public struct UpdateInfo: Decodable, Equatable, Sendable {
    public struct ServerVersions: Decodable, Equatable, Sendable {
        public let current: String
        public let latest: String

        public init(current: String, latest: String) {
            self.current = current
            self.latest = latest
        }
    }
    public struct Mac: Decodable, Equatable, Sendable {
        public let version: String
        public let url: String
        /// Hex SHA-256 of the disk image, or empty when the server has none.
        public let sha256: String

        public init(version: String, url: String, sha256: String) {
            self.version = version
            self.url = url
            self.sha256 = sha256
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = try c.decode(String.self, forKey: .version)
            url = try c.decode(String.self, forKey: .url)
            sha256 = try c.decodeIfPresent(String.self, forKey: .sha256) ?? ""
        }

        private enum CodingKeys: String, CodingKey { case version, url, sha256 }
    }

    public let server: ServerVersions?
    public let mac: Mac?

    public init(server: ServerVersions?, mac: Mac?) {
        self.server = server
        self.mac = mac
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        server = (try? c.decodeIfPresent(ServerVersions.self, forKey: .server)) ?? nil
        mac = (try? c.decodeIfPresent(Mac.self, forKey: .mac)) ?? nil
    }

    private enum CodingKeys: String, CodingKey { case server, mac }
}
