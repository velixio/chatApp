import Testing
import Foundation
import AppCore
@testable import CallCore

private let bob = Contact(id: "bob", displayName: "Bob", username: "bob")
private let server = ServerPolicy(defaultPreference: .auto, maximum: .high, defaultIPHiding: .nonContacts, requiresInvite: true, host: "h")
private func ctx() -> CallContext {
    CallContext(server: server, settings: UserSettings(ipHiding: .nonContacts), network: .wifi, isContact: true)
}
private let calleeFP = "sha-256 AB:CD:EF"
private func sdp(_ f: String) -> String { "v=0\r\na=fingerprint:\(f)\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n" }

@MainActor
private final class Rig {
    let signaling = FakeCallSignaling()
    let sealer = PlainCallSignalSealer()
    let media = FakeMediaSession()
    let clock = ManualClock()
    var published: [CallState?] = []
    var history: [(CallSummary, String, Bool)] = []
    var runner: CallRunner!

    init(callID: String = "c1", tick: Duration = .milliseconds(5), hangupRetry: HangupRetry = .standard,
         signalRetry: HangupRetry = .signal, shutdownLimit: Duration = .seconds(2)) {
        media.offerSDP = sdp("sha-256 11:22")
        media.answerSDP = sdp("sha-256 33:44")
        runner = CallRunner(context: ctx(), callID: callID, contactID: "bob", signaling: signaling, sealer: sealer,
                            clock: clock, makeMedia: { [media] in media }, tickInterval: tick, statsEveryTicks: 2, hangupRetry: hangupRetry, signalRetry: signalRetry, shutdownLimit: shutdownLimit,
                            publish: { [unowned self] in published.append($0) },
                            record: { [unowned self] s, c, o, _ in history.append((s, c, o)) })
    }

    /// A payload as the other side would have sent it; `id` is the MLS credential identity `<account>/<device>`.
    func sealed(_ p: CallSignalPayload, from id: String = "bob/d1") -> Data {
        let d = try! JSONEncoder().encode(p)
        sealer.setSender(id, of: d)
        return d
    }
    func frames() -> [String] { signaling.sent.map(\.frame) }
}

@MainActor @Suite struct CallRunnerTests {
    @Test func outgoingCallRunsEffectsInOrder() async {
        let r = Rig()
        r.signaling.ice = [IceServer(urls: ["stun:h"])]
        r.runner.handle(.start(contact: bob, video: false, callID: "c1"))
        await r.runner.settled()
        #expect(r.media.calls.prefix(2) == ["configure", "setNoiseSuppression(standard)"])
        #expect(r.frames() == ["call.invite"])
        #expect(r.published.last??.phase == .ringing)

        // the callee answers with its offer
        let offer = CallSignalPayload(kind: .offer, callID: "c1", sdp: sdp(calleeFP), dtlsFingerprint: calleeFP, ceiling: .high)
        await r.runner.ingest(.answered(callID: "c1", deviceID: "d1", payload: r.sealed(offer)))
        await r.runner.settled()
        #expect(r.media.calls.contains("acceptOffer"))
        #expect(r.frames() == ["call.invite", "call.signal"])   // our answer
        #expect(r.runner.state?.phase == .connecting)

        r.media.emit(.iceState(.connected))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(r.runner.state?.phase == .active)
    }

    /// Sign-out or wipe during a call: the hangup goes out while signaling is still up, and the media is closed,
    /// before `shutdown` returns.
    @Test func shutdownDuringAnActiveCallSendsHangupAndClosesMedia() async {
        let r = Rig()
        r.runner.handle(.start(contact: bob, video: false, callID: "c1"))
        await r.runner.settled()
        let offer = CallSignalPayload(kind: .offer, callID: "c1", sdp: sdp(calleeFP), dtlsFingerprint: calleeFP, ceiling: .high)
        await r.runner.ingest(.answered(callID: "c1", deviceID: "d1", payload: r.sealed(offer)))
        await r.runner.settled()
        r.media.emit(.iceState(.connected))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(r.runner.state?.phase == .active)

        await r.runner.shutdown()
        #expect(r.frames().last == "call.hangup")
        #expect(r.media.calls.contains("close"))
        #expect(r.runner.isFinished)
    }

