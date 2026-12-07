import Foundation

public enum ReportKind: String, Sendable { case crash, error }

public enum ReportPlatform: String, Sendable {
    case ios, macos, android, server

    /// The `platform` field of the event.
    public var eventPlatform: String {
        switch self {
        case .ios, .macos: "native"
        case .android: "java"
        case .server: "go"
        }
    }
}

/// One stack frame. Only these five fields leave the device.
public struct ReportFrame: Equatable, Sendable {
    public let module: String
    public let function: String
    /// The file's base name only, never a path.
    public let filename: String
    public let line: Int?
    public let inApp: Bool

    public init(module: String, function: String, filename: String = "", line: Int? = nil, inApp: Bool) {
        self.module = ReportText.clean(ReportText.baseName(module), limit: 128)
        self.function = ReportText.clean(function, limit: 256)
        self.filename = ReportText.clean(ReportText.baseName(filename), limit: 128)
        self.line = line.flatMap { $0 > 0 && $0 < 10_000_000 ? $0 : nil }
        self.inApp = inApp
    }
}

/// A report with exactly the allow-listed fields (docs/superpowers/plans/2026-12-07-crash-reports.md). Every text field is
/// cleaned on the way in: control characters removed, length limited, file names reduced to their base name.
public struct ReportEvent: Equatable, Sendable {
    public static let maxFrames = 64

    public let id: String
    public let kind: ReportKind
    /// An error code from `ReportCode`, or the signal name of a crash.
    public let code: String
    /// The exception type (a name from `CrashNames`), or the same as `code` for an error.
    public let exceptionType: String
    public let frames: [ReportFrame]
    public let platform: ReportPlatform
    public let appVersion: String
    public let build: String
    public let osName: String
    public let osVersion: String
    public let deviceModel: String
    public let debug: Bool
    /// Rounded down to the minute.
    public let time: Date

    public init(
        kind: ReportKind, code: String, exceptionType: String? = nil, frames: [ReportFrame] = [],
        platform: ReportPlatform, appVersion: String, build: String, osName: String, osVersion: String,
        deviceModel: String, debug: Bool = false, time: Date, id: String = ReportEvent.newID()
    ) {
        self.id = ReportText.isEventID(id) ? id : ReportEvent.newID()
        self.kind = kind
        self.code = ReportText.clean(code, limit: 64, allowed: ReportText.codeCharacters)
        self.exceptionType = ReportText.clean(exceptionType ?? code, limit: 64, allowed: ReportText.codeCharacters)
        self.frames = Array(frames.suffix(Self.maxFrames))   // oldest first: the crash site is last and is kept
        self.platform = platform
        self.appVersion = ReportText.clean(appVersion, limit: 32, allowed: ReportText.versionCharacters, fallback: "unknown")
        self.build = ReportText.clean(build, limit: 32, allowed: ReportText.versionCharacters, fallback: "unknown")
        self.osName = ReportText.clean(osName, limit: 32, allowed: ReportText.versionCharacters, fallback: "unknown")
        self.osVersion = ReportText.clean(osVersion, limit: 32, allowed: ReportText.versionCharacters, fallback: "unknown")
        self.deviceModel = ReportText.clean(deviceModel, limit: 32, allowed: ReportText.versionCharacters, fallback: "unknown")
        self.debug = debug
        self.time = ReportText.roundedToMinute(time)
    }

    /// 32 random hex characters.
    public static func newID() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }.joined()
    }
}

/// Names for the numbers MetricKit gives, so no free text from the system is ever sent.
public enum CrashNames {
    public static func exception(_ number: Int?) -> String {
        switch number {
        case 1: "EXC_BAD_ACCESS"
        case 2: "EXC_BAD_INSTRUCTION"
        case 3: "EXC_ARITHMETIC"
        case 4: "EXC_EMULATION"
        case 5: "EXC_SOFTWARE"
        case 6: "EXC_BREAKPOINT"
        case 7: "EXC_SYSCALL"
        case 8: "EXC_MACH_SYSCALL"
        case 9: "EXC_RPC_ALERT"
        case 10: "EXC_CRASH"
        case 11: "EXC_RESOURCE"
        case 12: "EXC_GUARD"
        case 13: "EXC_CORPSE_NOTIFY"
        default: "EXC_UNKNOWN"
        }
    }

    public static func signal(_ number: Int?) -> String {
        switch number {
        case 1: "SIGHUP"
        case 2: "SIGINT"
        case 3: "SIGQUIT"
        case 4: "SIGILL"
        case 5: "SIGTRAP"
        case 6: "SIGABRT"
        case 7: "SIGEMT"
        case 8: "SIGFPE"
        case 9: "SIGKILL"
        case 10: "SIGBUS"
        case 11: "SIGSEGV"
        case 12: "SIGSYS"
        case 13: "SIGPIPE"
        case 14: "SIGALRM"
        case 15: "SIGTERM"
        default: "SIGUNKNOWN"
        }
    }
}

/// Cleaning rules for text that may leave the device.
public enum ReportText {
    public static let codeCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_:.-")
    public static let versionCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.,+-")

    /// The part after the last `/` or `\`.
    public static func baseName(_ path: String) -> String {
        String(path.split(omittingEmptySubsequences: true, whereSeparator: { $0 == "/" || $0 == "\\" }).last ?? "")
    }

    /// Removes control characters, keeps only `allowed` characters when given, limits the length.
    public static func clean(_ text: String, limit: Int, allowed: CharacterSet? = nil, fallback: String = "") -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if scalar.properties.generalCategory == .control || scalar.properties.generalCategory == .format { continue }
            if scalar == "\n" || scalar == "\r" || scalar == "\t" { continue }
            if let allowed, !allowed.contains(scalar) { continue }
            scalars.append(scalar)
        }
        let trimmed = String(String(scalars).prefix(limit)).trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? fallback : trimmed
    }

    public static func roundedToMinute(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 60).rounded(.down) * 60)
    }

    public static func isEventID(_ text: String) -> Bool {
        text.count == 32 && text.allSatisfy { $0.isASCII && ($0.isNumber || ("a"..."f").contains($0)) }
    }

    /// `2026-12-07T10:42:00Z`, UTC, whole minutes.
    public static func rfc3339(_ date: Date) -> String {
        let seconds = Int((date.timeIntervalSince1970 / 60).rounded(.down)) * 60
        let days = Int((Double(seconds) / 86400).rounded(.down))
        let rest = seconds - days * 86400
        // Civil date from days since 1970-01-01 (Howard Hinnant's algorithm).
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        let year = yoe + era * 400 + (month <= 2 ? 1 : 0)
        return String(format: "%04d-%02d-%02dT%02d:%02d:00Z", year, month, day, rest / 3600, (rest % 3600) / 60)
    }
}
