/// The `X-App-Version` header the app sends to its own server: `<platform>/<version> (<build>)`.
public enum AppVersionHeader {
    public static let name = "X-App-Version"

    /// `ios/0.4.3 (57)`. Nil unless the platform is `ios`, `macos` or `android` and the version is digits and dots
    /// only; the build is left out unless it is digits only.
    public static func value(platform: String, version: String?, build: String?) -> String? {
        guard ["ios", "macos", "android"].contains(platform), let version, isVersion(version) else { return nil }
        if let build, !build.isEmpty, build.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) {
            return "\(platform)/\(version) (\(build))"
        }
        return "\(platform)/\(version)"
    }

    private static func isVersion(_ v: String) -> Bool {
        !v.isEmpty && v.utf8.first != 46 && v.utf8.last != 46 && v.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || $0 == 46 }
    }
}