    @Test func shutdownWithoutACallDoesNothing() async {
        let r = Rig()
        await r.runner.shutdown()
        #expect(r.frames().isEmpty)
        #expect(!r.media.calls.contains("close"))
    }

    @Test func payloadFromWrongSenderIsRejected() async {
        let r = Rig()
        r.runner.handle(.start(contact: bob, video: false, callID: "c1"))
        let offer = CallSignalPayload(kind: .offer, callID: "c1", sdp: sdp(calleeFP), dtlsFingerprint: calleeFP)
        await r.runner.ingest(.answered(callID: "c1", deviceID: "d1", payload: r.sealed(offer, from: "mallory/d1")))
        await r.runner.settled()
        #expect(r.runner.state?.phase.isEndedForTest == true)
        #expect(r.frames().contains("call.hangup"))
        #expect(!r.media.calls.contains("acceptOffer"))
        #expect(r.history.count == 1)
    }

    @Test func eventsForAnotherCallAreIgnored() async {
        let r = Rig()
        r.runner.handle(.start(contact: bob, video: false, callID: "c1"))
        await r.runner.ingest(.ended(callID: "other", reason: "hangup"))
        #expect(r.runner.isFinished == false)
        await r.runner.ingest(.ended(callID: "c1", reason: "declined"))
        #expect(r.runner.isFinished)
        #expect(r.history.count == 1)
    }

    @Test func incomingCallPrewarmsThenAnswers() async {
        let r = Rig()
        let ring = CallSignalPayload(kind: .ring, callID: "c1", video: false, ceiling: .high)
        r.runner.handle(.incoming(callID: "c1", contact: bob, fromDeviceID: "dA", ring: ring))
        await r.runner.settled()
        #expect(r.media.calls.contains("makeOffer"))
        #expect(r.frames().isEmpty)                      // nothing leaves while ringing
        r.runner.handle(.answer(video: false))
        await r.runner.settled()
        #expect(r.frames() == ["call.answer"])
        #expect(r.runner.state?.phase == .connecting)
    }

    @Test func declineSendsDeclineAndRecordsMissedOnce() async {
        let r = Rig()
        let ring = CallSignalPayload(kind: .ring, callID: "c1", video: false)
        r.runner.handle(.incoming(callID: "c1", contact: bob, fromDeviceID: "dA", ring: ring))
        r.runner.handle(.decline)
        await r.runner.settled()
        #expect(r.frames() == ["call.decline"])
        #expect(r.media.calls.last == "close")
        #expect(r.history.count == 1)
        #expect(r.history[0].2 == false)
    }

    @Test func iceServerFailureEndsTheCallWithoutInviting() async {
        let r = Rig()
        let failing = FailingIceSignaling(base: r.signaling)
        let runner = CallRunner(context: ctx(), callID: "c1", contactID: "bob", signaling: failing, sealer: r.sealer,
                                clock: r.clock, makeMedia: { [media = r.media] in media },
                                publish: { [unowned r] in r.published.append($0) }, record: { _, _, _, _ in })
        runner.handle(.start(contact: bob, video: false, callID: "c1"))
        await runner.settled()
        #expect(runner.isFinished)   // the ring goes out first now, so the callee sees a missed call, not nothing
    }

    @Test func aTurnFetchThatFailsDoesNotEndTheCallItGoesOnWithoutServers() async {
        let r = Rig()
        let flaky = FlakyIceSignaling(base: r.signaling)
        let runner = CallRunner(context: ctx(), callID: "c1", contactID: "bob", signaling: flaky, sealer: r.sealer,
                                clock: r.clock, makeMedia: { [media = r.media] in media },
                                publish: { _ in }, record: { _, _, _, _ in })
        runner.handle(.start(contact: bob, video: false, callID: "c1"))
        await runner.settled()
        #expect(flaky.attempts == 2)                       // one retry
        #expect(!runner.isFinished)                        // no phantom missed call: ICE decides
        #expect(r.frames() == ["call.invite"])
        #expect(r.media.configuredServers == [])
    }

