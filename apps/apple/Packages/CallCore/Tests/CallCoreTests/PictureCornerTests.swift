import Testing
@testable import CallCore

@Suite struct PictureCornerTests {
    @Test func snapsToTheNearestCorner() {
        #expect(PictureCorner.nearest(x: 10, y: 10, midX: 100, midY: 200) == .topLeading)
        #expect(PictureCorner.nearest(x: 190, y: 10, midX: 100, midY: 200) == .topTrailing)
        #expect(PictureCorner.nearest(x: 10, y: 390, midX: 100, midY: 200) == .bottomLeading)
        #expect(PictureCorner.nearest(x: 190, y: 390, midX: 100, midY: 200) == .bottomTrailing)
    }

    @Test func rightToLeftFlipsLeadingAndTrailing() {
        #expect(PictureCorner.nearest(x: 10, y: 10, midX: 100, midY: 200, rightToLeft: true) == .topTrailing)
        #expect(PictureCorner.nearest(x: 190, y: 390, midX: 100, midY: 200, rightToLeft: true) == .bottomLeading)
    }
}
