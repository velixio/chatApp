import Foundation

/// The pure rules of the Mac update check. No network, no files: the updater applies these.
public enum UpdateRules {
    /// A dotted version such as `0.10.0`, with an optional leading `v`. Anything else is `nil`.
    public static func parse(_ text: String) -> [Int]? {
        var s = Substring(text.trimmingCharacters(in: .whitespaces))
        if s.first == "v" || s.first == "V" { s = s.dropFirst() }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 6, part.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let n = Int(part) else { return nil }
            numbers.append(n)
        }
        return numbers
    }

    /// `true` only when both versions parse and `candidate` is higher than `current`. Garbage is "not newer".
    public static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard var a = parse(candidate), var b = parse(current) else { return false }
        while a.count < b.count { a.append(0) }
        while b.count < a.count { b.append(0) }
        return b.lexicographicallyPrecedes(a)
    }

    /// The only download the app accepts: HTTPS, host exactly `github.com`, a path inside the project's releases
    /// (`releasesPath`, e.g. `/owner/repo/releases/download/`) ending in `-mac.dmg`. A server that offers anything
    /// else is ignored. The path must also sit in the folder of the release tagged `v<version>`: a server cannot
    /// name a high version and hand out the file of an older release.
    public static func isAllowedDownload(_ url: URL, releasesPath: String, version: String) -> Bool {
        guard parse(version) != nil else { return false }
        var number = Substring(version.trimmingCharacters(in: .whitespaces))
        if number.first == "v" || number.first == "V" { number = number.dropFirst() }
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.scheme?.lowercased() == "https",
              c.percentEncodedHost?.lowercased() == "github.com",
              c.port == nil, c.user == nil, c.password == nil,
              c.query == nil, c.fragment == nil else { return false }
        let path = c.percentEncodedPath
        guard path.hasPrefix(releasesPath + "v" + number + "/"), path.hasSuffix("-mac.dmg"),
              !path.contains("%"),
              !path.split(separator: "/").contains("..") else { return false }
        return true
    }

    /// The file check. An empty `expected` means the server gave no checksum: continue (Gatekeeper still checks the
    /// app). A given checksum must be 64 hex digits and equal `actual`; anything else fails.
    public static func checksumAccepts(expected: String, actual: String) -> Bool {
        let want = expected.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if want.isEmpty { return true }
        guard want.count == 64, want.allSatisfy({ $0.isHexDigit }) else { return false }
        return want == actual.lowercased()
    }
}