    @Test func aTurnFetchThatFailsFallsBackToTheLastServersFetched() async {
        let r = Rig()
        let cached = [IceServer(urls: ["turn:relay.example"], username: "u", credential: "c")]
        let flaky = FlakyIceSignaling(base: r.signaling, cached: cached)
        let runner = CallRunner(context: ctx(), callID: "c1", contactID: "bob", signaling: flaky, sealer: r.sealer,
                                clock: r.clock, makeMedia: { [media = r.media] in media },
                                publish: { _ in }, record: { _, _, _, _ in })
        runner.handle(.start(contact: bob, video: false, callID: "c1"))
        await runner.settled()
        #expect(r.media.configuredServers == cached)
        #expect(!runner.isFinished)
    }

    @Test func aRelayOnlyCallWithNoTurnServerFailsBeforeTheRing() async {
        let r = Rig()
        let flaky = FlakyIceSignaling(base: r.signaling)
        let stranger = CallContext(server: server, settings: UserSettings(ipHiding: .nonContacts), network: .wifi, isContact: false)
        let runner = CallRunner(context: stranger, callID: "c1", contactID: "bob", signaling: flaky, sealer: r.sealer,
                                clock: r.clock, makeMedia: { [media = r.media] in media },
                                publish: { _ in }, record: { _, _, _, _ in })
        runner.handle(.start(contact: bob, video: false, callID: "c1"))
        await runner.settled()
        #expect(runner.isFinished)
        #expect(!r.frames().contains("call.invite"))   // nobody was rung
        #expect(!r.media.calls.contains("configure"))
    }

    @Test func aHangupDuringTheDeviceReconcileDoesNotRingTheCallee() async {
        let r = Rig()
        let gate = AsyncStream<Void>.makeStream()
        r.runner.beforeInvite = { for await _ in gate.stream { break } }
        r.runner.handle(.start(contact: bob, video: false, callID: "c1"))
        for _ in 0..<100 where !r.media.calls.contains("configure") { try? await Task.sleep(for: .milliseconds(5)) }
        r.runner.handle(.hangup)
        gate.continuation.yield(()); gate.continuation.finish()
        await r.runner.settled()
        #expect(!r.frames().contains("call.invite"))
    }

