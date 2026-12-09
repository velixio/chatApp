import AppCore

/// Why the video tier changed; logged as `tier p540->p720 reason=<...>`.
public enum TierChangeReason: String, Sendable, Equatable {
    case startup    // the startup jump on a measured estimate
    case estimate   // a step up on an estimate 1.3 x the next tier's minimum; a step down on a low estimate
    case healthy    // a step up on a healthy link with an estimate between the next tier's minimum and 1.3 x
    case limit      // a step down on a low estimate while the encoder reports a bandwidth limit
    case loss       // a step down on packet loss
    case cap        // a step up from an estimate that sat at our own cap, on a healthy link
}

public struct TierChange: Equatable, Sendable {
    public var from: VideoTier?, to: VideoTier?
    public var reason: TierChangeReason
    public init(from: VideoTier?, to: VideoTier?, reason: TierChangeReason) { self.from = from; self.to = to; self.reason = reason }
    public var logLine: String {
        "tier \(from.map { "\($0)" } ?? "off")->\(to.map { "\($0)" } ?? "off") reason=\(reason.rawValue)"
    }
}

public struct AdaptorOutput: Equatable, Sendable {
    /// Set when this sample changed the video tier.
    public var change: TierChange?
    public var mode: DataMode
    public var video: VideoTier?
    public var videoBitrate: Int?
    public var quality: CallQuality
    public var banner: CallBanner?
}

/// Picks the audio mode and video tier a network can sustain, from a `MediaStats` sample every 2 s.
/// Degrades video tier, then video off, then audio. Recovers one level after several good samples.
/// The session caps the estimate at the current level's ceiling (`MediaStats.bweCeiling`), so an estimate within 2% of
/// the cap was never measured: it is no room by itself, and only a healthy link (no encoder limit, video loss under 2%,
/// steady round-trip time, held 10 s; 20 s for p1080) steps up from it. The same healthy link allows a step up below the
/// 1.3 x margin when the estimate covers the next tier's minimum. The startup jump waits for 3 s of sent video and moves
/// one tier; every step up holds off the next for 10 s, and a step down within 20 s blocks that tier for 60 s
/// (`docs/superpowers/specs/2026-12-09-video-quality-steps.md`). For a grace period after a step-up a
/// low estimate alone does not step down (WebRTC ramps up gradually); loss still does. A step-up that fails (loss in
/// the grace period, or an estimate still low when it ends) starts a hold-off, doubling with each failure in a row.
public struct QualityAdaptor: Sendable {
    public static let stepDownMargin = 0.85
    public static let stepUpMargin = 1.3
    public static let lossDown = 0.10
    public static let lossUpMax = 0.02
    public static let goodSamplesToStepUp = 5
    public static let audioOnlyBelow = 60_000.0
    /// An estimate at or above this share of the session's ceiling (within 2%) is capped, not measured: it does not
    /// count as room, only a healthy link (rule 2) steps up from it.
    public static let saturatedShare = 0.98
    /// Health conditions (rules 2, 3, 5): the encoder reports no limit, video loss is under `lossUpMax`, and the
    /// round-trip time is within this factor of the call's median.
    public static let rttRiseFactor = 1.25
    /// Rule 1: video must have been sent this long before the startup jump; one tier at a time.
    public static let startupJumpAfterSeconds = 3.0
    /// Rule 2 and 3: healthy this long to step up from a capped estimate or below the 1.3 x margin.
    public static let healthySeconds = 10.0
    /// Rule 4: no step up this long after any step up (including the startup jump).
    public static let stepUpHoldSeconds = 10.0
    /// Rule 4: a step down this soon after a step up blocks the tier it left for `blockSeconds`.
    public static let quickStepDownSeconds = 20.0
    public static let blockSeconds = 60.0
    /// Safety net: when video loss or round-trip time was not reported for this long (a platform without those stats),
    /// the adaptor falls back to the estimate-only rule so the call is not stuck at its start tier.
    public static let blindSeconds = 30.0
    /// Rule 5: p720 to p1080 needs this long of the rule 2 conditions.
    public static let p1080HealthySeconds = 20.0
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
    private var videoSentRun = 0           // consecutive samples in which video bytes left
    private var healthyRun = 0             // consecutive samples with no limit, low loss and a steady round-trip time
    private var blindRun = 0               // consecutive samples without video loss or round-trip time
    private var rttSamples: [Double] = []  // the call's round-trip times, for the median
    private var stepUpHold = 0             // samples left in which no step up is allowed
    private var sinceStepUp: Int?          // samples since the last step up, and the tier it reached
    private var lastStepUpTier: VideoTier?
    private var blockedTiers: [VideoTier: Int] = [:]   // tier -> samples left before a step up to it is allowed again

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
        if turnedOn { startupSamples = 0; peakTier = nil; videoSentRun = 0; healthyRun = 0 }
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

        let before = current.tier
        var reason: TierChangeReason?
        func result(_ avail: Double) -> AdaptorOutput {
            var out = output(avail: avail)
            if current.tier != before { out.change = TierChange(from: before, to: current.tier, reason: reason ?? .estimate) }
            return out
        }
        tickCounters(s)

        badLossRun = s.inboundLossFraction > Self.lossDown ? badLossRun + 1 : 0
        let lossTrigger = badLossRun >= 2

