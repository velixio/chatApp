import Foundation
#if canImport(os)
import os
#endif

/// Diagnostic text for video calls: technical values only (ports, directions, payload types, counters).
/// No keys, addresses, fingerprints or names. Formatting is pure so it runs in Linux tests.
public enum CallDiagnostics {
    public struct MediaSection: Equatable, Sendable {
        public var kind: String
        public var port: String
        public var direction: String
        public var payloadTypes: [String]
    }

    /// The `m=` sections of an SDP: kind, port, direction attribute and payload type list.
    /// A section without its own direction attribute inherits the session-level one, else sendrecv.
    public static func mediaSections(sdp: String) -> [MediaSection] {
        let directions: Set<String> = ["sendrecv", "sendonly", "recvonly", "inactive"]
        var sessionDirection: String?
        var out: [MediaSection] = []
        var current: MediaSection?
        var currentExplicit = false
        func finish() {
            guard var c = current else { return }
            if !currentExplicit { c.direction = sessionDirection ?? "sendrecv" }
            out.append(c)
        }
        for raw in sdp.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("m=") {
                finish()
                let parts = line.dropFirst(2).split(separator: " ").map(String.init)
                guard parts.count >= 3 else { current = nil; continue }
                // The port can be a real candidate port: keep only whether the section is rejected (0) or set.
                current = MediaSection(kind: parts[0], port: parts[1] == "0" ? "0" : "set", direction: "sendrecv",
                                       payloadTypes: Array(parts.dropFirst(3)))
                currentExplicit = false
            } else if line.hasPrefix("a="), directions.contains(String(line.dropFirst(2))) {
                let d = String(line.dropFirst(2))
                if current != nil { current?.direction = d; currentExplicit = true } else { sessionDirection = d }
            }
        }
        finish()
        return out
    }

    /// One summary of the video and audio sections, e.g. `video port=9 dir=sendonly pt=102,103`.
    /// A missing section reads `video none`.
    public static func sdpSummary(_ label: String, sdp: String) -> String {
        let sections = mediaSections(sdp: sdp)
        func describe(_ kind: String) -> String {
            let found = sections.filter { $0.kind == kind }
            if found.isEmpty { return "\(kind) none" }
            return found.map { "\(kind) port=\($0.port) dir=\($0.direction) pt=\($0.payloadTypes.joined(separator: ","))" }
                .joined(separator: "; ")
        }
        return "\(label): \(describe("video")) | \(describe("audio"))"
    }

    public static func transceiverLine(mediaType: String, mid: String?, direction: String, currentDirection: String?) -> String {
        "transceiver \(mediaType) mid=\(mid ?? "nil") dir=\(direction) current=\(currentDirection ?? "nil")"
    }

    public static func encodingLine(active: Bool, maxBitrateBps: Int?, maxFramerate: Int?, scaleResolutionDownBy: Double?, index: Int) -> String {
        "sender encoding[\(index)] active=\(active) maxBitrateBps=\(maxBitrateBps.map(String.init) ?? "nil") "
            + "maxFramerate=\(maxFramerate.map(String.init) ?? "nil") scaleDown=\(scaleResolutionDownBy.map { String($0) } ?? "nil")"
    }

    /// The 2 s stats sample for video; nil when the report has no video stream at all.
    /// `derived` is the aggregated sample; it adds `loss=` (percent, last 10 s), `jitterMs=`, `rttMs=`, `targetKbps=` and
    /// `sentKbps=` (what the encoder aims for and what really left). No addresses.
    public static func videoStatsLine(_ stats: [RawStat], derived: MediaStats? = nil) -> String? {
        func f(_ v: Double?, scale: Double, digits: Int = 0) -> String {
            v.map { String(format: "%.\(digits)f", $0 * scale) } ?? "nil"
        }
        func kind(_ s: RawStat) -> String? { s.strings["kind"] ?? s.strings["mediaType"] }
        func n(_ s: RawStat?, _ k: String) -> String { s?.numbers[k].map { String(Int64($0.rounded())) } ?? "nil" }
        func t(_ s: RawStat?, _ k: String) -> String { s?.strings[k] ?? "nil" }
        func secs(_ s: RawStat?, _ k: String) -> String { s?.numbers[k].map { String(format: "%.2f", $0) } ?? "nil" }
        let out = stats.first { $0.type == "outbound-rtp" && kind($0) == "video" }
        let inn = stats.first { $0.type == "inbound-rtp" && kind($0) == "video" }
        var pair: RawStat?
        if let tid = stats.first(where: { $0.type == "transport" })?.strings["selectedCandidatePairId"] {
            pair = stats.first { $0.id == tid }
        }
        if pair == nil {
            pair = stats.first { $0.type == "candidate-pair" && ($0.numbers["nominated"] ?? 0) == 1 && $0.strings["state"] == "succeeded" }
        }
        guard out != nil || inn != nil else { return nil }
        return "videoStats out[bytesSent=\(n(out, "bytesSent")) framesEncoded=\(n(out, "framesEncoded")) framesSent=\(n(out, "framesSent")) "
            + "encoder=\(t(out, "encoderImplementation")) limit=\(t(out, "qualityLimitationReason")) target=\(n(out, "targetBitrate")) "
            + "size=\(n(out, "frameWidth"))x\(n(out, "frameHeight")) fps=\(n(out, "framesPerSecond")) "
            + "resChanges=\(n(out, "qualityLimitationResolutionChanges"))] "
            + "in[bytesReceived=\(n(inn, "bytesReceived")) framesReceived=\(n(inn, "framesReceived")) framesDecoded=\(n(inn, "framesDecoded")) "
            + "pli=\(n(inn, "pliCount")) decoder=\(t(inn, "decoderImplementation")) "
            + "fps=\(n(inn, "framesPerSecond")) freezes=\(n(inn, "freezeCount")) freezeSecs=\(secs(inn, "totalFreezesDuration")) "
            + "dropped=\(n(inn, "framesDropped")) nack=\(n(inn, "nackCount"))] "
            + "availableOutgoing=\(n(pair, "availableOutgoingBitrate")) "
            + "loss=\(f(derived?.videoLossFraction, scale: 100, digits: 1)) jitterMs=\(f(derived?.jitter, scale: 1000)) "
            + "rttMs=\(f(derived?.roundTripTime, scale: 1000)) targetKbps=\(f(derived?.videoTargetBps, scale: 0.001)) "
            + "sentKbps=\(f(derived?.videoSentBps, scale: 0.001))"
    }

    /// `iceState <state>`: every ICE connection state change.
    public static func iceStateLine(_ state: IceState) -> String { "iceState \(state)" }

    /// The selected candidate pair as `icePath local=<type> remote=<type> proto=<udp|tcp> rtt=<ms>`; nil without a selected
    /// pair. Candidate types and protocol only, each from a fixed set: never an address, port or candidate string.
    public static func icePathLine(_ stats: [RawStat]) -> String? {
        guard let p = icePath(stats) else { return nil }
        return "icePath local=\(p.local) remote=\(p.remote) proto=\(p.proto)\(p.relayProto.map { " relayProto=\($0)" } ?? "") rtt=\(p.rtt)"
    }

    fileprivate static func icePath(_ stats: [RawStat]) -> (local: String, remote: String, proto: String, relayProto: String?, rtt: String)? {
        guard let tid = stats.first(where: { $0.type == "transport" })?.strings["selectedCandidatePairId"],
              let pair = stats.first(where: { $0.id == tid }),
              let lid = pair.strings["localCandidateId"], let rid = pair.strings["remoteCandidateId"],
              let l = stats.first(where: { $0.id == lid }), let r = stats.first(where: { $0.id == rid }) else { return nil }
        let types: Set<String> = ["host", "srflx", "prflx", "relay"]
        func type(_ s: RawStat) -> String { s.strings["candidateType"].flatMap { types.contains($0) ? $0 : nil } ?? "unknown" }
        let proto = ["udp", "tcp"].contains(l.strings["protocol"] ?? "") ? l.strings["protocol"]! : "unknown"
        let rtt = pair.numbers["currentRoundTripTime"].map { String(Int(($0 * 1000).rounded())) } ?? "nil"
        // For a local relay candidate `protocol` is the relayed leg; `relayProtocol` is the client-to-TURN leg.
        let relayProto = type(l) == "relay"
            ? (["udp", "tcp", "tls"].contains(l.strings["relayProtocol"] ?? "") ? l.strings["relayProtocol"]! : "unknown") : nil
        return (type(l), type(r), proto, relayProto, rtt)
    }

    #if canImport(os)
    private static let logger = Logger(subsystem: "app.messenger", category: "calls")
    #endif

    public static func log(_ message: String) {
        #if canImport(os)
        logger.info("\(message, privacy: .public)")
        #endif
    }
}

/// Logs the selected path once when it is first known and again only when its types or protocol change (not on rtt alone).
public struct IcePathTracker: Sendable {
    private var last: String?
    public init() {}
    public mutating func update(_ stats: [RawStat]) -> String? {
        guard let p = CallDiagnostics.icePath(stats) else { return nil }
        let key = "\(p.local)/\(p.remote)/\(p.proto)/\(p.relayProto ?? "")"
        guard key != last else { return nil }
        last = key
        return CallDiagnostics.icePathLine(stats)
    }
}
