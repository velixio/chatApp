import Foundation
import AppCore

/// Collects one call's quality numbers and produces its `CallQualityRecord` when the call ends. Pure: times come in as
/// arguments, nothing is read from the system, and nothing it is fed can name the other person, the call, the chat or an
/// address (the inputs are enums, counts and fixed-set words). The runner feeds it.
public struct CallQualityRecorder: Sendable {

    /// A call that never connected for 30 s (the machine's setup deadline) ended by timeout.
    private static let setupTimeout: TimeInterval = 29.5
    private static let lossWindow: TimeInterval = 10
    private static let minLossWindow: TimeInterval = 5

    private let role: CallQualityRecord.Role
    private let startedAt: Date
    private var video: Bool
    private var network: CallQualityRecord.Network = .other
    private var mode: CallQualityRecord.Mode = .balanced
    private var contextKnown = false
    private var answeredAt: Date?
    private var connectedAt: Date?
    private var finished = false

    // How it ended
    private var localEnd = false, localFailure = false, remoteEnd = false, iceFailedSeen = false

    // ICE
    private var lastIce: IceState?
    private var iceDisconnects = 0

    // Stats
    private var rttCounts: [Int: Int] = [:]
    private var rttSamples = 0
    private var lastPath: (local: CallQualityRecord.Path, remote: CallQualityRecord.Path, proto: CallQualityRecord.RelayProto?)?
    private var pathChanges = 0
    private var freezeCount = 0, freezeSeconds = 0.0
    private var lastFreezeCount: Int?, lastFreezeSeconds: Double?
    private var limitCounts: [CallQualityRecord.Limit: Int] = [:]
    private var lossWindowStart: Date?
    private var windowExpected = 0.0, windowLost = 0.0
    private var lastPackets: Int64 = 0
    private var maxLoss: Double?

    // Video
    private var capturing = false
    private var capturedTier: VideoTier?
    private var everCaptured = false
    private var lastTier: CallQualityRecord.Tier?
    private var tierChanges = 0, captureRestarts = 0
    private var topTier: CallQualityRecord.Tier?, lowTier: CallQualityRecord.Tier?

    public init(role: CallQualityRecord.Role, startedAt: Date, video: Bool) {
        self.role = role; self.startedAt = startedAt; self.video = video
    }

    // MARK: - Feeding

    /// The network and data mode at the start of the call. Only the first call of this counts.
    /// `wired` is true when the device's path is wired Ethernet (the network type itself has no such case).
    public mutating func noteContext(network: NetworkType, mode: DataMode, wired: Bool = false) {
        guard !contextKnown else { return }
        contextKnown = true
        switch network {
        case .wifi: self.network = wired ? .wired : .wifi
        case .mobile: self.network = .cellular
        case .offline: self.network = .other
        }
        switch mode {
        case .ultraLow, .dataSaver: self.mode = .dataSaver
        case .balanced: self.mode = .balanced
        case .high: self.mode = .high
        }
    }

    /// The call's phase and whether it shows video. The first `.active` is the moment the media connected.
    public mutating func noteState(phase: CallPhase, video: Bool, at: Date) {
        if video { self.video = true }
        if phase == .active, connectedAt == nil {
            connectedAt = at
            lossWindowStart = at
        }
    }

    /// The callee tapped answer.
    public mutating func noteAnswered(at: Date) { if answeredAt == nil { answeredAt = at } }
    /// This device hung up, declined or cancelled.
    public mutating func noteLocalEnd() { localEnd = true }
    /// Media, ICE or sealing failed on this device.
    public mutating func noteLocalFailure() { localFailure = true }
    /// The server told us the other side ended the call.
    public mutating func noteRemoteEnd(reason: String) { remoteEnd = true }

    public mutating func noteIce(_ state: IceState) {
        defer { lastIce = state }
        if state == .failed { iceFailedSeen = true }
        if state == .disconnected || state == .failed, lastIce == .connected || lastIce == .completed { iceDisconnects += 1 }
    }

