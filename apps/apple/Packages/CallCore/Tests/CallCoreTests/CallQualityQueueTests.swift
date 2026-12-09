import XCTest
@testable import CallCore

final class CallQualityQueueTests: XCTestCase {
    private func record(_ n: Int) -> CallQualityRecord {
        var r = CallQualityRecorder(role: .caller, startedAt: Date(timeIntervalSince1970: Double(1_800_000_000 + n)), video: false)
        r.noteContext(network: .wifi, mode: .high)
        return r.finish(reason: .missed, at: Date(timeIntervalSince1970: Double(1_800_000_030 + n)))!
    }

    func testKeepsAtMostTwentyNewest() {
        var q = CallQualityQueue()
        for i in 0..<25 { q.add(record(i)) }
        XCTAssertEqual(q.records.count, 20)
        XCTAssertEqual(q.records.first, record(5))
        XCTAssertEqual(q.records.last, record(24))
    }

    func testRoundTripsThroughItsFile() throws {
        var q = CallQualityQueue()
        q.add(record(1)); q.add(record(2))
        XCTAssertEqual(CallQualityQueue.decode(try q.encoded()), q)
        XCTAssertNil(CallQualityQueue.decode(Data("junk".utf8)))
    }

    func testRemoveFirst() {
        var q = CallQualityQueue()
        q.add(record(1)); q.add(record(2))
        q.removeFirst()
        XCTAssertEqual(q.records, [record(2)])
    }

    func testRejectionsThatRepeatingCannotFixDropTheRecord() {
        for s in [400, 403, 404, 413, 422] { XCTAssertTrue(CallQualityQueue.dropsRecord(status: s), "\(s)") }
        for s in [0, 401, 408, 429, 500, 502, 503] { XCTAssertFalse(CallQualityQueue.dropsRecord(status: s), "\(s)") }
    }

    func testBodyHasOnlyTheSpecFields() throws {
        let json = try JSONSerialization.jsonObject(with: record(1).body()) as! [String: Any]
        let allowed: Set<String> = ["startedAt", "role", "video", "outcome", "endReason", "setupMs", "durationS", "pathLocal",
            "pathRemote", "relayProto", "pathChanges", "iceDisconnects", "rttMs", "lossPct", "freezeCount", "freezeMs",
            "tierChanges", "captureRestarts", "topTier", "lowTier", "limit", "network", "dataMode"]
        XCTAssertTrue(Set(json.keys).isSubset(of: allowed))
        XCTAssertEqual(json["startedAt"] as? String, "2027-01-15T08:00:01Z")
        XCTAssertEqual(json["outcome"] as? String, "missed")
        XCTAssertNil(json["setupMs"])   // optional, absent when unknown
    }
}
