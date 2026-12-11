import Foundation
import AppCore

/// WebRTC-free logic used by CallMedia's `WebRTCMediaSession`, kept here so it runs in Linux tests.
public enum MediaLogic {
    /// Maps `RTCIceConnectionState.rawValue` (new0 checking1 connected2 completed3 failed4 disconnected5 closed6).
    public static func iceState(fromRTCRaw raw: Int) -> IceState? {
        switch raw {
        case 0: return .new
        case 1: return .checking
        case 2: return .connected
        case 3: return .completed
        case 4: return .failed
        case 5: return .disconnected
        case 6: return .closed
        default: return nil
        }
    }

    /// Whether the audio sender's encodings must be written to match `want` (some encoding differs, or none exist yet).
    public static func needsEncodingWrite(encodingsActive: [Bool], want: Bool) -> Bool {
        encodingsActive.contains { $0 != want }
    }

    /// `calls.audio open ok|fail sendActive=<bool>`: the result of opening the audio send encoding.
    public static func audioOpenLine(ok: Bool, sendActive: Bool, noEncodings: Bool = false) -> String {
        "calls.audio open \(ok && sendActive ? "ok" : "fail") sendActive=\(sendActive)\(noEncodings ? " noEncodings" : "")"
    }

    /// `iceCandidatePoolSize`: 2 for the caller, so gathering runs while the call rings; otherwise 1 when prewarming, else 0.
    /// The callee stays at 0 until it has consented (its candidates reveal its address).
    public static func candidatePoolSize(prewarm: Bool, caller: Bool = false) -> Int32 { caller ? 2 : (prewarm ? 1 : 0) }

    /// A relay-only call needs at least one TURN server to gather anything.
    public static func hasTurn(_ servers: [IceServer]) -> Bool {
        servers.contains { $0.urls.contains { $0.lowercased().hasPrefix("turn:") || $0.lowercased().hasPrefix("turns:") } }
    }

    /// Opus bitrate cap for the RTP sender: at most the profile's `maxAverageBitrate`.
    public static func senderBitrateCap(requested bps: Int, profile: AudioProfile) -> Int {
        max(0, min(bps, profile.maxAverageBitrate))
    }

    /// Bandwidth estimator ceiling (`setBweMinBitrateBps(nil, nil, max)`): the wire budget of the lowest mode whose Opus
    /// target covers `audioBitrate` (the highest mode's budget above that), plus the video sender's cap when video is on.
    /// Without it WebRTC's estimator may grow to 1 Gbps; under loss its loss-based stage pads up to that estimate and
    /// probes after each drop, so an audio call sends payload-less padding far past its budget.
    public static func bweMaxBitrate(audioBitrate: Int, videoBitrate: Int = 0) -> Int {
        let modes = DataMode.allCases.map { AudioProfile.for($0) }.sorted { $0.maxAverageBitrate < $1.maxAverageBitrate }
        let audio = modes.first { $0.maxAverageBitrate >= audioBitrate } ?? modes[modes.count - 1]
        return audio.wireBudget + max(0, videoBitrate)
    }

    /// The video part of the estimator ceiling: while video is on, enough for the highest tier the data-mode ceiling
    /// allows (so the estimate can probe above the current tier and the adaptor can step up); 0 when video is off.
    /// The adaptor holds the top tier only at an estimate of need / `stepDownMargin` and steps up to it at
    /// need x `stepUpMargin` (need = audio budget + the tier's minimum), so the cap is at least the larger of the tier's
    /// max bitrate and that step-up estimate minus the audio budget. A lower cap pins the estimate below what the
    /// adaptor needs and the top tier can never hold.
    public static func bweVideoCeiling(tier: VideoTier?, ceiling: DataMode) -> Int {
        guard tier != nil else { return 0 }
        let top = VideoLadder.spec(VideoLadder.allowed(ceiling: ceiling) ?? .p180)
        let audio = AudioProfile.for(ceiling).wireBudget
        let stepUp = Int((Double(audio + top.minBps) * QualityAdaptor.stepUpMargin).rounded(.up)) - audio
        return max(top.maxBps, stepUp)
    }

    /// A tier never exceeds what the data-mode ceiling allows.
    public static func clampTier(_ tier: VideoTier, ceiling: DataMode) -> VideoTier {
        min(tier, VideoLadder.allowed(ceiling: ceiling) ?? .p180)
    }

    /// The tier `setVideo` actually applies: `nil` stays off, anything else is clamped to the ceiling the call machine passed.
    public static func effectiveTier(_ tier: VideoTier?, ceiling: DataMode) -> VideoTier? {
        tier.map { clampTier($0, ceiling: ceiling) }
    }

    /// The tier whose camera format the capturer runs at for a ceiling: the highest tier the ceiling allows.
    /// Lower tiers are produced by downscaling that one capture, so tier steps never restart the camera.
    public static func captureTier(ceiling: DataMode) -> VideoTier { VideoLadder.allowed(ceiling: ceiling) ?? .p180 }

