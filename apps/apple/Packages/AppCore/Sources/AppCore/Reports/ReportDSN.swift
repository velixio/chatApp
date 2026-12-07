/// The reporting address, `https://<key>@<host>/<project>`. Parsed strictly: anything else gives `nil`,
/// and a build without a valid address has no reporting at all.
public struct ReportDSN: Equatable, Sendable {
    public let key: String
    public let host: String
    public let port: Int?
    public let project: Int

    public init?(_ text: String) {
        let prefix = "https://"
        guard text.hasPrefix(prefix), !text.contains(where: { $0 == "?" || $0 == "#" || $0 == "\\" || $0.isWhitespace }) else { return nil }
        let rest = text.dropFirst(prefix.count)
        let parts = rest.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let authority = parts[0], path = parts[1]
        guard !path.isEmpty, path.count <= 9, path.allSatisfy({ $0.isASCII && $0.isNumber }), let project = Int(path), project > 0
        else { return nil }
        let at = authority.split(separator: "@", omittingEmptySubsequences: false)
        guard at.count == 2 else { return nil }
        let key = at[0], hostPort = at[1]
        guard !key.isEmpty, key.count <= 64, key.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        let hp = hostPort.split(separator: ":", omittingEmptySubsequences: false)
        guard hp.count <= 2, let hostPart = hp.first else { return nil }
        let host = String(hostPart)
        guard !host.isEmpty, host.count <= 253, !host.hasPrefix("."), !host.hasPrefix("-"), !host.hasSuffix("."), !host.hasSuffix("-"),
              host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else { return nil }
        var port: Int?
        if hp.count == 2 {
            guard !hp[1].isEmpty, hp[1].count <= 5, hp[1].allSatisfy({ $0.isASCII && $0.isNumber }),
                  let p = Int(hp[1]), (1...65535).contains(p) else { return nil }
            port = p
        }
        self.key = String(key)
        self.host = host.lowercased()
        self.port = port
        self.project = project
    }

    /// `https://<host>/api/<project>/envelope/`.
    public var endpoint: String {
        "https://\(host)\(port.map { ":\($0)" } ?? "")/api/\(project)/envelope/"
    }

    /// The `X-Sentry-Auth` header value.
    public var authHeader: String {
        "Sentry sentry_version=7, sentry_key=\(key), sentry_client=app-reporter/1"
    }
}
