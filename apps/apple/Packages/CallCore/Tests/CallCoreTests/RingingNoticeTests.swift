import Testing
import Foundation
import AppCore
@testable import CallCore

private let bob = Contact(id: "bob", displayName: "Bob", username: "bob")
private let server = ServerPolicy(defaultPreference: .auto, maximum: .high, defaultIPHiding: .nonContacts, requiresInvite: true, host: "h")
private func newMachine(_ clock: ManualClock = ManualClock()) -> CallSessionMachine {
    var s = UserSettings(ipHiding: .nonContacts)
    s.call.callDataMode = .auto
    return CallSessionMachine(context: CallContext(server: server, settings: s, network: .mobile, isContact: true), clock: clock)
}
private func started() -> CallSessionMachine {
    var m = newMachine()
    _ = m.handle(.start(contact: bob, video: false, callID: "c1"))
    return m
}
private func ringing(_ id: String = "c1") -> CallInput { .server(.ringing(callID: id)) }

@Suite struct RingingNoticeCallerTests {
    @Test func startsOnCallingThenRingingThenConnecting() {
        var m = started()
        #expect(m.state?.phase == .ringing && m.state?.peerRinging == false)
        let fx = m.handle(ringing())
        #expect(m.state?.phase == .ringing && m.state?.peerRinging == true)
        #expect(fx.contains { if case .publish = $0 { true } else { false } })
        _ = m.handle(.server(.answered(callID: "c1", deviceID: "d1", payload: Data())))
        let fp = "sha-256 AB:CD:EF"
        let sdp = "v=0\r\na=fingerprint:\(fp)\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n"
        _ = m.handle(.remote(CallSignalPayload(kind: .offer, callID: "c1", sdp: sdp, dtlsFingerprint: fp), fromDeviceID: "d1"))
        #expect(m.state?.phase == .connecting)
    }

    @Test func noticeForAnotherCallChangesNothing() {
        var m = started()
        #expect(m.handle(ringing("other")).isEmpty)
        #expect(m.state?.peerRinging == false)
    }

    @Test func repeatedNoticeIsIgnored() {
        var m = started()
        _ = m.handle(ringing())
        #expect(m.handle(ringing()).isEmpty)
    }

    @Test func lateNoticeAfterAnswerChangesNothing() {
        var m = started()
        _ = m.handle(.server(.answered(callID: "c1", deviceID: "d1", payload: Data())))
        let before = m.state
        #expect(m.handle(ringing()).isEmpty)
        #expect(m.state == before && m.state?.peerRinging == false)
    }

    @Test func noticeAfterEndChangesNothing() {
        var m = started()
        _ = m.handle(.server(.ended(callID: "c1", reason: "declined")))
        let before = m.state
        #expect(m.handle(ringing()).isEmpty)
        #expect(m.state == before)
    }

    @Test func noNoticeStaysCallingUntilTheExistingNoAnswerEnd() {
        let clock = ManualClock()
        var m = newMachine(clock)
        _ = m.handle(.start(contact: bob, video: false, callID: "c1"))
        _ = m.handle(.tick)
        #expect(m.state?.phase == .ringing && m.state?.peerRinging == false)
        clock.advance(CallSessionMachine.ringDeadline + 1)
        _ = m.handle(.tick)
        #expect(m.state?.peerRinging == false)
        #expect(m.state?.phase == .ended(.missed))
    }

    @Test func noticeOnAnIncomingCallChangesNothing() {
        var m = newMachine()
        _ = m.handle(.incoming(callID: "c1", contact: bob, fromDeviceID: "d", ring: CallSignalPayload(kind: .ring, callID: "c1", video: false)))
        #expect(m.handle(ringing()).isEmpty)
    }

    @Test func wireMapping() {
        #expect(FrameMapping.event(.ringing(callID: "c1")) == .ringing(callID: "c1"))
        let f = FrameMapping.frame("call.ringing", callID: "c1")
        #expect(f.type == "call.ringing" && f.data == ["callID": .string("c1")])
    }
}