    public struct CapturePlan: Sendable, Equatable {
        /// True when the capturer must be (re)started. False: only the output size is adapted.
        public var restart: Bool
        /// The tier whose camera format is (or will be) captured.
        public var captureTier: VideoTier
        /// Output size and frame rate to adapt the shared source to (the effective tier's).
        public var width: Int, height: Int, fps: Int
    }

    /// Decides whether a `setVideo` needs a camera restart. It does only when capture is not running or runs at a
    /// different capture tier than the ceiling needs (video turned on, ceiling changed). A tier change inside the same
    /// ceiling just adapts the output to the effective tier's size.
    public static func capturePlan(running: Bool, capturedTier: VideoTier?, tier: VideoTier, ceiling: DataMode) -> CapturePlan {
        let cap = captureTier(ceiling: ceiling)
        let p = videoParameters(clampTier(tier, ceiling: ceiling))
        return CapturePlan(restart: !running || capturedTier != cap, captureTier: cap, width: p.width, height: p.height, fps: p.fps)
    }

    /// Height the shared source actually outputs: the adapted size, but never above what the camera format delivers.
    public static func outputHeight(planHeight: Int, formatHeight: Int?) -> Int {
        formatHeight.map { min(planHeight, $0) } ?? planHeight
    }

    /// Encoder downscale for a preview connection that shares the owner's source: the owner's output height over this
    /// connection's tier height, never below 1. `nil` owner height (unknown) means no scaling.
    public static func followerScale(ownerOutputHeight: Int?, tierHeight: Int) -> Double {
        guard let h = ownerOutputHeight, tierHeight > 0 else { return 1 }
        return max(1, Double(h) / Double(tierHeight))
    }

    /// Video tier -> size, max bitrate and fps, from the `VideoLadder` table (the plan's single source).
    public static func videoParameters(_ tier: VideoTier) -> (width: Int, height: Int, maxBitrate: Int, fps: Int) {
        let l = VideoLadder.spec(tier)
        return (l.width, l.height, l.maxBps, l.fps)
    }
}

/// The stats sample period, and the one place where seconds become samples (rules are written in seconds).
public enum SamplePeriod {
    /// `CallRunner` feeds a stats sample every 2 s.
    public static let seconds = 2.0
    /// Whole samples that cover `s` seconds, rounded up (3 s is 2 samples, 10 s is 5, 20 s is 10, 60 s is 30).
    public static func samples(_ s: Double) -> Int { Int((s / seconds).rounded(.up)) }
}

/// One entry of an `RTCStatisticsReport`, flattened to numbers and strings.
public struct RawStat: Sendable, Equatable {
    public var id: String, type: String
    public var numbers: [String: Double]
    public var strings: [String: String]
    public init(id: String, type: String, numbers: [String: Double] = [:], strings: [String: String] = [:]) {
        self.id = id; self.type = type; self.numbers = numbers; self.strings = strings
    }
}

/// Turns raw stats entries into `MediaStats`. Keeps the previous inbound counters to give loss since the last sample.
public struct MediaStatsAggregator: Sendable {
    private var lastReceived: Double = 0, lastLost: Double = 0
    private var lastVideoBytes: Double = 0
    /// Cumulative (packets sent, packets the peer reports lost) of the video stream, newest last: the loss window.
    private var videoLossPoints: [(sent: Double, lost: Double)] = []
    public init() {}