        // No bandwidth estimate: hold. Only the loss rule applies, and goodRun is neither counted nor reset.
        guard let measured = s.availableOutgoingBitrate else {
            if lossTrigger {
                goodRun = 0
                badLossRun = 0
                if idx < ladder.count - 1 { reason = .loss; stepDown(to: ladder[idx + 1]) }
            }
            return result(lastAvail ?? .infinity)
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
                    reason = s.sendLimit == "bandwidth" ? .limit : .estimate
                    stepDown(to: ladder[(idx + 1)...].first { fits($0, avail) } ?? ladder[ladder.count - 1])
                } else {
                    reason = .loss
                    stepDown(to: ladder[idx + 1])
                }
            }
            if lossTrigger { badLossRun = 0 }
        } else if idx > 0 {
            let next = ladder[idx - 1]
            // An estimate at our own cap was never measured: it is no room. Only a healthy link steps up from it.
            let capped = s.bweCeiling.map { avail >= $0 * Self.saturatedShare } ?? false
            let tierOK = next.tier == nil || avail >= Self.audioOnlyBelow
            let lossOK = s.inboundLossFraction < Self.lossUpMax
            let blocked = next.tier.map { (blockedTiers[$0] ?? 0) > 0 } ?? false
            let estimateRoom = (estimateOnly ? true : !capped) && lossOK && tierOK
                && (capped && estimateOnly || avail >= Double(need(next)) * Self.stepUpMargin)
            // Rules 2 and 3: a healthy link needs the next tier's minimum, or just the capped estimate.
            let healthyRoom = lossOK && tierOK && (capped || avail >= Double(need(next)))
            let earned = estimateOnly || next.tier != .p1080 || healthyRun >= SamplePeriod.samples(Self.p1080HealthySeconds)
            if inStartup, holdOff == 0, stepUpHold == 0, !lossTrigger, !blocked, estimateRoom,
               videoSentRun >= SamplePeriod.samples(Self.startupJumpAfterSeconds) {
                // Rule 1: during the startup grace, after 3 s of sent video, one tier at a time.
                reason = .startup
                steppedUp(to: next)
            } else if holdOff > 0 {
                holdOff -= 1
                goodRun = 0
                healthyRun = 0   // the hold-off after a failed step up counts in full before the next try
            } else {
                goodRun = estimateRoom ? goodRun + 1 : 0
                let viaEstimate = goodRun >= Self.goodSamplesToStepUp
                let viaHealth = healthyRoom && healthyRun >= SamplePeriod.samples(Self.healthySeconds)
                if (viaEstimate || viaHealth) && earned && !blocked && stepUpHold == 0 && samplesSinceStepUp == nil {
                    reason = viaEstimate ? .estimate : (capped ? .cap : .healthy)
                    steppedUp(to: next)
                }
            }
        } else {
            goodRun = 0
        }
        return result(avail)
    }

    public var currentMode: DataMode { current.mode }
    public var currentTier: VideoTier? { current.tier }

    // MARK: - Private

    /// A step down for loss during the grace period after a step-up, or for a low estimate when it ends, means the
    /// step-up failed: hold off before retrying.
    private mutating func stepDown(to level: Level) {
        // Rule 4: a step down soon after a step up blocks the tier it left.
        if let n = sinceStepUp, n <= SamplePeriod.samples(Self.quickStepDownSeconds), let left = current.tier,
           left == lastStepUpTier {
            blockedTiers[left] = SamplePeriod.samples(Self.blockSeconds)
        }
        sinceStepUp = nil
        current = level
        guard samplesSinceStepUp != nil else { return }
        samplesSinceStepUp = nil
        failedStepUps += 1
        holdOff = Self.stepUpHoldOffSamples * min(1 << min(failedStepUps - 1, 30), Self.maxHoldOffFactor)
    }

    /// Per-sample bookkeeping that does not depend on the estimate: counters, the health run and the rule 4 timers.
    private mutating func tickCounters(_ s: MediaStats) {
        videoSentRun = s.videoSending == true ? videoSentRun + 1 : 0
        if let n = sinceStepUp { sinceStepUp = n + 1 }
        stepUpHold = max(0, stepUpHold - 1)
        for (tier, left) in blockedTiers { blockedTiers[tier] = left > 1 ? left - 1 : nil }
        if let rtt = s.roundTripTime { rttSamples.append(rtt); if rttSamples.count > 600 { rttSamples.removeFirst() } }
        blindRun = (s.videoLossFraction == nil || s.roundTripTime == nil) ? blindRun + 1 : 0
        healthyRun = isHealthy(s) ? healthyRun + 1 : 0
    }

    /// No encoder limit, video loss under 2%, round-trip time within 1.25 x the call's median. A value that is not
    /// reported counts as not met (see `estimateOnly` for the call that never gets them).
    private func isHealthy(_ s: MediaStats) -> Bool {
        guard s.sendLimit == "none", let loss = s.videoLossFraction, loss < Self.lossUpMax,
              let rtt = s.roundTripTime, !rttSamples.isEmpty else { return false }
        let sorted = rttSamples.sorted()
        let median = sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
        return rtt <= median * Self.rttRiseFactor
    }

    /// Safety net: with no video in the call, or when video loss or round-trip time was not reported for
    /// `blindSeconds`, the health rules (2, 3, 5) cannot be met. The adaptor then uses the estimate alone, as before:
    /// an estimate at the cap counts as room, with 5 good samples. Rule 4 (hold-offs, blocked tiers) still applies.
    private var estimateOnly: Bool { !videoWanted || blindRun >= SamplePeriod.samples(Self.blindSeconds) }

    /// Rule 4 bookkeeping for every step up, the startup jump included.
    private mutating func steppedUp(to level: Level) {
        current = level
        goodRun = 0
        healthyRun = 0
        samplesSinceStepUp = 0
        sinceStepUp = 0
        lastStepUpTier = level.tier
        stepUpHold = SamplePeriod.samples(Self.stepUpHoldSeconds)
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