    /// A quality change sent to the media session (`setVideo`). `nil` turns the camera off.
    public mutating func noteVideo(tier: VideoTier?, ceiling: DataMode) {
        guard let effective = MediaLogic.effectiveTier(tier, ceiling: ceiling) else {
            capturing = false
            return
        }
        video = true
        let plan = MediaLogic.capturePlan(running: capturing, capturedTier: capturedTier, tier: effective, ceiling: ceiling)
        if plan.restart {
            if everCaptured { captureRestarts += 1 }
            everCaptured = true
            capturing = true
            capturedTier = plan.captureTier
        }
        let named = Self.name(effective)
        if let last = lastTier, last != named { tierChanges += 1 }
        lastTier = named
        topTier = max(topTier ?? named, named)
        lowTier = min(lowTier ?? named, named)
    }

    /// `p270` is not in the server's set: it is recorded as the next lower name.
    private static func name(_ tier: VideoTier) -> CallQualityRecord.Tier {
        switch tier {
        case .p180, .p270: .p180
        case .p360: .p360
        case .p540: .p540
        case .p720: .p720
        case .p1080: .p1080
        }
    }

    /// One 2-second stats sample. Samples before the call connected are ignored.
    public mutating func noteStats(_ s: MediaStats, at: Date) {
        guard connectedAt != nil else { return }
        if let rtt = s.roundTripTime, rtt >= 0 {
            rttCounts[min(60_000, Int((rtt * 1000).rounded())), default: 0] += 1
            rttSamples += 1
        }
        notePath(s)
        noteFreezes(s)
        if let reason = s.sendLimit, let limit = CallQualityRecord.Limit(rawValue: reason) { limitCounts[limit, default: 0] += 1 }
        noteLoss(s, at: at)
    }

    private mutating func notePath(_ s: MediaStats) {
        guard let l = s.pathLocal.flatMap(CallQualityRecord.Path.init(rawValue:)), let r = s.pathRemote.flatMap(CallQualityRecord.Path.init(rawValue:)) else { return }
        let proto = l == .relay ? s.relayProto.flatMap(CallQualityRecord.RelayProto.init(rawValue:)) : nil
        if let last = lastPath, last.local != l || last.remote != r || last.proto != proto { pathChanges += 1 }
        lastPath = (l, r, proto)
    }

    /// The counters are cumulative per connection; a lower value means a new connection, so it starts over.
    private mutating func noteFreezes(_ s: MediaStats) {
        if let c = s.videoFreezeCount {
            freezeCount += c >= (lastFreezeCount ?? 0) ? c - (lastFreezeCount ?? 0) : c
            lastFreezeCount = c
        }
        if let d = s.videoFreezeSeconds {
            freezeSeconds += d >= (lastFreezeSeconds ?? 0) ? d - (lastFreezeSeconds ?? 0) : d
            lastFreezeSeconds = d
        }
    }

    /// Loss in 10-second windows from the 2-second samples (each gives the fraction since the last one and the packet
    /// counter); a window of at least 5 seconds counts, the highest wins.
    private mutating func noteLoss(_ s: MediaStats, at: Date) {
        let delta = max(0, s.audioPacketsReceived - lastPackets)   // audio only: video packets must not make a silent call read as 0 % loss
        lastPackets = s.audioPacketsReceived
        let f = min(0.99, max(0, s.inboundLossFraction))
        let expected = Double(delta) / (1 - f)
        windowExpected += expected
        windowLost += expected * f
        if let start = lossWindowStart, at.timeIntervalSince(start) >= Self.lossWindow {
            closeWindow()
            lossWindowStart = at
        }
    }

    private mutating func closeWindow() {
        if windowExpected > 0 { maxLoss = max(maxLoss ?? 0, min(100, windowLost / windowExpected * 100)) }
        windowExpected = 0; windowLost = 0
    }

