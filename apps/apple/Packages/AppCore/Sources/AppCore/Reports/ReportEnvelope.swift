import Foundation

/// A request ready to send: the address, the two headers and the body.
public struct ReportRequest: Equatable, Sendable {
    public let url: String
    public let headers: [String: String]
    public let body: Data
}

/// Writes the Sentry envelope: three lines of JSON separated by `\n`. Written by hand, key by key, so that
/// nothing outside the allow-list can reach the body.
public enum ReportEnvelope {
    public static func encode(_ event: ReportEvent, dsn: ReportDSN, now: Date) -> ReportRequest {
        let eventLine = eventJSON(event)
        let header = "{\"event_id\":\(q(event.id)),\"sent_at\":\(q(ReportText.rfc3339(now)))}"
        let item = "{\"type\":\"event\",\"length\":\(eventLine.utf8.count)}"
        return request(body: Data([header, item, eventLine].joined(separator: "\n").utf8), dsn: dsn)
    }

    /// The request for a body written earlier by `encode` (a queued report).
    public static func request(body: Data, dsn: ReportDSN) -> ReportRequest {
        ReportRequest(
            url: dsn.endpoint,
            headers: ["X-Sentry-Auth": dsn.authHeader, "Content-Type": "application/x-sentry-envelope"],
            body: body)
    }

    static func eventJSON(_ e: ReportEvent) -> String {
        var exception = "\"type\":\(q(e.exceptionType)),\"value\":\(q(e.code))"
        if !e.frames.isEmpty {
            exception += ",\"stacktrace\":{\"frames\":[\(e.frames.map(frameJSON).joined(separator: ","))]}"
        }
        let tags = "{\"app.platform\":\(q(e.platform.rawValue)),\"report.kind\":\(q(e.kind.rawValue)),\"report.code\":\(q(e.code))}"
        let contexts = "{\"os\":{\"name\":\(q(e.osName)),\"version\":\(q(e.osVersion))},\"device\":{\"model\":\(q(e.deviceModel))}}"
        return "{\"event_id\":\(q(e.id)),\"timestamp\":\(q(ReportText.rfc3339(e.time))),\"platform\":\(q(e.platform.eventPlatform))"
            + ",\"level\":\(q(e.kind == .crash ? "fatal" : "error"))"
            + ",\"release\":\(q("app@\(e.appVersion)+\(e.build)"))"
            + ",\"environment\":\(q(e.debug ? "debug" : "release"))"
            + ",\"tags\":\(tags),\"contexts\":\(contexts),\"exception\":{\"values\":[{\(exception)}]}}"
    }

    private static func frameJSON(_ f: ReportFrame) -> String {
        var out = "{\"module\":\(q(f.module)),\"function\":\(q(f.function)),\"filename\":\(q(f.filename))"
        if let line = f.line { out += ",\"lineno\":\(line)" }
        return out + ",\"in_app\":\(f.inApp)}"
    }

    /// A JSON string literal.
    static func q(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 { out += String(format: "\\u%04x", scalar.value) } else { out.unicodeScalars.append(scalar) }
            }
        }
        return out + "\""
    }
}
