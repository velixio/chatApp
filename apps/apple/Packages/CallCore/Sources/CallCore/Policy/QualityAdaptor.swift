import AppCore

public struct AdaptorOutput: Equatable, Sendable {
    public var mode: DataMode
    public var video: VideoTier?
    public var videoBitrate: Int?
    public var quality: CallQuality
    public var banner: CallBanner?
}

/// Picks the audio mode and video tier a network can sustain, from a `MediaStats` sample every 2 s.
/// Degrades video tier, then video off, then audio. Recovers one level after several good samples.
/// The session caps the estimate at the current level's ceiling (`MediaStats.bweCeiling`), so an estimate at the cap
/// means "at least the cap": it counts as enough headroom to try the next level. For a grace period after a step-up a
/// low estimate alone does not step down (WebRTC ramps up gradually); loss still does. A step-up that fails (loss in
/// the grace period, or an estimate still low when it ends) starts a hold-off, doubling with each failure in a row.
public struct QualityAdaptor: Sendable {
    public static let stepDownMargin = 0.85
    public static let stepUpMargin = 1.3
    public static let lossDown = 0.10
    public static let lossUpMax = 0.02
    public static let goodSamplesToStepUp = 5
    public static let audioOnlyBelow = 60_000.0
    /// An estimate at or above this share of the session's ceiling is capped, not measured.
    public static let saturatedShare = 0.95
    /// Samples without a step-up after a failed one (30 s); doubles per failure in a row, up to `maxHoldOffFactor`.
    public static let stepUpHoldOffSamples = 15
    public static let maxHoldOffFactor = 4
    /// Samples after a step-up (10 s) in which a low estimate alone does not step down: WebRTC ramps up gradually.
    public static let stepUpGraceSamples = 5
    /// Samples with an estimate (10 s) after the call or its video starts in which a low estimate alone does not step
    /// down: WebRTC's first estimates are low and ramp up. Loss still steps down.
    public static let startupGraceSamples = 5

    /// The most a call starts video at, and the most a mid-call video-on starts at: WebRTC's first estimates are low, so
    /// the start is modest and the estimate climbs (a jump up is allowed during the startup grace).
    public static let callStartTier = VideoTier.p540
    public static let videoOnStartTier = VideoTier.p360

    static func startTier(ceiling: DataMode, cap: VideoTier) -> VideoTier? {
        VideoLadder.allowed(ceiling: ceiling).map { min($0, cap) }
    }

    private struct Level: Equatable { var mode: DataMode; var tier: VideoTier? }

    private var ceiling: DataMode
    private var videoWanted: Bool
    private var current: Level
    private var badLossRun = 0
    private var goodRun = 0
    private var lastAvail: Double?
    private var samplesSinceStepUp: Int?   // set from a step-up until its grace period ends
    private var failedStepUps = 0
    private var holdOff = 0
    private var peakTier: VideoTier?       // the highest tier this call has shown; the banner compares against it
    private var startupSamples: Int?     // counts samples with an estimate from the call or video start

    public init(ceiling: DataMode, videoWanted: Bool) {
        self.ceiling = ceiling
        self.videoWanted = videoWanted
        self.current = Level(mode: ceiling, tier: videoWanted ? Self.startTier(ceiling: ceiling, cap: Self.callStartTier) : nil)
        if current.tier != nil { startupSamples = 0 }
    }

    public mutating func setCeiling(_ c: DataMode) {
        let raised = c > ceiling
        ceiling = c
        if raised, let tier = current.tier {
            // Video levels only exist at the ceiling mode, so a running video call moves up with the ceiling.
            current = Level(mode: c, tier: tier)
        } else {
            clamp()
        }
    }

    public mutating func setVideoWanted(_ on: Bool) {
        let turnedOn = on && !videoWanted
        videoWanted = on
        clamp()
        if turnedOn { startupSamples = 0; peakTier = nil }
        // Jump straight to the best level the last known bandwidth supports instead of waiting for good samples.
        if turnedOn, let avail = lastAvail {
            let ladder = levels()
            if let idx = ladder.firstIndex(of: current),
               let target = ladder[...idx].first(where: { fits($0, avail) }) {
                current = target
            }
        }
        // A user turning video on is never refused for a low estimate: while the call was audio only, the estimate sat at
        // the audio budget (it could never show room for video), and a degraded audio mode would keep video off too.
        // Start at the lowest tier at the ceiling mode, which raises the cap; the startup grace gives the estimate time
        // to climb, and loss or a still-low estimate after it steps down again.
        if turnedOn, current.tier == nil, VideoLadder.allowed(ceiling: ceiling) != nil {
            current = Level(mode: ceiling, tier: Self.startTier(ceiling: ceiling, cap: Self.videoOnStartTier))
            samplesSinceStepUp = 0
        }
        goodRun = 0
    }

