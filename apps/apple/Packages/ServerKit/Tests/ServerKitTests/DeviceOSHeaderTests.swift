import Testing
@testable import ServerKit

@Suite struct DeviceOSHeaderTests {
    @Test func formats() {
        #expect(DeviceOSHeader.value(osName: "iOS", major: 27, minor: 1, patch: 0, model: "iPhone15,2") == "iOS 27.1; iPhone15,2")
        #expect(DeviceOSHeader.value(osName: "macOS", major: 27, minor: 0, patch: 2, model: "Mac15,6") == "macOS 27.0.2; Mac15,6")
    }

    @Test func rejectsJunk() {
        #expect(DeviceOSHeader.value(osName: "iOS", major: 27, minor: 1, patch: 0, model: "") == nil)
        #expect(DeviceOSHeader.value(osName: "iOS", major: 27, minor: 1, patch: 0, model: "a;b") == nil)
        #expect(DeviceOSHeader.value(osName: "iOS", major: 27, minor: 1, patch: 0, model: "é") == nil)
        #expect(DeviceOSHeader.value(osName: "iOS", major: 27, minor: 1, patch: 0, model: String(repeating: "a", count: 65)) == nil)
    }
}
