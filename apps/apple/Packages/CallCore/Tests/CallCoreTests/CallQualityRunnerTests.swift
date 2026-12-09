import Testing
import Foundation
import AppCore
@testable import CallCore

private let bob = Contact(id: "bob", displayName: "Bob", username: "bob")
private let server = ServerPolicy(defaultPreference: .auto, maximum: .high, defaultIPHiding: .nonContacts, requiresInvite: true, host: "h")
private let calleeFP = "sha-256 AB:CD:EF"
private func sdp(_ f: String) -> String { "v=0\r\na=fingerprint:\(f)\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n" }

@MainActor
private final class Rig {
    let signaling = FakeCallSignaling()
    let sealer = PlainCallSignalSealer()
    let media = FakeMediaSession()
    let clock = ManualClock()
    var records: [CallQualityRecord] = []
    var runner: CallRunner!

    init(network: NetworkType = .wifi, hangupRetry: HangupRetry = .standard) {
        media.offerSDP = sdp("sha-256 11:22")
        media.answerSDP = sdp("sha-256 33:44")
        let ctx = CallContext(server: server, settings: UserSettings(ipHiding: .nonContacts), network: network, isContact: true)
        runner = CallRunner(context: ctx, callID: "c1", contactID: "bob", signaling: signaling, sealer: sealer,
                            clock: clock, makeMedia: { [media] in media }, tickInterval: .milliseconds(5), statsEveryTicks: 2, hangupRetry: hangupRetry,
                            publish: { _ in }, record: { _, _, _, _ in },
                            onQuality: { [unowned self] in records.append($0) })
    }

    func sealed(_ p: CallSignalPayload) -> Data {
        let d = try! JSONEncoder().encode(p)
        sealer.setSender("bob/d1", of: d)
        return d
    }

    func connect() async {
        runner.handle(.start(contact: bob, video: false, callID: "c1"))
        await runner.settled()
        let offer = CallSignalPayload(kind: .offer, callID: "c1", sdp: sdp(calleeFP), dtlsFingerprint: calleeFP, ceiling: .high)
        await runner.ingest(.answered(callID: "c1", deviceID: "d1", payload: sealed(offer)))
        await runner.settled()
        media.emit(.iceState(.connected))
        try? await Task.sleep(for: .milliseconds(50))
    }
}

@MainActor @Suite struct CallQualityRunnerTests {
    @Test func aConnectedCallProducesOneRecordWhenItEnds() async {
        let r = Rig()
        await r.connect()
        #expect(r.runner.state?.phase == .active)
        #expect(r.records.isEmpty)
        r.clock.advance(42)
        r.runner.handle(.hangup)
        await r.runner.settled()
        #expect(r.records.count == 1)
        let rec = r.records[0]
        #expect(rec.outcome == .connected)
        #expect(rec.endReason == .hangup)
        #expect(rec.role == .caller)
        #expect(rec.network == .wifi)
        #expect(rec.dataMode == .high)
        #expect(rec.durationS >= 42)
        #expect(rec.setupMs != nil)
        #expect(!rec.video)
    }

    @Test func aRemoteHangupIsRecordedAsSuch() async {
        let r = Rig()
        await r.connect()
        await r.runner.ingest(.ended(callID: "c1", reason: "hangup"))
        #expect(r.records.count == 1)
        #expect(r.records[0].endReason == .remoteHangup)
    }

    @Test func aCancelledCallHasARecordWithNoSetupTime() async {
        let r = Rig(network: .mobile)
        r.runner.handle(.start(contact: bob, video: true, callID: "c1"))
        await r.runner.settled()
        r.runner.handle(.hangup)
        await r.runner.settled()
        #expect(r.records.count == 1)
        let rec = r.records[0]
        #expect(rec.outcome == .cancelled)
        #expect(rec.endReason == .hangup)
        #expect(rec.setupMs == nil)
        #expect(rec.durationS == 0)
        #expect(rec.video)
        #expect(rec.network == .cellular)
    }

    @Test func aDeclinedCallIsRecorded() async {
        let r = Rig()
        r.runner.handle(.start(contact: bob, video: false, callID: "c1"))
        await r.runner.settled()
        await r.runner.ingest(.ended(callID: "c1", reason: "declined"))
        #expect(r.records.count == 1)
        #expect(r.records[0].outcome == .declined)
        #expect(r.records[0].endReason == .remoteHangup)
    }

    @Test func aLocalFailureIsRecordedAsFailed() async {
        let r = Rig()
        r.runner.handle(.start(contact: bob, video: false, callID: "c1"))
        await r.runner.settled()
        r.runner.handle(.localFailure)
        await r.runner.settled()
        #expect(r.records.count == 1)
        #expect(r.records[0].outcome == .failed)
        #expect(r.records[0].endReason == .localError)
    }

    @Test func statsDuringTheCallFillTheRecord() async {
        let r = Rig()
        await r.connect()
        var s = MediaStats(roundTripTime: 0.08)
        s.pathLocal = "host"; s.pathRemote = "srflx"
        r.runner.handle(.stats(s))
        r.runner.handle(.hangup)
        await r.runner.settled()
        #expect(r.records.count == 1)
        #expect(r.records[0].rttMs == 80)
        #expect(r.records[0].pathLocal == .host)
        #expect(r.records[0].pathRemote == .srflx)
    }

    @Test func aHangupOverADeadSocketStillGivesExactlyOneRecord() async {
        let r = Rig(hangupRetry: HangupRetry(budget: .milliseconds(600), interval: .milliseconds(5), attemptLimit: .milliseconds(40)))
        await r.connect()
        r.signaling.socketDead = true
        r.runner.handle(.hangup)
        await r.runner.settled()
        #expect(r.records.count == 1)
        #expect(r.records[0].outcome == .connected)
        #expect(r.records[0].endReason == .hangup)
    }

    @Test func aHangupThatIsRetriedOrGivenUpGivesExactlyOneRecord() async {
        let retried = Rig(hangupRetry: HangupRetry(budget: .milliseconds(400), interval: .milliseconds(5)))
        await retried.connect()
        retried.signaling.failHangups(3)
        retried.runner.handle(.hangup)
        await retried.runner.settled()
        #expect(retried.signaling.hangupAttempts == 4)
        #expect(retried.records.count == 1)

        let gaveUp = Rig(hangupRetry: HangupRetry(budget: .milliseconds(60), interval: .milliseconds(5)))
        await gaveUp.connect()
        gaveUp.signaling.failHangups(1_000)
        gaveUp.runner.handle(.hangup)
        await gaveUp.runner.settled()
        #expect(gaveUp.records.count == 1)
    }

    @Test func shutdownDuringACallGivesExactlyOneRecord() async {
        let r = Rig()
        await r.connect()
        r.signaling.socketDead = true
        await r.runner.shutdown()
        #expect(r.records.count == 1)
    }
}