    // MARK: - Result

    /// The record for a call that ended for `reason`; nil if it already produced one, or if it ended because another of
    /// the user's devices answered (this device took no part in the call).
    public mutating func finish(reason: CallEndReason, at: Date) -> CallQualityRecord? {
        guard !finished, reason != .answeredElsewhere else { return nil }
        finished = true
        if let start = lossWindowStart, at.timeIntervalSince(start) >= Self.minLossWindow { closeWindow() }
        let connected = connectedAt != nil
        let setupStart = answeredAt ?? startedAt
        let waited = at.timeIntervalSince(setupStart)
        return CallQualityRecord(
            startedAt: startedAt, role: role, video: video,
            outcome: outcome(reason, connected: connected), endReason: endReason(reason, waited: waited),
            setupMs: connectedAt.map { max(0, Int(($0.timeIntervalSince(setupStart) * 1000).rounded())) },
            durationS: connectedAt.map { max(0, Int(at.timeIntervalSince($0))) } ?? 0,
            pathLocal: lastPath?.local, pathRemote: lastPath?.remote, relayProto: lastPath?.proto,
            pathChanges: pathChanges, iceDisconnects: iceDisconnects,
            rttMs: median(), lossPct: maxLoss.map { ($0 * 100).rounded() / 100 },
            freezeCount: freezeCount, freezeMs: Int((freezeSeconds * 1000).rounded()),
            tierChanges: tierChanges, captureRestarts: captureRestarts, topTier: topTier, lowTier: lowTier,
            limit: video ? commonLimit() : nil, network: network, dataMode: mode)
    }

    private func outcome(_ reason: CallEndReason, connected: Bool) -> CallQualityRecord.Outcome {
        if connected { return .connected }
        switch reason {
        case .declined: return .declined
        case .missed: return .missed
        case .hungUp: return .cancelled
        case .failed, .connectionLost, .answeredElsewhere: return .failed
        }
    }

    private func endReason(_ reason: CallEndReason, waited: TimeInterval) -> CallQualityRecord.EndReason {
        switch reason {
        case .hungUp, .declined:
            return localEnd ? .hangup : .remoteHangup
        case .missed: return .timeout
        case .connectionLost: return .iceFailed
        case .answeredElsewhere: return .other
        case .failed:
            if iceFailedSeen { return .iceFailed }
            if localFailure { return .localError }
            if remoteEnd { return .other }
            if connectedAt == nil, waited >= Self.setupTimeout { return .timeout }
            return .other
        }
    }

    private func median() -> Int? {
        guard rttSamples > 0 else { return nil }
        let keys = rttCounts.keys.sorted()
        func value(at index: Int) -> Int {
            var seen = 0
            for k in keys { seen += rttCounts[k] ?? 0; if index < seen { return k } }
            return keys.last ?? 0
        }
        let lo = value(at: (rttSamples - 1) / 2), hi = value(at: rttSamples / 2)
        return (lo + hi + 1) / 2
    }

    /// The limit seen on most samples; a tie goes to the worse one.
    private func commonLimit() -> CallQualityRecord.Limit? {
        let order: [CallQualityRecord.Limit] = [.noLimit, .bandwidth, .cpu]
        var best: CallQualityRecord.Limit?
        for l in order { if let c = limitCounts[l], c >= (best.flatMap { limitCounts[$0] } ?? 0) { best = l } }
        return best
    }

    /// The record for an incoming call this device refused because it was already in a call.
    public static func busy(startedAt: Date, video: Bool, network: NetworkType, mode: DataMode, wired: Bool = false) -> CallQualityRecord {
        var r = CallQualityRecorder(role: .callee, startedAt: startedAt, video: video)
        r.noteContext(network: network, mode: mode, wired: wired)
        var rec = r.finish(reason: .declined, at: startedAt)!
        rec.outcome = .busy
        rec.endReason = .other
        return rec
    }
}
