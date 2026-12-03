import XCTest
@testable import AppCore

final class DebugCountersTests: XCTestCase {
    func testSummaryKeepsTheGivenOrderAndShowsZero() {
        let counters = DebugCounters(names: ["listBody", "loadOlder"])
        counters.add("loadOlder")
        counters.add("listBody", 3)
        counters.add("extra")
        XCTAssertEqual(counters.summary, "listBody=3 loadOlder=1 extra=1")
        XCTAssertEqual(counters.value("listBody"), 3)
        XCTAssertEqual(counters.value("never"), 0)
    }

    func testParseReadsASummaryBack() {
        let counters = DebugCounters(names: ["a", "b"])
        counters.add("a", 12)
        XCTAssertEqual(DebugCounters.parse(counters.summary), ["a": 12, "b": 0])
        XCTAssertEqual(DebugCounters.parse("a=1 nonsense b=x c=7"), ["a": 1, "c": 7])
        XCTAssertEqual(DebugCounters.parse(""), [:])
    }

    func testResetKeepsTheNames() {
        let counters = DebugCounters(names: ["a"])
        counters.add("a")
        counters.trace("offset", 1, 2)
        counters.reset()
        XCTAssertEqual(counters.summary, "a=0")
        XCTAssertEqual(counters.entries("offset"), [])
    }

    func testTraceKeepsOnlyTheLastEntries() {
        let counters = DebugCounters(traceCapacity: 3)
        for n in 1...5 { counters.trace("offset", Double(n)) }
        XCTAssertEqual(counters.entries("offset").map(\.a), [3, 4, 5])
    }

    func testAChannelCanKeepMoreEntries() {
        let counters = DebugCounters(traceCapacity: 2, channelCapacities: ["rows": 5])
        for n in 1...8 { counters.trace("rows", Double(n)); counters.trace("other", Double(n)) }
        XCTAssertEqual(counters.entries("rows").map(\.a), [4, 5, 6, 7, 8])
        XCTAssertEqual(counters.entries("other").map(\.a), [7, 8])
    }

    func testReportListsTheTracesAfterTheSummary() {
        let counters = DebugCounters(names: ["a"])
        counters.add("a")
        counters.trace("size", label: "fam-6", 344, .nan, 344, 251.26)
        counters.trace("offset", -12.04, 1150)
        counters.trace("offset", -0.04, -0.26, .infinity, -.infinity)
        XCTAssertEqual(counters.report, """
        a=1
        size: fam-6 344.0 nil 344.0 251.3
        offset: -12.0 1150.0 0.0 0.0
        offset: 0.0 -0.3 inf -inf
        """)
    }

    func testEveryChangeMovesTheChangeCount() {
        let counters = DebugCounters()
        let start = counters.changeCount
        counters.add("a")
        counters.trace("t", 1)
        XCTAssertEqual(counters.changeCount, start + 2)
    }

    func testCountsFromManyThreadsAreNotLost() {
        let counters = DebugCounters()
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            for _ in 0..<500 { counters.add("n") }
        }
        XCTAssertEqual(counters.value("n"), 4000)
    }

    func testHeartbeatWritesTheReportWhenSomethingChanged() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("debug-heartbeat-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: file) }
        let counters = DebugCounters(names: ["a"])
        counters.add("a", 2)
        let told = expectation(description: "the summary is passed on")
        told.assertForOverFulfill = false
        let heartbeat = DebugHeartbeat(counters: counters, file: file, interval: 0.02) { summary in
            if summary == "a=2" { told.fulfill() }
        }
        wait(for: [told], timeout: 10)
        heartbeat.stop()
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("write 1, "), text)
        XCTAssertTrue(text.contains("\na=2\n"), text)
    }
}
