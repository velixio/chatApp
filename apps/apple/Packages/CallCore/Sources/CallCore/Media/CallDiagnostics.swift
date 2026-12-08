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
    public static func videoStatsLine(_ stats: [RawStat]) -> String? {
        func kind(_ s: RawStat) -> String? { s.strings["kind"] ?? s.strings["mediaType"] }
        func n(_ s: RawStat?, _ k: String) -> String { s?.numbers[k].map { String(Int64($0.rounded())) } ?? "nil" }
        func t(_ s: RawStat?, _ k: String) -> String { s?.strings[k] ?? "nil" }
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
            + "size=\(n(out, "frameWidth"))x\(n(out, "frameHeight"))] "
            + "in[bytesReceived=\(n(inn, "bytesReceived")) framesReceived=\(n(inn, "framesReceived")) framesDecoded=\(n(inn, "framesDecoded")) "
            + "pli=\(n(inn, "pliCount")) decoder=\(t(inn, "decoderImplementation"))] "
            + "availableOutgoing=\(n(pair, "availableOutgoingBitrate"))"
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
