import Foundation
import Testing
@testable import AppCore

@Suite struct CrashLogLineTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func tree(_ frames: [(String, String, UInt64)]) -> Data {
        // MetricKit: the root frame is the crashing one, sub frames are its callers.
        func node(_ i: Int) -> [String: Any] {
            var n: [String: Any] = ["binaryName": frames[i].0, "binaryUUID": frames[i].1,
                                    "offsetIntoBinaryTextSegment": frames[i].2]
            if i + 1 < frames.count { n["subFrames"] = [node(i + 1)] }
            return n
        }
        let root: [String: Any] = ["callStacks": [["threadAttributed": true, "callStackRootFrames": [node(0)]]]]
        return try! JSONSerialization.data(withJSONObject: root)
    }

    private func input(kind: CrashLogInput.Kind = .crash, frames: Data? = nil) -> CrashLogInput {
        CrashLogInput(kind: kind, at: t0, appVersion: "0.4.12", appBuild: "412", osVersion: "iPhone OS 27.0 (24A1)",
                      exceptionType: 6, signal: 5, terminationReason: nil, exceptionReason: nil,
                      callStackJSON: frames ?? tree([("libswiftCore.dylib", "U1", 0x10), ("App", "U2", 0x43e7e4), ("UIKit", "U3", 0x99)]),
                      appBinary: "App")
    }

    @Test func signatureUsesTopAppFrame() {
        let line = CrashLogLine.make(input())
        #expect(line.level == .crash)
        #expect(line.cat == "app.crash")
        #expect(line.at == t0)
        #expect(line.msg.hasPrefix("EXC_BREAKPOINT SIGTRAP · App+0x43e7e4\n"))
    }

    @Test func signatureFallsBackToFirstFrame() {
        let line = CrashLogLine.make(input(frames: tree([("libsystem.dylib", "U1", 0x20)])))
        #expect(line.msg.hasPrefix("EXC_BREAKPOINT SIGTRAP · libsystem.dylib+0x20\n"))
    }

    @Test func noFramesSignature() {
        let line = CrashLogLine.make(input(frames: Data("{}".utf8)))
        #expect(line.msg.hasPrefix("EXC_BREAKPOINT SIGTRAP · no frames\n"))
    }

    @Test func bodyHasMetadataAndFrames() {
        let lines = CrashLogLine.make(input()).msg.split(separator: "\n").map(String.init)
        #expect(lines.contains("app 0.4.12 (412)"))
        #expect(lines.contains("os iPhone OS 27.0 (24A1)"))
        #expect(lines.contains("libswiftCore.dylib U1 +0x10"))
        #expect(lines.contains("App U2 +0x43e7e4"))
    }

    @Test func terminationAndObjcReason() {
        var i = input()
        i.terminationReason = "Namespace SIGNAL, Code 5"
        i.exceptionReason = "NSInvalidArgumentException: boom"
        let msg = CrashLogLine.make(i).msg
        #expect(msg.contains("termination Namespace SIGNAL, Code 5"))
        #expect(msg.contains("objc NSInvalidArgumentException: boom"))
    }

    @Test func hangIsFault() {
        var i = input(kind: .hang)
        i.exceptionType = nil; i.signal = nil
        let line = CrashLogLine.make(i)
        #expect(line.level == .fault)
        #expect(line.msg.hasPrefix("hang · App+0x43e7e4\n"))
    }

    @Test func unknownCodesShowNumbers() {
        var i = input()
        i.exceptionType = 99; i.signal = 77
        #expect(CrashLogLine.make(i).msg.hasPrefix("EXC_99 SIG77 · "))
    }

    @Test func framesAndLengthAreCapped() {
        let many = (0..<200).map { ("Bin\($0)", String(repeating: "U", count: 36), UInt64($0)) }
        let line = CrashLogLine.make(input(frames: tree(many)))
        let frameLines = line.msg.split(separator: "\n").filter { $0.hasPrefix("Bin") }
        #expect(frameLines.count == CrashLogLine.maxFrames)
        #expect(line.msg.count <= CrashLogLine.maxLength)
    }

    @Test func crashMessageKeepsUpTo30000() {
        let long = AppLogLine(at: t0, level: .crash, cat: "app.crash", msg: String(repeating: "x", count: 25_000))
        #expect(long.msg.count == 25_000)
        let other = AppLogLine(at: t0, level: .error, cat: "c", msg: String(repeating: "x", count: 25_000))
        #expect(other.msg.count == 2000)
    }

    @Test func crashLevelCodes() throws {
        #expect(AppLogLevel.crash.rawValue == "crash")
        #expect(AppLogLevel.crash.isErrorOrWorse)
    }
}
