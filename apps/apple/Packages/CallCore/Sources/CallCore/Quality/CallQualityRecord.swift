import Foundation

/// One call's quality record (docs/superpowers/specs/2026-12-08-call-quality-record.md). Every field is a number, a
/// time or a word from a fixed set, so the type cannot hold the other person, the call ID, the chat, an address, a port
/// or a candidate string. Field names and values are the server's (`server/internal/diagnostics/calls.go`).
public struct CallQualityRecord: Codable, Equatable, Sendable {
    public enum Role: String, Codable, Sendable { case caller, callee }
    public enum Outcome: String, Codable, Sendable { case connected, failed, missed, declined, cancelled, busy }
    public enum EndReason: String, Codable, Sendable {
        case hangup, remoteHangup, iceFailed, timeout, signalingLost, localError, other
    }
    public enum Path: String, Codable, Sendable { case host, srflx, prflx, relay }
    public enum RelayProto: String, Codable, Sendable { case udp, tcp, tls }
    public enum Tier: String, Codable, Sendable, Comparable {
        case p180, p360, p540, p720, p1080
        var order: Int { switch self { case .p180: 0; case .p360: 1; case .p540: 2; case .p720: 3; case .p1080: 4 } }
        public static func < (a: Tier, b: Tier) -> Bool { a.order < b.order }
    }
    /// `none` on the wire; named so it cannot be mistaken for `Optional.none`.
    public enum Limit: String, Codable, Sendable { case noLimit = "none", bandwidth, cpu }
    public enum Network: String, Codable, Sendable { case wifi, cellular, wired, other }
    public enum Mode: String, Codable, Sendable { case high, balanced, dataSaver }

    public var startedAt: Date
    public var role: Role
    public var video: Bool
    public var outcome: Outcome
    public var endReason: EndReason
    public var setupMs: Int?
    public var durationS: Int
    public var pathLocal: Path?
    public var pathRemote: Path?
    public var relayProto: RelayProto?
    public var pathChanges: Int
    public var iceDisconnects: Int
    public var rttMs: Int?
    public var lossPct: Double?
    public var freezeCount: Int
    public var freezeMs: Int
    public var tierChanges: Int
    public var captureRestarts: Int
    public var topTier: Tier?
    public var lowTier: Tier?
    public var limit: Limit?
    public var network: Network
    public var dataMode: Mode

    /// The JSON body of `POST /v1/diagnostics/call`: times as RFC 3339, absent optionals left out.
    public func body() throws -> Data { try Self.encoder.encode(self) }

    static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }
    static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}

/// Records waiting for the server: at most 20, oldest dropped first. Saved to a small file by the app.
public struct CallQualityQueue: Codable, Equatable, Sendable {
    public static let cap = 20
    public private(set) var records: [CallQualityRecord] = []
    public init() {}

    public mutating func add(_ record: CallQualityRecord) {
        records.append(record)
        if records.count > Self.cap { records.removeFirst(records.count - Self.cap) }
    }

    /// Removes the first record (the one just sent or dropped).
    public mutating func removeFirst() { if !records.isEmpty { records.removeFirst() } }

    public func encoded() throws -> Data { try CallQualityRecord.encoder.encode(self) }
    public static func decode(_ data: Data) -> CallQualityQueue? { try? CallQualityRecord.decoder.decode(CallQualityQueue.self, from: data) }

    /// What to do with a record the server did not accept. A rejection that repeating cannot change (bad request,
    /// too large, not allowed) drops the record; a network failure, a server error, a rate limit or a timeout keeps it.
    public static func dropsRecord(status: Int) -> Bool {
        (400...499).contains(status) && ![401, 408, 429].contains(status)
    }
}
