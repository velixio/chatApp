import XCTest
import AppCore
@testable import CallCore

final class CallQualityRecorderTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }

    private func make(_ role: CallQualityRecord.Role = .caller, video: Bool = false) -> CallQualityRecorder {
        var r = CallQualityRecorder(role: role, startedAt: t0, video: video)
        r.noteContext(network: .wifi, mode: .high)
        return r
    }

    private func stats(rtt: Double? = nil, loss: Double = 0, received: Int64 = 0, local: String? = nil, remote: String? = nil,
                       relay: String? = nil, freezes: Int? = nil, freezeSecs: Double? = nil, limit: String? = nil) -> MediaStats {
        var s = MediaStats(roundTripTime: rtt, inboundLossFraction: loss, packetsReceived: received, audioPacketsReceived: received)
        s.pathLocal = local; s.pathRemote = remote; s.relayProto = relay
        s.videoFreezeCount = freezes; s.videoFreezeSeconds = freezeSecs; s.sendLimit = limit
        return s
    }

    private func connected(_ r: inout CallQualityRecorder, after s: Double = 3) {
        r.noteState(phase: .active, video: false, at: at(s))
    }

    // MARK: Outcomes

    func testConnectedCallerCallWithHangup() {
        var r = make()
        r.noteLocalEnd()
        connected(&r, after: 2.4)
        let rec = r.finish(reason: .hungUp, at: at(62.4))!
        XCTAssertEqual(rec.outcome, .connected)
        XCTAssertEqual(rec.endReason, .hangup)
        XCTAssertEqual(rec.setupMs, 2400)
        XCTAssertEqual(rec.durationS, 60)
        XCTAssertEqual(rec.role, .caller)
        XCTAssertEqual(rec.startedAt, t0)
        XCTAssertEqual(rec.network, .wifi)
        XCTAssertEqual(rec.dataMode, .high)
    }

    func testRemoteHangup() {
        var r = make()
        connected(&r)
        r.noteRemoteEnd(reason: "hangup")
        XCTAssertEqual(r.finish(reason: .hungUp, at: at(10))!.endReason, .remoteHangup)
    }

    func testCalleeSetupCountsFromAnswer() {
        var r = make(.callee)
        r.noteAnswered(at: at(8))
        connected(&r, after: 9.5)
        let rec = r.finish(reason: .hungUp, at: at(20))!
        XCTAssertEqual(rec.setupMs, 1500)
        XCTAssertEqual(rec.durationS, 10)
    }

    func testNeverConnectedOutcomes() {
        var missed = make()
        XCTAssertEqual(missed.finish(reason: .missed, at: at(45))!.outcome, .missed)

        var m2 = make()
        let rec = m2.finish(reason: .missed, at: at(45))!
        XCTAssertEqual(rec.endReason, .timeout)
        XCTAssertNil(rec.setupMs)
        XCTAssertEqual(rec.durationS, 0)

        var declined = make()
        declined.noteRemoteEnd(reason: "declined")
        let d = declined.finish(reason: .declined, at: at(5))!
        XCTAssertEqual(d.outcome, .declined)
        XCTAssertEqual(d.endReason, .remoteHangup)

        var localDecline = make(.callee)
        localDecline.noteLocalEnd()
        let ld = localDecline.finish(reason: .declined, at: at(5))!
        XCTAssertEqual(ld.outcome, .declined)
        XCTAssertEqual(ld.endReason, .hangup)

        var cancelled = make()
        cancelled.noteLocalEnd()
        let c = cancelled.finish(reason: .hungUp, at: at(4))!
        XCTAssertEqual(c.outcome, .cancelled)
        XCTAssertEqual(c.endReason, .hangup)
    }

    func testFailedReasons() {
        var ice = make()
        ice.noteIce(.checking); ice.noteIce(.failed)
        let a = ice.finish(reason: .failed, at: at(12))!
        XCTAssertEqual(a.outcome, .failed)
        XCTAssertEqual(a.endReason, .iceFailed)

        var local = make()
        local.noteLocalFailure()
        XCTAssertEqual(local.finish(reason: .failed, at: at(2))!.endReason, .localError)

        var slow = make()
        XCTAssertEqual(slow.finish(reason: .failed, at: at(30))!.endReason, .timeout)

        var other = make()
        XCTAssertEqual(other.finish(reason: .failed, at: at(3))!.endReason, .other)

        var lost = make()
        connected(&lost)
        let l = lost.finish(reason: .connectionLost, at: at(100))!
        XCTAssertEqual(l.outcome, .connected)
        XCTAssertEqual(l.endReason, .iceFailed)
    }

    func testAnsweredElsewhereMakesNoRecord() {
        var r = make(.callee)
        XCTAssertNil(r.finish(reason: .answeredElsewhere, at: at(3)))
    }

    func testBusyRecord() {
        let rec = CallQualityRecorder.busy(startedAt: t0, video: true, network: .mobile, mode: .ultraLow)
        XCTAssertEqual(rec.outcome, .busy)
        XCTAssertEqual(rec.role, .callee)
        XCTAssertEqual(rec.endReason, .other)
        XCTAssertEqual(rec.durationS, 0)
        XCTAssertTrue(rec.video)
        XCTAssertEqual(rec.network, .cellular)
        XCTAssertEqual(rec.dataMode, .dataSaver)
    }

    func testFinishesOnlyOnce() {
        var r = make()
        XCTAssertNotNil(r.finish(reason: .missed, at: at(1)))
        XCTAssertNil(r.finish(reason: .missed, at: at(2)))
    }

    // MARK: Context

    func testWiredEthernetIsRecordedAsWiredOnlyWhenOnline() {
        var w = CallQualityRecorder(role: .caller, startedAt: t0, video: false)
        w.noteContext(network: .wifi, mode: .high, wired: true)
        XCTAssertEqual(w.finish(reason: .missed, at: at(1))!.network, .wired)
        var m = CallQualityRecorder(role: .caller, startedAt: t0, video: false)
        m.noteContext(network: .mobile, mode: .high, wired: true)
        XCTAssertEqual(m.finish(reason: .missed, at: at(1))!.network, .cellular)
    }

    func testNetworkAndModeMapping() {
        var r = CallQualityRecorder(role: .caller, startedAt: t0, video: false)
        r.noteContext(network: .mobile, mode: .ultraLow)
        r.noteContext(network: .wifi, mode: .high)   // only the first counts: "at call start"
        let rec = r.finish(reason: .missed, at: at(1))!
        XCTAssertEqual(rec.network, .cellular)
        XCTAssertEqual(rec.dataMode, .dataSaver)

        var o = CallQualityRecorder(role: .caller, startedAt: t0, video: false)
        o.noteContext(network: .offline, mode: .balanced)
        let rec2 = o.finish(reason: .missed, at: at(1))!
        XCTAssertEqual(rec2.network, .other)
        XCTAssertEqual(rec2.dataMode, .balanced)
    }

    func testVideoAtAnyTime() {
        var r = make(video: false)
        r.noteState(phase: .active, video: true, at: at(3))
        XCTAssertTrue(r.finish(reason: .hungUp, at: at(9))!.video)
        var s = make(video: false)
        s.noteVideo(tier: .p360, ceiling: .high)
        XCTAssertTrue(s.finish(reason: .missed, at: at(9))!.video)
        var n = make(video: false)
        XCTAssertFalse(n.finish(reason: .missed, at: at(9))!.video)
    }

    // MARK: Stats

    func testMedianRttAndHighestTenSecondLoss() {
        var r = make()
        connected(&r, after: 0)
        // 2 s samples; 100 packets each. Window 1 (0-10 s): 1 lossy sample at 50 % ; window 2 (10-20 s) all clean.
        var received: Int64 = 0
        let rtts: [Double] = [0.040, 0.050, 0.060, 0.500, 0.045, 0.055, 0.050, 0.050, 0.050, 0.050]
        for i in 1...10 {
            received += 100
            r.noteStats(stats(rtt: rtts[i - 1], loss: i == 2 ? 0.5 : 0, received: received), at: at(Double(i) * 2))
        }
        let rec = r.finish(reason: .hungUp, at: at(20))!
        XCTAssertEqual(rec.rttMs, 50)
        // First window: samples at 2,4,6,8,10 s -> the 10 s sample closes it. lost 200 (100/(1-.5)*.5=100) of 600 expected.
        XCTAssertEqual(rec.lossPct!, 100.0 / 600.0 * 100, accuracy: 0.01)
    }

    func testShortCallHasNoLossOrRtt() {
        var r = make()
        connected(&r, after: 0)
        r.noteStats(stats(loss: 0.5, received: 10), at: at(2))
        let rec = r.finish(reason: .hungUp, at: at(3))!
        XCTAssertNil(rec.rttMs)
        XCTAssertNil(rec.lossPct)
    }

    func testNoAudioPacketsMeansNoLossEvenWithVideoPackets() {
        var r = make()
        connected(&r, after: 0)
        for i in 1...8 {
            var s = stats(loss: 0, received: 0)
            s.packetsReceived = Int64(i * 100)   // video only: the transport counts packets, audio has none
            r.noteStats(s, at: at(Double(i) * 2))
        }
        XCTAssertNil(r.finish(reason: .hungUp, at: at(17))!.lossPct)
    }

    func testLossIsCappedAt100() {
        var r = make()
        connected(&r, after: 0)
        r.noteStats(stats(loss: 1.0, received: 10), at: at(0))
        r.noteStats(stats(loss: 1.0, received: 20), at: at(10))
        let rec = r.finish(reason: .hungUp, at: at(10))!
        XCTAssertLessThanOrEqual(rec.lossPct ?? 0, 100)
    }

    func testStatsBeforeConnectedAreIgnored() {
        var r = make()
        r.noteStats(stats(rtt: 0.9, local: "relay", remote: "relay", relay: "tls"), at: at(1))
        let rec = r.finish(reason: .failed, at: at(5))!
        XCTAssertNil(rec.rttMs)
        XCTAssertNil(rec.pathLocal)
    }

    func testPathIsTheLastSelectedAndChangesAreCountedAfterTheFirst() {
        var r = make()
        connected(&r, after: 0)
        r.noteStats(stats(local: "host", remote: "host"), at: at(2))
        r.noteStats(stats(local: "host", remote: "host"), at: at(4))
        r.noteStats(stats(local: "srflx", remote: "host"), at: at(6))
        r.noteStats(stats(local: "relay", remote: "srflx", relay: "tls"), at: at(8))
        let rec = r.finish(reason: .hungUp, at: at(9))!
        XCTAssertEqual(rec.pathLocal, .relay)
        XCTAssertEqual(rec.pathRemote, .srflx)
        XCTAssertEqual(rec.relayProto, .tls)
        XCTAssertEqual(rec.pathChanges, 2)
    }

    func testRelayProtoOnlyWithRelayAndUnknownTypesAreDropped() {
        var r = make()
        connected(&r, after: 0)
        r.noteStats(stats(local: "host", remote: "unknown", relay: "udp"), at: at(2))
        var rec = r.finish(reason: .hungUp, at: at(3))!
        XCTAssertNil(rec.pathLocal)
        XCTAssertNil(rec.pathRemote)
        XCTAssertNil(rec.relayProto)

        var h = make()
        connected(&h, after: 0)
        h.noteStats(stats(local: "host", remote: "host", relay: "udp"), at: at(2))
        rec = h.finish(reason: .hungUp, at: at(3))!
        XCTAssertEqual(rec.pathLocal, .host)
        XCTAssertNil(rec.relayProto)

        var u = make()
        connected(&u, after: 0)
        u.noteStats(stats(local: "relay", remote: "host", relay: "unknown"), at: at(2))
        XCTAssertNil(u.finish(reason: .hungUp, at: at(3))!.relayProto)
    }

    func testIceDisconnectsCountLeavingConnected() {
        var r = make()
        r.noteIce(.checking)
        r.noteIce(.connected)
        r.noteIce(.disconnected)
        r.noteIce(.connected)
        r.noteIce(.completed)
        r.noteIce(.disconnected)
        r.noteIce(.failed)   // disconnected -> failed is the same outage
        XCTAssertEqual(r.finish(reason: .failed, at: at(9))!.iceDisconnects, 2)
        var c = make()
        c.noteIce(.checking); c.noteIce(.failed)   // never connected: not a disconnect
        XCTAssertEqual(c.finish(reason: .failed, at: at(9))!.iceDisconnects, 0)
    }

    func testFreezesSumAcrossCounterResets() {
        var r = make(video: true)
        connected(&r, after: 0)
        r.noteStats(stats(freezes: 1, freezeSecs: 0.5), at: at(2))
        r.noteStats(stats(freezes: 3, freezeSecs: 2.25), at: at(4))
        r.noteStats(stats(freezes: 1, freezeSecs: 0.25), at: at(6))   // new connection after a restart
        let rec = r.finish(reason: .hungUp, at: at(8))!
        XCTAssertEqual(rec.freezeCount, 4)
        XCTAssertEqual(rec.freezeMs, 2500)
    }

    func testMostCommonLimitOnlyForVideoCalls() {
        var r = make(video: true)
        connected(&r, after: 0)
        for (i, l) in ["none", "bandwidth", "bandwidth", "cpu", "other"].enumerated() {
            r.noteStats(stats(limit: l), at: at(Double(i + 1) * 2))
        }
        XCTAssertEqual(r.finish(reason: .hungUp, at: at(12))!.limit, .bandwidth)

        var a = make(video: false)
        connected(&a, after: 0)
        a.noteStats(stats(limit: "none"), at: at(2))
        XCTAssertNil(a.finish(reason: .hungUp, at: at(3))!.limit)
    }

    // MARK: Video quality

    func testTiersAndCaptureRestarts() {
        var r = make(video: true)
        r.noteVideo(tier: .p360, ceiling: .high)       // starts the camera: the first start, not a restart
        r.noteVideo(tier: .p540, ceiling: .high)
        r.noteVideo(tier: .p180, ceiling: .high)
        r.noteVideo(tier: .p180, ceiling: .high)       // same tier: nothing
        r.noteVideo(tier: .p720, ceiling: .high)
        r.noteVideo(tier: .p720, ceiling: .balanced)   // clamped to p360; the ceiling needs another camera format: restart
        r.noteVideo(tier: nil, ceiling: .balanced)     // video off
        r.noteVideo(tier: .p360, ceiling: .balanced)   // on again: the camera starts again
        let rec = r.finish(reason: .hungUp, at: at(9))!
        XCTAssertEqual(rec.tierChanges, 4)
        XCTAssertEqual(rec.captureRestarts, 2)
        XCTAssertEqual(rec.topTier, .p720)
        XCTAssertEqual(rec.lowTier, .p180)
    }

    func testTierWithoutARecordedNameMapsToTheNearestLowerOne() {
        var r = make(video: true)
        r.noteVideo(tier: .p270, ceiling: .high)
        let rec = r.finish(reason: .hungUp, at: at(9))!
        XCTAssertEqual(rec.topTier, .p180)
        XCTAssertEqual(rec.lowTier, .p180)
    }

    func testAudioCallHasNoTiers() {
        var r = make()
        let rec = r.finish(reason: .missed, at: at(9))!
        XCTAssertNil(rec.topTier)
        XCTAssertNil(rec.lowTier)
        XCTAssertEqual(rec.tierChanges, 0)
        XCTAssertEqual(rec.captureRestarts, 0)
    }
}
