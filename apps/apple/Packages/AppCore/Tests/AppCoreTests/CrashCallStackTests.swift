import Foundation
import Testing
@testable import AppCore

@Suite struct CrashCallStackTests {
    static let tree = """
    {"callStackPerThread":true,"callStacks":[
      {"threadAttributed":false,"callStackRootFrames":[{"binaryName":"libsystem","offsetIntoBinaryTextSegment":1,"subFrames":[]}]},
      {"threadAttributed":true,"callStackRootFrames":[{"binaryName":"MyApp","offsetIntoBinaryTextSegment":255,"binaryUUID":"X","subFrames":[
        {"binaryName":"/private/var/containers/MyApp.app/Frameworks/Lib","offsetIntoBinaryTextSegment":16,"subFrames":[
          {"binaryName":"dyld","offsetIntoBinaryTextSegment":4096,"address":123,"subFrames":[
            {"binaryName":"start","offsetIntoBinaryTextSegment":1,"subFrames":[]}]}]}]}]}]}
    """

    @Test func readsTheAttributedThreadOldestFirst() {
        let frames = CrashCallStack.frames(from: Data(Self.tree.utf8), appBinary: "MyApp")
        #expect(frames.map(\.module) == ["start", "dyld", "Lib", "MyApp"])
        #expect(frames.map(\.function) == ["offset 0x1", "offset 0x1000", "offset 0x10", "offset 0xff"])
        #expect(frames.map(\.inApp) == [false, false, false, true])
        #expect(frames.allSatisfy { $0.filename.isEmpty && $0.line == nil })
    }

    @Test func keepsTheCrashSiteWhenThereAreTooManyFrames() {
        var inner = #"{"binaryName":"start","offsetIntoBinaryTextSegment":1,"subFrames":[]}"#
        for _ in 0..<100 { inner = #"{"binaryName":"Lib","offsetIntoBinaryTextSegment":2,"subFrames":["# + inner + "]}" }
        let json = #"{"callStacks":[{"threadAttributed":true,"callStackRootFrames":[{"binaryName":"MyApp","offsetIntoBinaryTextSegment":255,"subFrames":["# + inner + "]}]}]}"
        let frames = CrashCallStack.frames(from: Data(json.utf8), appBinary: "MyApp")
        #expect(frames.count == ReportEvent.maxFrames)
        #expect(frames.last?.module == "MyApp")
        #expect(frames.first?.module == "Lib")
    }

    @Test func notATreeGivesNoFrames() {
        #expect(CrashCallStack.frames(from: Data("nope".utf8), appBinary: "MyApp").isEmpty)
        #expect(CrashCallStack.frames(from: Data("{}".utf8), appBinary: "MyApp").isEmpty)
    }

    @Test func readsTheOSVersionNumber() {
        #expect(CrashCallStack.osVersion(from: "iPhone OS 17.4 (21E219)") == "17.4")
        #expect(CrashCallStack.osVersion(from: "macOS 26.0.1 (25A1)") == "26.0.1")
        #expect(CrashCallStack.osVersion(from: "unknown") == nil)
    }
}
