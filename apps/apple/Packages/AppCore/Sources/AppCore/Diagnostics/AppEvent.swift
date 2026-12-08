import Foundation
#if canImport(os)
import os
#endif

/// App logging coverage (spec 2026-12-08-app-logging-coverage). Every line from our own code is
/// `<area>.<operation> <outcome> key=value ...`. Keys are typed: only counts, durations, codes, error kinds,
/// fixed words and 8-character ids can be passed, so message text, names, keys or tokens cannot be logged.

public enum LogArea: String, CaseIterable, Sendable {
    case signin, socket, sync, send, receive, crypto, push, media, db, app
}

public enum LogOutcome: String, Sendable {
    case ok, fail, retry
}

/// An error type whose own fixed code (never message text) is safe to log, such as a server error code.
public protocol LogCodedError: Error { var logCode: String { get } }

/// The error's type name, or domain and code. Never its message text.
public struct LogErrorKind: Sendable, Equatable {
    public let text: String
    public init(_ error: Error) {
        if let coded = error as? LogCodedError {
            text = "\(Swift.type(of: error)).\(coded.logCode)"
            return
        }
        let ns = error as NSError
        let type = String(describing: Swift.type(of: error))
        // Enums and structs: the type name plus the case name (no payload). NSError-style: domain and code.
        if ns.domain.hasPrefix("NSCocoaErrorDomain") || ns.domain.hasPrefix("NSURLErrorDomain") || ns.domain.hasPrefix("NSPOSIXErrorDomain")
            || type == "NSError" || type == "__NSCFError" {
            text = "\(ns.domain).\(ns.code)"
        } else {
            text = "\(type).\(Self.caseName(error))"
        }
    }

    private static func caseName(_ error: Error) -> String {
        let mirror = Mirror(reflecting: error)
        if mirror.displayStyle == .enum {
            // `String(describing:)` of an enum with payload prints the payload; keep only the case label.
            let described = String(describing: error)
            return String(described.prefix { $0 != "(" })
        }
        return "error"
    }
}

/// A message or attachment id cut to its first 8 characters.
public struct LogShortID: Sendable, Equatable {
    public let text: String
    public init(_ id: String) { text = String(id.prefix(8)) }
}

/// A version string (app or OS). Only digits, dots and dashes are kept, so free text cannot get through.
public struct LogVersion: Sendable, Equatable {
    public let text: String
    public init(_ raw: String) { text = String(raw.filter { $0.isASCII && ($0.isNumber || $0 == "." || $0 == "-") }.prefix(24)) }
}

/// Typed keys. Add a case here (never a free-form dictionary) when an event needs a new value.
public enum LogKey: Sendable {
    case ms(Int)
    case code(Int)
    case err(LogErrorKind)
    case n(Int)
    case attempt(Int)
    case bytes(Int)
    case waitMs(Int)
    case clean(Bool)
    case id(LogShortID)
    case from(Int)
    case to(Int)
    /// A fixed word chosen in code (a string literal), such as `kind=message`.
    case kind(StaticString)
    case appVersion(LogVersion)
    case osVersion(LogVersion)
    case reason(StaticString)
    case state(StaticString)

    public static func err(_ error: Error) -> LogKey { .err(LogErrorKind(error)) }
    public static func id(_ id: String) -> LogKey { .id(LogShortID(id)) }
    public static func ms(since start: Date, now: Date = Date()) -> LogKey {
        .ms(max(0, Int(now.timeIntervalSince(start) * 1000)))
    }
}

public enum AppEventFormat {
    /// `<area>.<operation> <outcome> key=value ...`. Pure.
    public static func line(_ area: LogArea, _ operation: StaticString, _ outcome: LogOutcome, _ keys: [LogKey]) -> String {
        var parts = ["\(area.rawValue).\(operation) \(outcome.rawValue)"]
        for key in keys { parts.append(pair(key)) }
        return parts.joined(separator: " ")
    }

    static func pair(_ key: LogKey) -> String {
        switch key {
        case .ms(let v): return "ms=\(v)"
        case .code(let v): return "code=\(v)"
        case .err(let v): return "err=\(clean(v.text))"
        case .n(let v): return "n=\(v)"
        case .attempt(let v): return "attempt=\(v)"
        case .bytes(let v): return "bytes=\(v)"
        case .waitMs(let v): return "wait_ms=\(v)"
        case .clean(let v): return "clean=\(v)"
        case .id(let v): return "id=\(clean(v.text))"
        case .from(let v): return "from=\(v)"
        case .to(let v): return "to=\(v)"
        case .appVersion(let v): return "app=\(v.text)"
        case .osVersion(let v): return "os=\(v.text)"
        case .kind(let v): return "kind=\(v)"
        case .reason(let v): return "reason=\(v)"
        case .state(let v): return "state=\(v)"
        }
    }

    /// Keeps a value on one line and free of separators.
    static func clean(_ text: String) -> String {
        String(text.map { $0 == " " || $0 == "=" || $0.isNewline ? "_" : $0 }.prefix(80))
    }
}

/// The one way to log an event. Level: fail is error, retry is warning (default), ok is info.
public enum AppEvent {
    public static let subsystem = "app.messenger"

    /// Set by a process that never uploads its own log (the notification extension): every event is also kept
    /// in this file for the app to upload.
    public static func mirror(to file: ExtensionLogFile?) { mirrorState.current = file }
    private static let mirrorState = MirrorState()

    public static func log(_ area: LogArea, _ operation: StaticString, _ outcome: LogOutcome, _ keys: LogKey...) {
        emit(area, operation, outcome, keys)
    }

    static func emit(_ area: LogArea, _ operation: StaticString, _ outcome: LogOutcome, _ keys: [LogKey]) {
        let text = AppEventFormat.line(area, operation, outcome, keys)
        if let file = mirrorState.current {
            file.append(AppLogLine(at: Date(), level: outcome == .fail ? .error : outcome == .retry ? .notice : .info,
                                   cat: AppLogFilter.cat(subsystem: subsystem, category: area.rawValue), msg: text))
        }
        #if canImport(os)
        let logger = Logger(subsystem: subsystem, category: area.rawValue)
        switch outcome {
        case .fail: logger.error("\(text, privacy: .public)")
        case .retry: logger.warning("\(text, privacy: .public)")
        case .ok: logger.info("\(text, privacy: .public)")
        }
        #endif
    }
}

private final class MirrorState: @unchecked Sendable {
    private let lock = NSLock()
    private var file: ExtensionLogFile?
    var current: ExtensionLogFile? {
        get { lock.lock(); defer { lock.unlock() }; return file }
        set { lock.lock(); defer { lock.unlock() }; file = newValue }
    }
}
