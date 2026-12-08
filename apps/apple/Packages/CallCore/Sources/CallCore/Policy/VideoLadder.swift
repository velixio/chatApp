import AppCore

public enum VideoLadder {
    public struct Spec: Sendable, Equatable {
        public let width: Int, height: Int, fps: Int, minBps: Int, maxBps: Int
    }

    public static func spec(_ tier: VideoTier) -> Spec {
        switch tier {
        case .p1080: Spec(width: 1920, height: 1080, fps: 30, minBps: 2_500_000, maxBps: 4_500_000)
        case .p720: Spec(width: 1280, height: 720, fps: 30, minBps: 1_200_000, maxBps: 2_500_000)
        case .p540: Spec(width: 960, height: 540, fps: 30, minBps: 700_000, maxBps: 1_200_000)
        case .p360: Spec(width: 640, height: 360, fps: 20, minBps: 250_000, maxBps: 600_000)
        case .p270: Spec(width: 480, height: 270, fps: 15, minBps: 140_000, maxBps: 200_000)
        case .p180: Spec(width: 320, height: 180, fps: 15, minBps: 40_000, maxBps: 100_000)
        }
    }

    /// The highest tier the ceiling allows. `p180` is used at `ultraLow` and `dataSaver`, only if the user turned video on.
    public static func allowed(ceiling: DataMode) -> VideoTier? {
        switch ceiling {
        case .high: .p1080
        case .balanced: .p360
        case .dataSaver, .ultraLow: .p180
        }
    }

    public static func startsOff(ceiling: DataMode, network: NetworkType, settings: CallSettings) -> Bool {
        ceiling <= .dataSaver || (network != .wifi && settings.videoOffOnMobile)
    }

    /// Highest tier (at most `maxTier`) whose minimum fits `budget`, with the sender capped at `min(budget, max)`.
    public static func pick(budget: Double, maxTier: VideoTier?) -> (tier: VideoTier, maxBitrate: Int)? {
        guard let maxTier else { return nil }
        for tier in VideoTier.allCases.reversed() where tier <= maxTier {
            let s = spec(tier)
            if Double(s.minBps) <= budget { return (tier, Int(min(budget, Double(s.maxBps)))) }
        }
        return nil
    }
}
