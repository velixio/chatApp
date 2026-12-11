import Foundation

/// The pure decisions of the Mac "Update and Relaunch": argument handling, which app in the image, version and
/// identity checks, the signature requirement and when to fall back to the manual drag. No files, no processes:
/// the Mac app and its updater helper apply these.
public enum SelfUpdate {
    /// Why the update stops. Any failure leaves the installed app untouched.
    public enum Failure: Error, Equatable, CaseIterable {
        case badArguments, checksum, mount, noSingleApp, wrongApp, wrongVersion, notNewer
        case signature, gatekeeper, stage, swap, timeout

        /// Whether the downloaded image may be opened for a manual install. Only for failures that say nothing against
        /// the file (the image could not be mounted, the folder was not writable, the swap failed, time ran out).
        /// Anything about what the file is (checksum, contents, identity, version, signature, Gatekeeper) means it is
        /// not trusted: it is deleted, never opened.
        public var allowsManualInstall: Bool {
            switch self {
            case .mount, .stage, .swap, .timeout: true
            case .badArguments, .checksum, .noSingleApp, .wrongApp, .wrongVersion, .notNewer, .signature, .gatekeeper: false
            }
        }
    }

    /// The helper's steps, in order.
    public enum Step: String, Equatable, Sendable {
        case verifyImage, mount, inspect, verifySignature, waitForExit, stage, detach, swap, relaunch
    }

    public static let steps: [Step] = [.verifyImage, .mount, .inspect, .verifySignature, .waitForExit, .stage, .detach, .swap, .relaunch]

    public enum Route: Equatable { case inPlace, openImage }

    /// In place only when the person can write to the folder holding the app (no privilege escalation) and the server
    /// gave a checksum (the helper insists on one).
    public static func route(folderWritable: Bool, hasChecksum: Bool) -> Route {
        folderWritable && hasChecksum ? .inPlace : .openImage
    }

    public struct Arguments: Equatable, Sendable {
        public var dmg: String
        public var version: String
        public var sha256: String
        public var appPath: String
        public var pid: Int32

        public init(dmg: String, version: String, sha256: String, appPath: String, pid: Int32) {
            self.dmg = dmg; self.version = version; self.sha256 = sha256; self.appPath = appPath; self.pid = pid
        }

        public var commandLine: [String] {
            ["--dmg", dmg, "--version", version, "--sha256", sha256, "--app", appPath, "--pid", String(pid)]
        }

        /// Strict: absolute paths, a parsable version, a full 64-digit checksum, a real process id.
        public static func parse(_ args: [String]) throws -> Arguments {
            var map: [String: String] = [:]
            var i = 0
            while i + 1 < args.count {
                guard args[i].hasPrefix("--"), map[args[i]] == nil else { throw Failure.badArguments }
                map[args[i]] = args[i + 1]
                i += 2
            }
            guard i == args.count, map.count == 5,
                  let dmg = map["--dmg"], let version = map["--version"], let sha = map["--sha256"],
                  let app = map["--app"], let pidText = map["--pid"], let pid = Int32(pidText), pid > 0,
                  dmg.hasPrefix("/"), app.hasPrefix("/"), app.hasSuffix(".app"),
                  UpdateRules.parse(version) != nil,
                  sha.count == 64, sha.allSatisfy({ $0.isHexDigit }) else { throw Failure.badArguments }
            return Arguments(dmg: dmg, version: version, sha256: sha.lowercased(), appPath: app, pid: pid)
        }
    }

    /// The one visible `.app` in the image's top folder, or `nil` when there is none or more than one.
    public static func pickSingleApp(_ names: [String]) -> String? {
        let apps = names.filter { $0.hasSuffix(".app") && !$0.hasPrefix(".") && !$0.contains("/") }
        return apps.count == 1 ? apps[0] : nil
    }

    /// Same app, the version the server announced, and newer than the one installed.
    public static func checkCandidate(installedID: String, installedVersion: String,
                                      candidateID: String, candidateVersion: String,
                                      expectedVersion: String) -> Failure? {
        guard !installedID.isEmpty, candidateID == installedID else { return .wrongApp }
        guard UpdateRules.isNewer(candidateVersion, than: installedVersion) else { return .notNewer }
        guard let a = UpdateRules.parse(candidateVersion), let b = UpdateRules.parse(expectedVersion),
              trimmed(a) == trimmed(b) else { return .wrongVersion }
        return nil
    }

    private static func trimmed(_ v: [Int]) -> [Int] {
        var v = v
        while v.count > 1, v.last == 0 { v.removeLast() }
        return v
    }

    /// The code requirement the new app must meet: Developer ID chain (intermediate and leaf markers), the installed
    /// app's own bundle id and team. `nil` when either is malformed.
    public static func requirement(teamID: String, bundleID: String) -> String? {
        guard teamID.count == 10, teamID.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
              !bundleID.isEmpty, bundleID.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") })
        else { return nil }
        return "anchor apple generic and identifier \"\(bundleID)\" and certificate 1[field.1.2.840.113635.100.6.2.6]"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"\(teamID)\""
    }

    /// The app that holds the helper: `<app>/Contents/Library/Updater/Updater.app` gives `<app>`. Anything else is `nil`.
    public static func installedApp(helperPath: String) -> String? {
        let parts = helperPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 5, parts.suffix(4) == ["Contents", "Library", "Updater", "Updater.app"],
              let app = parts.dropLast(4).last, app.hasSuffix(".app") else { return nil }
        return "/" + parts.dropLast(4).joined(separator: "/")
    }

    /// The only disk image the helper may open for the person: a `.dmg` inside the app's own container caches.
    public static func isAllowedImage(_ path: String, appID: String, home: String) -> Bool {
        let prefix = home + "/Library/Containers/" + appID + "/Data/Library/Caches/"
        return !appID.isEmpty && path.hasSuffix(".dmg") && path.hasPrefix(prefix)
            && !path.split(separator: "/").contains("..")
    }

    /// macOS runs an app opened from a downloaded folder from a read-only copy ("App Translocation"): the real
    /// location is unknown, so it must not update itself.
    public static func isTranslocated(path: String) -> Bool { path.contains("/AppTranslocation/") }

    /// The folder name the new app is installed under. Normally the name it has in the image (so a build renamed
    /// from App.app to Yapp.app replaces App.app with Yapp.app). It keeps the installed name when the image's name
    /// is not a plain `.app` name, or when something else already has the new name (never overwrite or duplicate).
    public static func installedName(installed: String, candidate: String, candidateNameTaken: Bool) -> String {
        guard candidate.hasSuffix(".app"), candidate != ".app", !candidate.hasPrefix("."), !candidate.contains("/"),
              candidate != installed, !candidateNameTaken else { return installed }
        return candidate
    }

    public static func backupName(for appName: String, token: String) -> String { "\(appName).old-\(token)" }
    public static func stagingName(token: String) -> String { ".update-\(token)" }
}
