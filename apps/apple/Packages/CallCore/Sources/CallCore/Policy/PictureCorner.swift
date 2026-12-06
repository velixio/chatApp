/// The four places the small video picture can rest. The call screen snaps it to the nearest one on release.
public enum PictureCorner: Sendable, Equatable, CaseIterable {
    case topLeading, topTrailing, bottomLeading, bottomTrailing

    public var isTop: Bool { self == .topLeading || self == .topTrailing }
    public var isLeading: Bool { self == .topLeading || self == .bottomLeading }

    /// The corner nearest to a point, judged against the middle of the area the picture may rest in.
    /// `rightToLeft` flips leading and trailing.
    public static func nearest(x: Double, y: Double, midX: Double, midY: Double, rightToLeft: Bool = false) -> PictureCorner {
        let left = x < midX
        let leading = left != rightToLeft
        let top = y < midY
        switch (top, leading) {
        case (true, true): return .topLeading
        case (true, false): return .topTrailing
        case (false, true): return .bottomLeading
        case (false, false): return .bottomTrailing
        }
    }
}
