import Foundation
#if canImport(os)
import os
#endif

/// App logging coverage (spec 2026-12-08-app-logging-coverage). Every line from our own code is
/// `<area>.<operation> <outcome> key=value ...`. Keys are typed: only counts, durations, codes, error kinds,
/// fixed words and 8-character ids can be passed, so message text, names, keys or tokens cannot be logged.

public enum LogArea: String, CaseIterable, Sendable {
    case signin, socket, sync, send, receive, crypto, push, media, db, app, calls
}

public enum LogOutcome: String, Sendable {
    case ok, fail, retry
}

/// An error type whose own fixed code (never message text) is safe to log, such as a server error code.
public protocol LogCodedError: Error { var logCode: LogServerCode { get } }

/// A server error code. Only lowercase letters, numbers and underscores, at most 40 characters; anything else is
/// "other", so free text cannot become a code.
public struct LogServerCode: Sendable, Equatable {
    public let text: String
    public init(_ raw: String) {
        let ok = !raw.isEmpty && raw.count <= 40 && raw.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "_") }
        text = ok ? raw : "other"
    }
}

/// The error's type name, or domain and code. Never its message text.
public struct LogErrorKind: Sendable, Equatable {
    public let text: String
    public init(_ error: Error) {
        if let coded = error as? LogCodedError {
            text = "\(Swift.type(of: error)).\(coded.logCode.text)"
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
        // Only the case name: the Mirror label of a payload case (the payload is dropped), or the name of a case
        // without payload. An error with its own description never has that description read.
        let mirror = Mirror(reflecting: error)
        guard mirror.displayStyle == .enum else { return "error" }
        if let label = mirror.children.first?.label { return identifier(label) }
        if mirror.children.count > 0 { return "case" }
        if error is CustomStringConvertible || error is CustomDebugStringConvertible { return "case" }
        return identifier(String(describing: error))
    }

    private static func identifier(_ text: String) -> String {
        let ok = !text.isEmpty && text.count <= 40 && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
        return ok ? text : "case"
    }
}

/// A message or attachment id cut to its first 8 characters (ASCII letters, numbers, dash and underscore only).
public struct LogShortID: Sendable, Equatable {
    public let text: String
    public init(_ id: String) {
        text = String(id.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }.prefix(8))
    }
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
    case message(LogShortID)
    case attachment(LogShortID)
    case from(Int)
    case to(Int)
    /// A fixed word chosen in code (a string literal), such as `kind=message`.
    case kind(StaticString)
    case appVersion(LogVersion)
    case osVersion(LogVersion)
    case reason(StaticString)
    /// Who ended a call: a fixed word (`local`, `remote`, `timeout`).
    case by(StaticString)
    case state(StaticString)

    public static func err(_ error: Error) -> LogKey { .err(LogErrorKind(error)) }
    public static func messageID(_ id: String) -> LogKey { .message(LogShortID(id)) }
    public static func attachmentID(_ id: String) -> LogKey { .attachment(LogShortID(id)) }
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
        case .message(let v): return "msg=\(clean(v.text))"
        case .attachment(let v): return "att=\(clean(v.text))"
        case .from(let v): return "from=\(v)"
        case .to(let v): return "to=\(v)"
        case .appVersion(let v): return "app=\(v.text)"
        case .osVersion(let v): return "os=\(v.text)"
        case .kind(let v): return "kind=\(v)"
        case .reason(let v): return "reason=\(v)"
        case .by(let v): return "by=\(v)"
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
    /// in memory and written to this file by `flushMirror()` (once per request, never while delivering).
    public static func mirror(to file: ExtensionLogFile?) { mirrorState.set(file) }

    /// Writes the buffered lines to the mirror file in one write. Call it after the work that must not wait.
    public static func flushMirror() { mirrorState.flush() }
    private static let mirrorState = MirrorState()

    public static func log(_ area: LogArea, _ operation: StaticString, _ outcome: LogOutcome, _ keys: LogKey...) {
        emit(area, operation, outcome, keys)
    }

    static func emit(_ area: LogArea, _ operation: StaticString, _ outcome: LogOutcome, _ keys: [LogKey]) {
        let text = AppEventFormat.line(area, operation, outcome, keys)
        mirrorState.add(AppLogLine(at: Date(), level: outcome == .fail ? .error : outcome == .retry ? .notice : .info,
                                   cat: AppLogFilter.cat(subsystem: subsystem, category: area.rawValue), msg: text))
        #if canImport(os)
        let logger = Logger(subsystem: subsystem, category: area.rawValue)
        switch outcome {
        case .fail: logger.error("\(text, privacy: .public)")
        case .retry: logger.notice("\(text, privacy: .public)") // not .warning: the system stores a warning as an error, and the admin Errors page then lists every retry
        case .ok: logger.info("\(text, privacy: .public)")
        }
        #endif
    }
}

private final class MirrorState: @unchecked Sendable {
    private let lock = NSLock()
    private var file: ExtensionLogFile?
    private var buffer: [AppLogLine] = []

    func set(_ new: ExtensionLogFile?) {
        lock.lock(); defer { lock.unlock() }
        file = new
        buffer = []
    }

    func add(_ line: AppLogLine) {
        lock.lock(); defer { lock.unlock() }
        guard file != nil else { return }
        buffer.append(line)
        if buffer.count > ExtensionLogFile.maxLines { buffer.removeFirst(buffer.count - ExtensionLogFile.maxLines) }
    }

    func flush() {
        lock.lock()
        let target = file, lines = buffer
        buffer = []
        lock.unlock()
        if let target, !lines.isEmpty { target.append(contentsOf: lines) }
    }
}
