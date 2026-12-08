import Foundation

public struct VideoSize: Sendable, Equatable, Hashable {
    public var width: Int, height: Int
    /// The highest frame rate the camera format supports; `Int.max` when unknown.
    public var maxFps: Int
    public init(width: Int, height: Int, maxFps: Int = .max) { self.width = width; self.height = height; self.maxFps = maxFps }
}

/// Chooses a camera format for a video tier.
public enum VideoFormatPicker {
    /// The exact size, else the smallest format at least as large as the tier in both dimensions
    /// (smallest area first), else the largest one available. `nil` when `sizes` is empty.
    public static func index(in sizes: [VideoSize], for tier: VideoTier) -> Int? {
        guard !sizes.isEmpty else { return nil }
        let l = VideoLadder.spec(tier)
        func area(_ s: VideoSize) -> Int { s.width * s.height }
        // Formats that cannot run at the tier's frame rate come last: a tier is not silently captured at a lower rate
        // while another format delivers it.
        let fast = sizes.indices.filter { sizes[$0].maxFps >= l.fps }
        let pool = fast.isEmpty ? Array(sizes.indices) : fast
        let larger = pool.filter { sizes[$0].width >= l.width && sizes[$0].height >= l.height }
        if let best = larger.min(by: { area(sizes[$0]) < area(sizes[$1]) }) { return best }
        return pool.max { area(sizes[$0]) < area(sizes[$1]) }
    }
}