private struct Conn: CallConnection {
    let connectedAfter: Int   // polls before it reports connected
    let counter = Counter()
    final class Counter: @unchecked Sendable { var polls = 0; var connects = 0 }
    var isConnected: Bool { get async { counter.polls += 1; return counter.polls > connectedAfter } }
    func connect() async { counter.connects += 1 }
}

@Suite struct RingingNoticeCalleeTests {
    private func reporter(_ sig: FakeCallSignaling, _ conn: Conn) -> RingingReporter {
        RingingReporter(signaling: sig, connection: conn, window: .milliseconds(100), poll: .milliseconds(5))
    }

    @Test func sendsOncePerCall() async {
        let sig = FakeCallSignaling()
        let r = reporter(sig, Conn(connectedAfter: 0))
        await r.ringing(callID: "c1") { true }
        await r.ringing(callID: "c1") { true }
        await r.ringing(callID: "c2") { true }
        #expect(sig.sent.map(\.callID) == ["c1", "c2"] && sig.sent.allSatisfy { $0.frame == "call.ringing" })
    }

    @Test func waitsForTheSocketWithoutConnectingThenSends() async {
        let sig = FakeCallSignaling(); let conn = Conn(connectedAfter: 3)
        await reporter(sig, conn).ringing(callID: "c1") { true }
        #expect(sig.sent.count == 1 && conn.counter.connects == 0)
    }

    @Test func skipsWhenNeverConnectedWithinTheRing() async {
        let sig = FakeCallSignaling(); let conn = Conn(connectedAfter: .max)
        await reporter(sig, conn).ringing(callID: "c1") { true }
        #expect(sig.sent.isEmpty && conn.counter.connects == 0)
    }

    @Test func sendsNothingForACallThatEndedMeanwhile() async {
        let sig = FakeCallSignaling()
        await reporter(sig, Conn(connectedAfter: 0)).ringing(callID: "c1") { false }
        #expect(sig.sent.isEmpty)
    }

    @Test func aRejectedNoticeIsIgnoredAndNotRetried() async {
        let sig = FakeCallSignaling(); sig.ringingError = CallError.rejected
        let r = reporter(sig, Conn(connectedAfter: 0))
        await r.ringing(callID: "c1") { true }
        await r.ringing(callID: "c1") { true }
        #expect(sig.sent.isEmpty)
    }
}

@Suite struct RingingReportRuleTests {
    private let bob = Contact(id: "bob", displayName: "Bob", username: "bob")
    @Test func acceptedContactReports() {
        #expect(RingingReportRule.shouldReport(callerID: "bob", blockedIDs: [], savedContact: bob))
    }
    @Test func blockedCallerDoesNotReport() {
        #expect(!RingingReportRule.shouldReport(callerID: "bob", blockedIDs: ["bob"], savedContact: bob))
    }
    @Test func strangerOrUnreadyStoreDoesNotReport() {
        #expect(!RingingReportRule.shouldReport(callerID: "bob", blockedIDs: [], savedContact: nil))
    }
    @Test func aDifferentAccountDoesNotReport() {
        #expect(!RingingReportRule.shouldReport(callerID: "eve", blockedIDs: [], savedContact: bob))
    }
}

@Suite struct RingingReporterCancelTests {
    @Test func cancellingStopsTheWaitAndSendsNothing() async {
        let sig = FakeCallSignaling()
        let r = RingingReporter(signaling: sig, connection: Conn(connectedAfter: .max), window: .seconds(30), poll: .milliseconds(5))
        let t = Task { await r.ringing(callID: "c1") { true } }
        try? await Task.sleep(for: .milliseconds(20))
        t.cancel()
        await t.value   // returns promptly instead of waiting the 30 s window
        #expect(sig.sent.isEmpty)
    }
}