    @Test func theCameraStartsBeforeTheTurnServersArrive() async {
        let r = Rig()
        let slow = SlowIceSignaling(base: r.signaling)
        let runner = CallRunner(context: ctx(), callID: "c1", contactID: "bob", signaling: slow, sealer: r.sealer,
                                clock: r.clock, makeMedia: { [media = r.media] in media },
                                publish: { _ in }, record: { _, _, _, _ in })
        runner.handle(.start(contact: bob, video: true, callID: "c1"))
        for _ in 0..<100 where !r.media.calls.contains(where: { $0.hasPrefix("setVideo(") }) { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(r.media.calls.contains { $0.hasPrefix("setVideo(") })
        #expect(!r.media.calls.contains("configure"))
        slow.release()
        await runner.settled()
        #expect(r.media.calls.firstIndex { $0.hasPrefix("setVideo(") }! < r.media.calls.firstIndex(of: "configure")!)
    }

    @Test func theInviteWaitsForTheDeviceReconcileButTheMediaSetupDoesNot() async {
        let r = Rig()
        let gate = AsyncStream<Void>.makeStream()
        r.runner.beforeInvite = { for await _ in gate.stream { break } }
        r.runner.handle(.start(contact: bob, video: true, callID: "c1"))
        for _ in 0..<100 where !r.media.calls.contains("configure") { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(r.media.calls.contains("configure"))
        #expect(r.media.calls.contains { $0.hasPrefix("setVideo(") })
        #expect(r.frames().isEmpty)                        // not sealed yet
        gate.continuation.yield(()); gate.continuation.finish()
        await r.runner.settled()
        #expect(r.frames() == ["call.invite"])
    }

    @Test func theTapTimeIsTheOriginOfThePhaseLines() async {
        let r = Rig()
        let lines = LockedLines()
        let runner = CallRunner(context: ctx(), callID: "abcdef123456", contactID: "bob", signaling: r.signaling, sealer: r.sealer,
                                clock: r.clock, makeMedia: { [media = r.media] in media },
                                publish: { _ in }, record: { _, _, _, _ in }, log: { lines.add($0) })
        runner.noteTap(at: r.clock.now.addingTimeInterval(-0.4))
        runner.handle(.start(contact: bob, video: false, callID: "abcdef123456"))
        await runner.settled()
        let all = lines.all.filter { $0.hasPrefix("call.phase ") }
        #expect(all.first == "call.phase call.tap call=abcdef12 role=caller t=0")
        #expect(all.filter { $0.hasPrefix("call.phase call.tap") }.count == 1)
        #expect(all.contains { $0.hasPrefix("call.phase invite.sent call=abcdef12 role=caller t=400") })
    }

    @Test func inviteGoesOutWhileTheTurnFetchIsStillWaiting() async {
        let r = Rig()
        let slow = SlowIceSignaling(base: r.signaling)
        let runner = CallRunner(context: ctx(), callID: "c1", contactID: "bob", signaling: slow, sealer: r.sealer,
                                clock: r.clock, makeMedia: { [media = r.media] in media },
                                publish: { _ in }, record: { _, _, _, _ in })
        runner.handle(.start(contact: bob, video: true, callID: "c1"))
        for _ in 0..<100 where !r.frames().contains("call.invite") { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(r.frames() == ["call.invite"])
        #expect(!r.media.calls.contains("configure"))   // media setup is still waiting for the TURN servers
        slow.release()
        await runner.settled()
        #expect(r.media.calls.contains("configure"))
        #expect(r.media.configuredAsCaller == true)
        #expect(r.media.calls.contains { $0.hasPrefix("setVideo(") })
    }

    @Test func aHangupWaitsForTheInviteAndPhaseLinesAreLogged() async {
        let r = Rig()
        let lines = LockedLines()
        let runner = CallRunner(context: ctx(), callID: "abcdef123456", contactID: "bob", signaling: r.signaling, sealer: r.sealer,
                                clock: r.clock, makeMedia: { [media = r.media] in media },
                                publish: { _ in }, record: { _, _, _, _ in }, log: { lines.add($0) })
        runner.handle(.start(contact: bob, video: false, callID: "abcdef123456"))
        for _ in 0..<200 where !r.frames().contains("call.invite") { try? await Task.sleep(for: .milliseconds(5)) }
        runner.handle(.hangup)
        await runner.settled()
        #expect(r.frames() == ["call.invite", "call.hangup"])
        let all = lines.all.filter { $0.hasPrefix("call.phase ") }
        #expect(all.first == "call.phase call.tap call=abcdef12 role=caller t=0")
        for name in ["turn.fetched", "pc.configured", "invite.sent"] {
            #expect(all.contains { $0.hasPrefix("call.phase \(name) call=abcdef12 role=caller t=") })
        }
    }

    @Test func ticksAndStatsFlowIntoTheMachine() async {
        let r = Rig()
        r.runner.handle(.start(contact: bob, video: false, callID: "c1"))
        r.media.statsResult = MediaStats(availableOutgoingBitrate: 100_000, roundTripTime: 0.05, bytesSent: 1000, bytesReceived: 2000,
                                         packetsSent: 10, packetsReceived: 10, usingRelay: true, audioCodec: "opus")
        let offer = CallSignalPayload(kind: .offer, callID: "c1", sdp: sdp(calleeFP), dtlsFingerprint: calleeFP)
        await r.runner.ingest(.answered(callID: "c1", deviceID: "d1", payload: r.sealed(offer)))
        r.media.emit(.iceState(.connected))
        try? await Task.sleep(for: .milliseconds(120))
        #expect(r.media.calls.contains("stats"))
        let used: Int64? = r.runner.state?.bytesUsed
        #expect(used == 3560)
        r.runner.handle(.hangup)
        await r.runner.settled()
        #expect(r.frames().contains("call.hangup"))
        #expect(r.history.count == 1)
    }
}

private extension CallPhase { var isEndedForTest: Bool { if case .ended = self { true } else { false } } }

private final class FailingIceSignaling: CallSignaling, @unchecked Sendable {
    let base: FakeCallSignaling
    init(base: FakeCallSignaling) { self.base = base }
    var events: AsyncStream<CallServerEvent> { base.events }
    func invite(callID: String, to accountID: String, video: Bool, payload: Data) async throws { try await base.invite(callID: callID, to: accountID, video: video, payload: payload) }
    func answer(callID: String, payload: Data) async throws { try await base.answer(callID: callID, payload: payload) }
    func signal(callID: String, payload: Data) async throws { try await base.signal(callID: callID, payload: payload) }
    func decline(callID: String) async throws { try await base.decline(callID: callID) }
    func hangup(callID: String) async throws { try await base.hangup(callID: callID) }
    func status(callID: String) async throws -> CallStatus { .unknown }
    func iceServers() async throws -> [IceServer] { throw CallError.disabled }
}

private final class LockedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func add(_ l: String) { lock.lock(); lines.append(l); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
}

private final class SlowIceSignaling: CallSignaling, @unchecked Sendable {
    let base: FakeCallSignaling
    private let gate = AsyncStream<Void>.makeStream()
    init(base: FakeCallSignaling) { self.base = base }
    func release() { gate.continuation.yield(()); gate.continuation.finish() }
    var events: AsyncStream<CallServerEvent> { base.events }
    func invite(callID: String, to accountID: String, video: Bool, payload: Data) async throws { try await base.invite(callID: callID, to: accountID, video: video, payload: payload) }
    func answer(callID: String, payload: Data) async throws { try await base.answer(callID: callID, payload: payload) }
    func signal(callID: String, payload: Data) async throws { try await base.signal(callID: callID, payload: payload) }
    func decline(callID: String) async throws { try await base.decline(callID: callID) }
    func hangup(callID: String) async throws { try await base.hangup(callID: callID) }
    func status(callID: String) async throws -> CallStatus { .unknown }
    func iceServers() async throws -> [IceServer] {
        for await _ in gate.stream { break }
        return []
    }
}

@Suite struct CallPhaseTimerTests {
    @Test func marksEachNameOnceWithMillisecondsSinceTheFirst() {
        let clock = ManualClock()
        var t = CallPhaseTimer(callID: "0123456789", caller: false, clock: clock)
        #expect(t.mark("ring.received") == "call.phase ring.received call=01234567 role=callee t=0")
        clock.advance(0.25)
        #expect(t.mark("answer.tapped") == "call.phase answer.tapped call=01234567 role=callee t=250")
        #expect(t.mark("answer.tapped") == nil)
        var u = CallPhaseTimer(callID: "0123456789", caller: true, clock: clock)
        #expect(u.mark("call.tap", at: clock.now.addingTimeInterval(-1)) == "call.phase call.tap call=01234567 role=caller t=0")
        #expect(u.mark("invite.sent") == "call.phase invite.sent call=01234567 role=caller t=1000")
    }
}

private final class FlakyIceSignaling: CallSignaling, @unchecked Sendable {
    let base: FakeCallSignaling
    private let lock = NSLock()
    private var count = 0
    private let cached: [IceServer]?
    init(base: FakeCallSignaling, cached: [IceServer]? = nil) { self.base = base; self.cached = cached }
    func cachedIceServers() async -> [IceServer]? { cached }
    var attempts: Int { lock.withLock { count } }
    var events: AsyncStream<CallServerEvent> { base.events }
    func invite(callID: String, to accountID: String, video: Bool, payload: Data) async throws { try await base.invite(callID: callID, to: accountID, video: video, payload: payload) }
    func answer(callID: String, payload: Data) async throws { try await base.answer(callID: callID, payload: payload) }
    func signal(callID: String, payload: Data) async throws { try await base.signal(callID: callID, payload: payload) }
    func decline(callID: String) async throws { try await base.decline(callID: callID) }
    func hangup(callID: String) async throws { try await base.hangup(callID: callID) }
    func status(callID: String) async throws -> CallStatus { .unknown }
    func iceServers() async throws -> [IceServer] { lock.withLock { count += 1 }; throw CallError.notFound }
}

// MARK: - Hang-up delivery

@MainActor @Suite struct HangupDeliveryRunnerTests {
    private func makeRig(budget: Duration = .milliseconds(400)) -> Rig {
        Rig(hangupRetry: HangupRetry(budget: budget, interval: .milliseconds(5)))
    }

    private func activeCall(_ r: Rig) async {
        r.runner.handle(.start(contact: bob, video: false, callID: "c1"))
        await r.runner.settled()
        let offer = CallSignalPayload(kind: .offer, callID: "c1", sdp: sdp(calleeFP), dtlsFingerprint: calleeFP, ceiling: .high)
        await r.runner.ingest(.answered(callID: "c1", deviceID: "d1", payload: r.sealed(offer)))
        await r.runner.settled()
        r.media.emit(.iceState(.connected))
        try? await Task.sleep(for: .milliseconds(50))
    }

    @Test func aHangupThatFailsIsSentAgainAndArrivesOnce() async {
        let r = makeRig()
        await activeCall(r)
        r.signaling.failHangups(3)
        r.runner.handle(.hangup)
        await r.runner.settled()
        #expect(r.signaling.hangupAttempts == 4)
        #expect(r.frames().filter { $0 == "call.hangup" }.count == 1)
    }

    @Test func aHangupGivesUpAfterTheBudget() async {
        let r = makeRig(budget: .milliseconds(60))
        await activeCall(r)
        r.signaling.failHangups(1_000)
        var settledCount = 0
        r.runner.hangupSettled = { settledCount += 1 }
        r.runner.handle(.hangup)
        await r.runner.settled()
        #expect(r.frames().filter { $0 == "call.hangup" }.isEmpty)
        #expect(r.signaling.hangupAttempts > 1 && r.signaling.hangupAttempts < 20)
        #expect(settledCount == 1)
        #expect(r.media.calls.contains("close"))
    }

    @Test func aServerAnswerIsNotRetried() async {
        let r = makeRig()
        await activeCall(r)
        r.signaling.failHangups(5, with: CallError.notFound)
        r.runner.handle(.hangup)
        await r.runner.settled()
        #expect(r.signaling.hangupAttempts == 1)
    }

    @Test func hangupCallbacksBracketTheSend() async {
        let r = makeRig()
        await activeCall(r)
        var events: [String] = []
        r.runner.hangupStarted = { events.append("start") }
        r.runner.hangupSettled = { events.append("done") }
        r.runner.handle(.hangup)
        #expect(events == ["start"])
        await r.runner.settled()
        #expect(events == ["start", "done"])
    }

    @Test func noHangupCallbacksWhenThePeerEndedTheCall() async {
        let r = makeRig()
        await activeCall(r)
        var events: [String] = []
        r.runner.hangupStarted = { events.append("start") }
        await r.runner.ingest(.ended(callID: "c1", reason: "hangup"))
        await r.runner.settled()
        #expect(events.isEmpty)
        #expect(!r.frames().contains("call.hangup"))
    }

    @Test func theHangupOvertakesQueuedSignals() async {
        let r = makeRig()
        await activeCall(r)
        let before = r.frames().filter { $0 == "call.signal" }.count
        r.signaling.holdSignals = true
        for i in 0..<4 {
            r.media.emit(.localCandidate(IceCandidate(sdp: "candidate:\(i) 1 udp 1 10.0.0.\(i) 5000 typ host", sdpMid: "0", sdpMLineIndex: 0)))
        }
        try? await Task.sleep(for: .milliseconds(60))
        r.runner.handle(.hangup)
        try? await Task.sleep(for: .milliseconds(60))
        #expect(r.frames().contains("call.hangup"))   // sent while the first signal is still stuck
        r.signaling.holdSignals = false
        await r.runner.settled()
        // at most the signal that was already in flight went out; the queued candidates were dropped
        #expect(r.frames().filter { $0 == "call.signal" }.count <= before + 1)
    }

    @Test func aSilentlyDeadSocketIsReconnectedAndTheHangupArrivesOnce() async {
        let r = Rig(hangupRetry: HangupRetry(budget: .milliseconds(600), interval: .milliseconds(5), attemptLimit: .milliseconds(40)))
        await activeCall(r)
        r.signaling.socketDead = true
        r.runner.handle(.hangup)
        await r.runner.settled()
        #expect(r.signaling.reconnects == 1)
        #expect(r.frames().filter { $0 == "call.hangup" }.count == 1)
    }

    @Test func aSignalWaitsForTheSocketInsteadOfFailingAtOnce() async {
        let r = Rig(signalRetry: HangupRetry(budget: .seconds(2), interval: .milliseconds(5), attemptLimit: .seconds(2)))
        await activeCall(r)
        let before = r.frames().filter { $0 == "call.signal" }.count
        r.signaling.failSignals(3)
        r.media.emit(.localCandidate(IceCandidate(sdp: "candidate:1 1 udp 1 10.0.0.1 5000 typ host", sdpMid: "0", sdpMLineIndex: 0)))
        try? await Task.sleep(for: .milliseconds(100))
        await r.runner.settled()
        #expect(r.frames().filter { $0 == "call.signal" }.count == before + 1)
    }

    @Test func aSignalGivesUpAfterItsBudget() async {
        let r = Rig(signalRetry: HangupRetry(budget: .milliseconds(30), interval: .milliseconds(5), attemptLimit: .milliseconds(30)))
        await activeCall(r)
        let before = r.frames().filter { $0 == "call.signal" }.count
        r.signaling.failSignals(1_000)
        r.media.emit(.localCandidate(IceCandidate(sdp: "candidate:1 1 udp 1 10.0.0.1 5000 typ host", sdpMid: "0", sdpMLineIndex: 0)))
        try? await Task.sleep(for: .milliseconds(150))
        await r.runner.settled()
        #expect(r.frames().filter { $0 == "call.signal" }.count == before)
    }

    @Test func shutdownDoesNotWaitLongForAHangupThatCannotGetOut() async {
        let r = Rig(hangupRetry: HangupRetry(budget: .seconds(10), interval: .milliseconds(5), attemptLimit: .seconds(10)),
                    shutdownLimit: .milliseconds(80))
        await activeCall(r)
        r.signaling.socketDead = true
        let t = ContinuousClock.now
        await r.runner.shutdown()
        #expect(ContinuousClock.now - t < .seconds(1))
        r.signaling.socketDead = false
    }

    @Test func aServerReplyToASignalIsFinal() async {
        let r = Rig(signalRetry: HangupRetry(budget: .seconds(2), interval: .milliseconds(5), attemptLimit: .seconds(2)))
        await activeCall(r)
        let attempts = r.signaling.signalAttempts
        r.signaling.failSignals(5, with: CallError.rejected)
        r.media.emit(.localCandidate(IceCandidate(sdp: "candidate:1 1 udp 1 10.0.0.1 5000 typ host", sdpMid: "0", sdpMLineIndex: 0)))
        try? await Task.sleep(for: .milliseconds(100))
        await r.runner.settled()
        #expect(r.signaling.signalAttempts == attempts + 1)
    }

    @Test func aRejectedHangupIsNotRetried() async {
        let r = makeRig()
        await activeCall(r)
        r.signaling.failHangups(5, with: CallError.rejected)
        r.runner.handle(.hangup)
        await r.runner.settled()
        #expect(r.signaling.hangupAttempts == 1)
    }

    @Test func shutdownMakesAStuckHangupGiveUp() async {
        let r = Rig(hangupRetry: HangupRetry(budget: .seconds(10), interval: .milliseconds(5), attemptLimit: .milliseconds(20)),
                    shutdownLimit: .milliseconds(50))
        await activeCall(r)
        r.signaling.failHangups(1_000)
        var settled = 0
        r.runner.hangupSettled = { settled += 1 }
        await r.runner.shutdown()
        let attempts = r.signaling.hangupAttempts
        try? await Task.sleep(for: .milliseconds(100))
        #expect(r.signaling.hangupAttempts <= attempts + 1)
        #expect(settled == 1)
    }

    @Test func finishHangupWaitsForTheSendThenReturns() async {
        let r = makeRig()
        await activeCall(r)
        r.signaling.failHangups(2)
        r.runner.handle(.hangup)
        await r.runner.finishHangup()
        #expect(r.frames().filter { $0 == "call.hangup" }.count == 1)
    }

    @Test func aRunnerReleasedBeforeTheHangupTaskStartsStillBalancesTheCallbacks() async {
        let r = makeRig()
        await activeCall(r)
        var events: [String] = []
        r.runner.hangupStarted = { events.append("start") }
        r.runner.hangupSettled = { events.append("done") }
        r.runner.handle(.hangup)
        r.runner = nil
        try? await Task.sleep(for: .milliseconds(100))
        #expect(events.first == "start")
        #expect(events.filter { $0 == "done" }.count == 1)
    }

    @Test func aCancelledHangupIsNotStuckBehindTheInvite() async {
        let r = Rig(hangupRetry: HangupRetry(budget: .seconds(10), interval: .milliseconds(5), attemptLimit: .seconds(1)),
                    shutdownLimit: .milliseconds(50))
        r.runner.beforeInvite = { try? await Task.sleep(for: .seconds(30)) }
        var settled = 0
        r.runner.hangupSettled = { settled += 1 }
        r.runner.handle(.start(contact: bob, video: false, callID: "c1"))
        try? await Task.sleep(for: .milliseconds(20))
        await r.runner.shutdown()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(settled == 1)
    }

    @Test func finishHangupAfterShutdownDoesNotWaitAgain() async {
        let r = Rig(hangupRetry: HangupRetry(budget: .seconds(10), interval: .milliseconds(5), attemptLimit: .seconds(10)),
                    shutdownLimit: .milliseconds(300))
        await activeCall(r)
        r.signaling.socketDead = true
        await r.runner.shutdown()
        let t = ContinuousClock.now
        await r.runner.finishHangup()
        #expect(ContinuousClock.now - t < .milliseconds(100))
        r.signaling.socketDead = false
    }
}

@MainActor @Suite struct CallRunnerRelayReconnectTests {
    /// An active outgoing call, then the connection drops.
    private func disconnected(_ r: Rig, servers: [IceServer]) async {
        r.signaling.ice = servers
        r.runner.handle(.start(contact: bob, video: false, callID: "c1"))
        await r.runner.settled()
        let offer = CallSignalPayload(kind: .offer, callID: "c1", sdp: sdp(calleeFP), dtlsFingerprint: calleeFP, ceiling: .high)
        await r.runner.ingest(.answered(callID: "c1", deviceID: "d1", payload: r.sealed(offer)))
        await r.runner.settled()
        r.media.emit(.iceState(.connected))
        try? await Task.sleep(for: .milliseconds(50))
        r.media.emit(.iceState(.disconnected))
        try? await Task.sleep(for: .milliseconds(30))
    }

    private func restartOffers(_ r: Rig) -> Int { r.media.offers.filter(\.iceRestart).count }

    private func waitForRestarts(_ r: Rig, _ n: Int) async {
        for _ in 0..<200 where restartOffers(r) < n { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func relayOnlyIsSetBeforeTheThirdRestartOffer() async {
        let r = Rig()
        await disconnected(r, servers: [IceServer(urls: ["stun:h"]), IceServer(urls: ["turn:h"], username: "u", credential: "c")])
        for _ in 0..<3 {
            r.clock.advance(5)
            await waitForRestarts(r, restartOffers(r) + 1)
        }
        let calls = r.media.calls
        #expect(calls.filter { $0 == "setRelayOnly" }.count == 1)
        let relay = calls.firstIndex(of: "setRelayOnly")!
        let offers = calls.indices.filter { calls[$0] == "makeOffer" }.suffix(3)
        #expect(offers.count == 3)
        #expect(relay > offers[offers.startIndex + 1])
        #expect(relay < offers[offers.startIndex + 2])
    }

    @Test func aFailedSwitchDoesNotStopTheRestart() async {
        let r = Rig()
        r.media.relayOnlyResult = false
        await disconnected(r, servers: [IceServer(urls: ["turn:h"], username: "u", credential: "c")])
        for _ in 0..<3 {
            r.clock.advance(5)
            await waitForRestarts(r, restartOffers(r) + 1)
        }
        #expect(r.media.calls.contains("setRelayOnly"))
        #expect(restartOffers(r) >= 3)
    }

    @Test func noRelayServerNeverSwitches() async {
        let r = Rig()
        await disconnected(r, servers: [IceServer(urls: ["stun:h"])])
        for _ in 0..<4 {
            r.clock.advance(5)
            await waitForRestarts(r, restartOffers(r) + 1)
        }
        #expect(restartOffers(r) >= 3)
        #expect(!r.media.calls.contains("setRelayOnly"))
    }
}