    public mutating func aggregate(_ stats: [RawStat]) -> MediaStats {
        var out = MediaStats()
        let byId = Dictionary(stats.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

        // Selected pair: transport.selectedCandidatePairId, else a nominated/succeeded pair.
        var pair: RawStat?
        if let tid = stats.first(where: { $0.type == "transport" })?.strings["selectedCandidatePairId"] { pair = byId[tid] }
        if pair == nil {
            pair = stats.first { $0.type == "candidate-pair" && ($0.numbers["nominated"] ?? 0) == 1 && $0.strings["state"] == "succeeded" }
        }
        if let p = pair {
            out.availableOutgoingBitrate = p.numbers["availableOutgoingBitrate"]
            out.roundTripTime = p.numbers["currentRoundTripTime"]
            if let lid = p.strings["localCandidateId"], let l = byId[lid] { out.usingRelay = l.strings["candidateType"] == "relay" }
        }

        // No pair round-trip time (some platforms): the peer's report of our video, else of our audio.
        if out.roundTripTime == nil {
            for k in ["video", "audio"] {
                if let r = stats.first(where: { $0.type == "remote-inbound-rtp" && ($0.strings["kind"] ?? $0.strings["mediaType"]) == k }),
                   let rtt = r.numbers["roundTripTime"] { out.roundTripTime = rtt; break }
            }
        }

        var received = 0.0, lost = 0.0
        for s in stats {
            switch (s.type, s.strings["kind"] ?? s.strings["mediaType"]) {
            case ("inbound-rtp", "audio"):
                received += s.numbers["packetsReceived"] ?? 0
                lost += s.numbers["packetsLost"] ?? 0
                out.jitter = s.numbers["jitter"]
                out.packetsReceived += Int64(s.numbers["packetsReceived"] ?? 0)
                out.audioPacketsReceived += Int64(s.numbers["packetsReceived"] ?? 0)
                out.bytesReceived += Int64(s.numbers["bytesReceived"] ?? 0)
                if let c = s.strings["codecId"], let codec = byId[c]?.strings["mimeType"] { out.audioCodec = codec }
            case ("outbound-rtp", "audio"):
                out.bytesSent += Int64(s.numbers["bytesSent"] ?? 0)
                out.packetsSent += Int64(s.numbers["packetsSent"] ?? 0)
                if out.audioCodec == nil, let c = s.strings["codecId"], let codec = byId[c]?.strings["mimeType"] { out.audioCodec = codec }
            default: break
            }
        }
        // Transport totals (whole connection) win over the audio-only sums when present.
        if let t = stats.first(where: { $0.type == "transport" }) {
            if let v = t.numbers["bytesSent"] { out.bytesSent = Int64(v) }
            if let v = t.numbers["bytesReceived"] { out.bytesReceived = Int64(v) }
            if let v = t.numbers["packetsSent"] { out.packetsSent = Int64(v) }
            if let v = t.numbers["packetsReceived"] { out.packetsReceived = Int64(v) }
        }
        aggregateVideoSend(stats, into: &out)
        if let p = CallDiagnostics.icePath(stats) {
            out.pathLocal = p.local; out.pathRemote = p.remote; out.relayProto = p.relayProto
        }
        for s in stats {
            switch (s.type, s.strings["kind"] ?? s.strings["mediaType"]) {
            case ("inbound-rtp", "video"):
                if let c = s.numbers["freezeCount"] { out.videoFreezeCount = Int(c) }
                if let d = s.numbers["totalFreezesDuration"] { out.videoFreezeSeconds = d }
            case ("outbound-rtp", "video"):
                if let r = s.strings["qualityLimitationReason"] { out.sendLimit = r }
            default: break
            }
        }
        let dRecv = received - lastReceived, dLost = max(0, lost - lastLost)
        if dRecv >= 0, dRecv + dLost > 0 { out.inboundLossFraction = dLost / (dRecv + dLost) }
        lastReceived = received; lastLost = lost
        return out
    }

    /// Video send health: limit reason, target, bytes sent since the last sample, and the peer-reported loss of the sent
    /// video over the last `lossWindowSeconds`. All nil when the report has no outbound video.
    private mutating func aggregateVideoSend(_ stats: [RawStat], into out: inout MediaStats) {
        func kind(_ s: RawStat) -> String? { s.strings["kind"] ?? s.strings["mediaType"] }
        guard let o = stats.first(where: { $0.type == "outbound-rtp" && kind($0) == "video" }) else { return }
                out.videoTargetBps = o.numbers["targetBitrate"]
        if let bytes = o.numbers["bytesSent"] {
            let delta = max(0, bytes - lastVideoBytes)
            lastVideoBytes = bytes
            out.videoSending = delta > 0
            out.videoSentBps = delta * 8 / SamplePeriod.seconds
        }
        if let r = stats.first(where: { $0.type == "remote-inbound-rtp" && kind($0) == "video" }),
           let lost = r.numbers["packetsLost"], let sent = o.numbers["packetsSent"] {
            videoLossPoints.append((sent, lost))
            if videoLossPoints.count > SamplePeriod.samples(Self.lossWindowSeconds) + 1 { videoLossPoints.removeFirst() }
            if let first = videoLossPoints.first, videoLossPoints.count > 1, sent - first.sent > 0 {
                out.videoLossFraction = min(1, max(0, (lost - first.lost) / (sent - first.sent)))
            }
        }
    }

    public static let lossWindowSeconds = 10.0
}

/// Decides when the peer's video starts or stops, from the inbound video frame counter sampled about once a second.
/// A sender that turns video off sends no frames, so the counter stops growing.
public struct RemoteVideoDetector: Sendable {
    public private(set) var active = false
    private var last: Double = 0, stalls = 0
    private let stallLimit: Int
    public init(stallLimit: Int = 2) { self.stallLimit = stallLimit }

    /// Returns the new state when it changed, nil otherwise.
    public mutating func sample(frames: Double?) -> Bool? {
        if let f = frames, f > last {
            last = f; stalls = 0
            if !active { active = true; return true }
            return nil
        }
        if let f = frames, f < last { last = f }   // counter reset after a restart
        stalls += 1
        if active, stalls >= stallLimit { active = false; return false }
        return nil
    }
}