    public mutating func ingest(_ s: MediaStats) -> AdaptorOutput {
        let ladder = levels()
        let idx = ladder.firstIndex(of: current) ?? (ladder.count - 1)

        badLossRun = s.inboundLossFraction > Self.lossDown ? badLossRun + 1 : 0
        let lossTrigger = badLossRun >= 2

        // No bandwidth estimate: hold. Only the loss rule applies, and goodRun is neither counted nor reset.
        guard let measured = s.availableOutgoingBitrate else {
            if lossTrigger {
                goodRun = 0
                badLossRun = 0
                if idx < ladder.count - 1 { stepDown(to: ladder[idx + 1]) }
            }
            return output(avail: lastAvail ?? .infinity)
        }
        let avail = measured
        lastAvail = measured
        // After a step-up the estimate needs a few samples to climb: a low estimate alone waits for the grace period.
        var graceEnded = false
        if let n = samplesSinceStepUp {
            samplesSinceStepUp = n + 1
            graceEnded = n + 1 >= Self.stepUpGraceSamples
        }
        let inStartup = startupSamples != nil
        // Samples 1...startupGraceSamples are in the startup grace.
        var startupEnded = true
        if let n = startupSamples {
            startupEnded = false
            startupSamples = n + 1 >= Self.startupGraceSamples ? nil : n + 1
        }
        let inGrace = (samplesSinceStepUp != nil && !graceEnded) || !startupEnded
        let lowEstimate = avail < Double(need(ladder[idx])) * Self.stepDownMargin
            || (current.tier != nil && avail < Self.audioOnlyBelow)
        let bandwidthBad = lowEstimate && !inGrace
        if graceEnded && !bandwidthBad && !lossTrigger {
            samplesSinceStepUp = nil   // the step-up held
            failedStepUps = 0
        }

        if bandwidthBad || lossTrigger {
            goodRun = 0
            if idx < ladder.count - 1 {
                if bandwidthBad {
                    stepDown(to: ladder[(idx + 1)...].first { fits($0, avail) } ?? ladder[ladder.count - 1])
                } else {
                    stepDown(to: ladder[idx + 1])
                }
            }
            if lossTrigger { badLossRun = 0 }
        } else if idx > 0 {
            let next = ladder[idx - 1]
            // A capped estimate hides the headroom: treat it as unknown, and let good loss decide.
            let saturated = s.bweCeiling.map { avail >= $0 * Self.saturatedShare } ?? false
            let good = s.inboundLossFraction < Self.lossUpMax
                && (saturated || (avail >= Double(need(next)) * Self.stepUpMargin
                                  && (next.tier == nil || avail >= Self.audioOnlyBelow)))
            if inStartup, holdOff == 0, !lossTrigger,
               let jump = ladder[..<idx].first(where: { l in
                   avail >= Double(need(l)) * Self.stepUpMargin && (l.tier == nil || avail >= Self.audioOnlyBelow)
               }) {
                // During the startup grace the estimate is ramping: go straight to the best tier it already supports.
                current = jump
                goodRun = 0
            } else if holdOff > 0 {
                holdOff -= 1
                goodRun = 0
            } else {
                goodRun = good ? goodRun + 1 : 0
            }
            if goodRun >= Self.goodSamplesToStepUp && samplesSinceStepUp == nil {
                current = next
                goodRun = 0
                samplesSinceStepUp = 0
            }
        } else {
            goodRun = 0
        }
        return output(avail: avail)
    }

    public var currentMode: DataMode { current.mode }
    public var currentTier: VideoTier? { current.tier }

    // MARK: - Private

    /// A step down for loss during the grace period after a step-up, or for a low estimate when it ends, means the
    /// step-up failed: hold off before retrying.
    private mutating func stepDown(to level: Level) {
        current = level
        guard samplesSinceStepUp != nil else { return }
        samplesSinceStepUp = nil
        failedStepUps += 1
        holdOff = Self.stepUpHoldOffSamples * min(1 << min(failedStepUps - 1, 30), Self.maxHoldOffFactor)
    }

    /// Best first: video tiers at the ceiling mode, then audio only from the ceiling mode down.
    private func levels() -> [Level] {
        var out: [Level] = []
        if videoWanted {
            for tier in VideoTier.allCases.reversed() where tier <= (VideoLadder.allowed(ceiling: ceiling) ?? .p180) {
                out.append(Level(mode: ceiling, tier: tier))
            }
        }
        for mode in DataMode.allCases.reversed() where mode <= ceiling { out.append(Level(mode: mode, tier: nil)) }
        return out
    }

    private func need(_ l: Level) -> Int {
        AudioProfile.for(l.mode).wireBudget + (l.tier.map { VideoLadder.spec($0).minBps } ?? 0)
    }

    private func fits(_ l: Level, _ avail: Double) -> Bool {
        // Stricter than the step-down trigger (need x 0.85 vs avail x 0.85) on purpose: a hold gap that stops flapping.
        if l.tier != nil && avail < Self.audioOnlyBelow { return false }
        return Double(need(l)) <= avail * Self.stepDownMargin
    }

    /// Keeps the current level where possible, but never above the ceiling or an unwanted video tier.
    private mutating func clamp() {
        let ladder = levels()
        let curTier = current.tier.map { $0.rawValue } ?? -1
        current = ladder.first { l in
            l.mode <= current.mode && (l.tier.map { $0.rawValue } ?? -1) <= curTier
        } ?? ladder[ladder.count - 1]
    }

    private mutating func output(avail: Double) -> AdaptorOutput {
        var bitrate: Int?
        var banner: CallBanner?
        if let tier = current.tier {
            peakTier = max(peakTier ?? tier, tier)
            let spec = VideoLadder.spec(tier)
            let budget = avail - Double(AudioProfile.for(current.mode).wireBudget)
            bitrate = Int(min(max(budget, Double(spec.minBps)), Double(spec.maxBps)))
            // "Video lowered" is relative to what this call has reached (its start tier at first), not to the ceiling:
            // starting modestly is not a weak network.
            if tier < min(peakTier ?? tier, VideoLadder.allowed(ceiling: ceiling) ?? tier) { banner = .videoLowered }
        } else if videoWanted {
            banner = .audioOnly
        }
        return AdaptorOutput(mode: current.mode, video: current.tier, videoBitrate: bitrate,
                             quality: current.mode < ceiling ? .weak : .good, banner: banner)
    }
}
