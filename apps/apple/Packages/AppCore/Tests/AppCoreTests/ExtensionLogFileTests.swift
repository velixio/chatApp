import Foundation
import Testing
@testable import AppCore

@Suite(.serialized) struct ExtensionLogFileTests {
    private func temp() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("extlog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private func line(_ n: Int) -> AppLogLine {
        AppLogLine(at: Date(timeIntervalSince1970: 1_800_000_000 + Double(n)), level: .info, cat: "app.messenger/push", msg: "m\(n)")
    }

    @Test func keepsTheNewest500() {
        var lines: [AppLogLine] = []
        for n in 0..<503 { lines = ExtensionLogFile.appending(line(n), to: lines) }
        #expect(lines.count == 500)
        #expect(lines.first?.msg == "m3")
        #expect(lines.last?.msg == "m502")
    }

    @Test func appendThenTakeKeepsTimesAndClears() throws {
        let file = ExtensionLogFile(container: try temp())
        file.append(line(1)); file.append(line(2))
        let taken = file.take()
        #expect(taken.map(\.msg) == ["m1", "m2"])
        #expect(taken.first?.at == Date(timeIntervalSince1970: 1_800_000_001))
        file.confirmTaken()
        #expect(file.take().isEmpty)
        file.append(line(3))
        #expect(file.take().map(\.msg) == ["m3"])
        file.confirmTaken()
    }

    @Test func clearForgetsWaitingAndTakenLines() throws {
        let file = ExtensionLogFile(container: try temp())
        file.append(line(1))
        _ = file.take()            // line 1 now waits in the side file
        file.append(line(2))
        file.clear()
        #expect(file.take().isEmpty)
        file.append(line(3))
        #expect(file.take().map(\.msg) == ["m3"])
    }

    @Test func unconfirmedLinesComeAgainAndNewOnesJoinThem() throws {
        let file = ExtensionLogFile(container: try temp())
        file.append(line(1))
        #expect(file.take().map(\.msg) == ["m1"])
        file.append(line(2))
        #expect(file.take().map(\.msg) == ["m1", "m2"])
        file.confirmTaken()
        #expect(file.take().isEmpty)
    }

    @Test func oneWriteHoldsManyLinesAndStaysCapped() throws {
        let file = ExtensionLogFile(container: try temp())
        file.append(contentsOf: (0..<600).map(line))
        let taken = file.take()
        #expect(taken.count == 500)
        #expect(taken.first?.msg == "m100")
    }

    @Test func concurrentWritersLoseNothing() throws {
        let file = ExtensionLogFile(container: try temp())
        DispatchQueue.concurrentPerform(iterations: 20) { n in file.append(line(n)) }
        #expect(Set(file.take().map(\.msg)).count == 20)
    }

    @Test func aDamagedFileGivesNothing() throws {
        let dir = try temp()
        try Data("not json".utf8).write(to: dir.appendingPathComponent(ExtensionLogFile.fileName))
        #expect(ExtensionLogFile(container: dir).take().isEmpty)
    }

    @Test func mirroredEventsLandInTheFileWithTheRightLevel() throws {
        let file = ExtensionLogFile(container: try temp())
        AppEvent.mirror(to: file)
        AppEvent.log(.push, "shown", .ok)
        AppEvent.log(.push, "extension_decrypt", .fail, .err(NSError(domain: "X", code: 3)))
        #expect(file.take().isEmpty)  // nothing is written until the flush
        AppEvent.flushMirror()
        AppEvent.mirror(to: nil)
        AppEvent.log(.push, "after", .ok)
        let lines = file.take()
        #expect(lines.map(\.msg) == ["push.shown ok", "push.extension_decrypt fail err=X.3"])
        #expect(lines.map(\.level) == [.info, .error])
        #expect(lines.first?.cat == "app.messenger/push")
    }
}
