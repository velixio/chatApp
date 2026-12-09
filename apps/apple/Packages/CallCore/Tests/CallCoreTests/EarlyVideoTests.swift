import Testing
import Foundation
import AppCore
@testable import CallCore

// Early caller video (docs/superpowers/specs/2026-12-07-early-caller-video.md): the machine's preview rules.

private let bob = Contact(id: "bob", displayName: "Bob", username: "bob")
private let server = ServerPolicy(defaultPreference: .auto, maximum: .high, defaultIPHiding: .nonContacts, requiresInvite: true, host: "h")
private let myFP = "sha-256 11:22:33"
private let peerFP = "sha-256 AB:CD:EF"
private func sdp(_ f: String) -> String { "v=0\r\na=fingerprint:\(f)\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n" }
private func cand(_ n: Int) -> IceCandidate { IceCandidate(sdp: "candidate:\(n)", sdpMid: "0", sdpMLineIndex: 0) }

private func ctx(saved: Bool = true, canShow: Bool = true, setting: Bool = true, network: NetworkType = .wifi) -> CallContext {
    var s = UserSettings(ipHiding: .nonContacts)
    s.call.callDataMode = .auto
    s.showVideoBeforeAnswering = setting
    s.call.videoOffOnMobile = true   // the person chose video off on mobile data
    return CallContext(server: server, settings: s, network: network, isContact: true,
                       isSavedContact: saved, canShowPreview: canShow, deviceID: "me")
}

// MARK: Callee

private func ring(video: Bool = true, preview: Bool? = true) -> CallSignalPayload {
    CallSignalPayload(kind: .ring, callID: "c1", video: video, ceiling: .balanced, preview: preview)
}
private func ringing(_ c: CallContext = ctx(), video: Bool = true, preview: Bool? = true) -> CallSessionMachine {
    var m = CallSessionMachine(context: c, clock: ManualClock())
    _ = m.handle(.incoming(callID: "c1", contact: bob, fromDeviceID: "dA", ring: ring(video: video, preview: preview)))
    return m
}
private func previewOffers(_ fx: [CallEffect]) -> [CallSignalPayload] {
    fx.compactMap { if case .sendSignal(let p) = $0, p.kind == .previewOffer { p } else { nil } }
}
private func previewAnswer(to device: String = "me", fp: String = peerFP, sdpFP: String? = nil) -> CallSignalPayload {
    CallSignalPayload(kind: .previewAnswer, callID: "c1", sdp: sdp(sdpFP ?? fp), dtlsFingerprint: fp, ceiling: .balanced, toDeviceID: device)
}
private func isOpenAudio(_ e: CallEffect) -> Bool { if case .openAudio = e { true } else { false } }
private func isSetVideoOn(_ e: CallEffect) -> Bool { if case .setVideo(let t, _) = e { t != nil } else { false } }
private func isAcceptAnswer(_ e: CallEffect) -> Bool { if case .acceptAnswer = e { true } else { false } }

@Suite struct EarlyVideoCalleeTests {
    @Test func offersAPreviewWhenEveryConditionHolds() {
        var m = ringing()
        let fx = m.handle(.localOffer(sdp(myFP)))
        let offers = previewOffers(fx)
        #expect(offers.count == 1)
        #expect(offers.first?.sdp == sdp(myFP) && offers.first?.dtlsFingerprint == myFP && offers.first?.ceiling != nil)
    }

    @Test func anyMissingConditionSendsNoPreviewOffer() {
        let cases: [(String, CallSessionMachine)] = [
            ("no flag", ringing(preview: nil)),
            ("flag false", ringing(preview: false)),
            ("setting off", ringing(ctx(setting: false))),
            ("audio call", ringing(video: false)),
            ("not a saved contact", ringing(ctx(saved: false))),
            ("cannot show", ringing(ctx(canShow: false))),
        ]
        for (name, var m) in cases {
            #expect(previewOffers(m.handle(.localOffer(sdp(myFP)))).isEmpty, "\(name)")
        }
    }

    @Test func bufferedCandidatesGoOutWithThePreviewOffer() {
        var m = ringing()
        _ = m.handle(.media(.localCandidate(cand(1))))
        let fx = m.handle(.localOffer(sdp(myFP)))
        #expect(fx.contains(.sendSignal(CallSignalPayload(kind: .candidate, callID: "c1", candidate: cand(1)))))
        // later candidates are sent at once
        #expect(m.handle(.media(.localCandidate(cand(2)))).contains(.sendSignal(CallSignalPayload(kind: .candidate, callID: "c1", candidate: cand(2)))))
    }

    @Test func offersLaterWhenThePreviewBecomesPossible() {
        var m = ringing(ctx(canShow: false))
        #expect(previewOffers(m.handle(.localOffer(sdp(myFP)))).isEmpty)
        #expect(previewOffers(m.handle(.contextChanged(ctx(canShow: true)))).count == 1)
        #expect(previewOffers(m.handle(.contextChanged(ctx(canShow: true)))).isEmpty)   // once
    }

    @Test func stopsWhenThePreviewBecomesImpossible() {
        var m = ringing()
        _ = m.handle(.localOffer(sdp(myFP)))
        _ = m.handle(.remote(previewAnswer(), fromDeviceID: "dA"))
        #expect(m.state?.isPreviewing == true)
        let fx = m.handle(.contextChanged(ctx(canShow: false)))
        #expect(fx.contains(.sendSignal(CallSignalPayload(kind: .previewStop, callID: "c1"))))
        #expect(m.state?.isPreviewing == false)
        // never resumes: the caller already stopped sending
        #expect(previewOffers(m.handle(.contextChanged(ctx(canShow: true)))).isEmpty)
    }

    @Test func aStopIsNotSentWhenNothingWasOffered() {
        var m = ringing(ctx(canShow: false))
        _ = m.handle(.localOffer(sdp(myFP)))
        #expect(!m.handle(.contextChanged(ctx(canShow: false))).contains(.sendSignal(CallSignalPayload(kind: .previewStop, callID: "c1"))))
    }

    @Test func previewAnswerForThisDeviceIsAppliedAndShowsThePreview() {
        var m = ringing()
        _ = m.handle(.localOffer(sdp(myFP)))
        let fx = m.handle(.remote(previewAnswer(), fromDeviceID: "dA"))
        #expect(fx.contains(where: isAcceptAnswer))
        #expect(m.state?.isPreviewing == true)
        #expect(m.state?.phase == .incoming)
        #expect(!fx.contains(where: isOpenAudio) && !fx.contains(where: isSetVideoOn))
    }

    @Test func previewAnswerForAnotherDeviceIsDropped() {
        var m = ringing()
        _ = m.handle(.localOffer(sdp(myFP)))
        #expect(m.handle(.remote(previewAnswer(to: "other"), fromDeviceID: "dA")).isEmpty)
        #expect(m.state?.isPreviewing == false)
    }

    @Test func previewAnswerBeforeAnOfferWasSentIsDropped() {
        var m = ringing(ctx(canShow: false))
        _ = m.handle(.localOffer(sdp(myFP)))
        #expect(m.handle(.remote(previewAnswer(), fromDeviceID: "dA")).isEmpty)
    }

    @Test func previewAnswerFromAnotherCallerDeviceIsDropped() {
        var m = ringing()
        _ = m.handle(.localOffer(sdp(myFP)))
        #expect(m.handle(.remote(previewAnswer(), fromDeviceID: "dX")).isEmpty)
    }

    @Test func previewAnswerWithAWrongFingerprintFailsTheCall() {
        var m = ringing()
        _ = m.handle(.localOffer(sdp(myFP)))
        let fx = m.handle(.remote(previewAnswer(sdpFP: "sha-256 FF"), fromDeviceID: "dA"))
        #expect(m.state?.phase == .ended(.failed))
        #expect(fx.contains(.closeMedia))
        #expect(!fx.contains(where: isAcceptAnswer))
    }

    @Test func callerCandidatesForAnotherDeviceAreDropped() {
        var m = ringing()
        _ = m.handle(.localOffer(sdp(myFP)))
        _ = m.handle(.remote(previewAnswer(), fromDeviceID: "dA"))
        var other = CallSignalPayload(kind: .candidate, callID: "c1", candidate: cand(5)); other.toDeviceID = "other"
        #expect(m.handle(.remote(other, fromDeviceID: "dA")).isEmpty)
        var mine = other; mine.toDeviceID = "me"
        #expect(m.handle(.remote(mine, fromDeviceID: "dA")).contains(.addCandidate(cand(5))))
    }

    @Test func nothingOpensBeforeAccept() {
        var m = ringing()
        var all = m.handle(.localOffer(sdp(myFP)))
        all += m.handle(.remote(previewAnswer(), fromDeviceID: "dA"))
        all += m.handle(.media(.iceState(.connected)))
        all += m.handle(.tick)
        #expect(!all.contains(where: isOpenAudio) && !all.contains(where: isSetVideoOn))
        #expect(m.state?.phase == .incoming)
    }

    @Test func aFailedPreviewConnectionNeverFailsTheCall() {
        var m = ringing()
        _ = m.handle(.localOffer(sdp(myFP)))
        _ = m.handle(.remote(previewAnswer(), fromDeviceID: "dA"))
        for s in [IceState.disconnected, .failed] { _ = m.handle(.media(.iceState(s))) }
        #expect(m.state?.phase == .incoming)
    }

    @Test func acceptWhilePreviewingSendsTheSameOfferThenOpensAudioThenVideo() {
        var m = ringing()
        _ = m.handle(.localOffer(sdp(myFP)))
        _ = m.handle(.remote(previewAnswer(), fromDeviceID: "dA"))
        _ = m.handle(.media(.iceState(.connected)))
        let fx = m.handle(.answer(video: true))
        guard let a = fx.firstIndex(where: { if case .sendAnswer(let p) = $0 { p.kind == .offer && p.sdp == sdp(myFP) && p.dtlsFingerprint == myFP } else { false } }),
              let o = fx.firstIndex(where: isOpenAudio),
              let v = fx.firstIndex(where: isSetVideoOn) else { Issue.record("missing effect \(fx)"); return }
        #expect(a < o && o < v)
        #expect(m.state?.isPreviewing == false)
        #expect(m.state?.phase == .active)   // the preview connection is already up
        #expect(!fx.contains(where: { if case .makeOffer = $0 { true } else { false } }))
    }

    @Test func acceptWithoutAPreviewStillOpensAudio() {
        var m = ringing(ctx(canShow: false))
        _ = m.handle(.localOffer(sdp(myFP)))
        let fx = m.handle(.answer(video: false))
        #expect(fx.contains(where: isOpenAudio))
        #expect(m.state?.phase == .connecting)
    }

    @Test func declineWhilePreviewingSendsDeclineAndClosesMedia() {
        var m = ringing()
        _ = m.handle(.localOffer(sdp(myFP)))
        _ = m.handle(.remote(previewAnswer(), fromDeviceID: "dA"))
        let fx = m.handle(.decline)
        #expect(fx.first == .sendDecline)
        #expect(fx.contains(.closeMedia))
        #expect(!fx.contains(.sendHangup))
    }

    @Test func answeredElsewhereAndTimeoutCloseMedia() {
        var m = ringing()
        _ = m.handle(.localOffer(sdp(myFP)))
        _ = m.handle(.remote(previewAnswer(), fromDeviceID: "dA"))
        #expect(m.handle(.server(.ended(callID: "c1", reason: "answered_elsewhere"))).contains(.closeMedia))
        let clock = ManualClock()
        var timed = CallSessionMachine(context: ctx(), clock: clock)
        _ = timed.handle(.incoming(callID: "c1", contact: bob, fromDeviceID: "dA", ring: ring()))
        clock.advance(51)
        #expect(timed.handle(.tick).contains(.closeMedia))
    }

    @Test func acceptBeforeThePreviewAnswerArrivesStillConnects() {
        var m = ringing()
        _ = m.handle(.localOffer(sdp(myFP)))
        _ = m.handle(.answer(video: true))
        let fx = m.handle(.remote(previewAnswer(), fromDeviceID: "dA"))
        #expect(fx.contains(where: isAcceptAnswer))
        #expect(m.state?.isPreviewing == false)
    }

    @Test func oldCallerRingGivesTheOldFlow() {
        var m = ringing(preview: nil)
        _ = m.handle(.localOffer(sdp(myFP)))
        let fx = m.handle(.answer(video: false))
        #expect(fx.contains(where: { if case .sendAnswer = $0 { true } else { false } }))
    }
}

// MARK: Caller

private func started(_ c: CallContext = ctx(network: .wifi), video: Bool = true) -> (CallSessionMachine, [CallEffect]) {
    var m = CallSessionMachine(context: c, clock: ManualClock())
    let fx = m.handle(.start(contact: bob, video: video, callID: "c1"))
    return (m, fx)
}
private func invite(_ fx: [CallEffect]) -> CallSignalPayload? {
    for e in fx { if case .sendInvite(let p) = e { return p } }
    return nil
}
private func pOffer(_ f: String = myFP, sdpFP: String? = nil) -> CallSignalPayload {
    CallSignalPayload(kind: .previewOffer, callID: "c1", sdp: sdp(sdpFP ?? f), dtlsFingerprint: f, ceiling: .balanced)
}
private func accepts(_ fx: [CallEffect]) -> [String] {
    fx.compactMap { if case .previewAccept(let d, _) = $0 { d } else { nil } }
}
private func closes(_ fx: [CallEffect]) -> [String] {
    fx.compactMap { if case .previewClose(let d) = $0 { d } else { nil } }.sorted()
}
private func answered(_ m: inout CallSessionMachine, _ device: String, payload: Data = Data()) -> [CallEffect] {
    m.handle(.server(.answered(callID: "c1", deviceID: device, payload: payload)))
}
private func isAcceptOffer(_ e: CallEffect) -> Bool { if case .acceptOffer = e { true } else { false } }
private func isPromote(_ e: CallEffect) -> Bool { if case .previewPromote = e { true } else { false } }

@Suite struct EarlyVideoCallerTests {
    @Test func ringCarriesPreviewForSavedContactVideoCallsWithTheSettingOn() {
        #expect(invite(started().1)?.preview == true)
    }

    @Test func ringHasNoPreviewFlagWhenAConditionFails() {
        #expect(invite(started(ctx(saved: false, network: .wifi)).1)?.preview == nil)
        #expect(invite(started(ctx(setting: false, network: .wifi)).1)?.preview == nil)
        #expect(invite(started(video: false).1)?.preview == nil)
        // video starts off on mobile data: nothing to preview
        #expect(invite(started(ctx(network: .mobile)).1)?.preview == nil)
    }

    @Test func eachOfThreeDevicesGetsItsOwnConnectionWithVideoOnly() {
        var (m, _) = started()
        var all: [CallEffect] = []
        for d in ["d1", "d2", "d3"] { all += m.handle(.remote(pOffer(), fromDeviceID: d)) }
        #expect(accepts(all) == ["d1", "d2", "d3"])
        for d in ["d1", "d2", "d3"] { #expect(all.contains(.previewVideo(device: d, on: true))) }
        #expect(!all.contains(where: isOpenAudio))
    }

    @Test func aFifthDeviceIsIgnoredAndASecondOfferIsIgnored() {
        var (m, _) = started()
        for d in ["d1", "d2", "d3", "d4"] { _ = m.handle(.remote(pOffer(), fromDeviceID: d)) }
        #expect(m.handle(.remote(pOffer(), fromDeviceID: "d5")).isEmpty)
        #expect(m.handle(.remote(pOffer(), fromDeviceID: "d1")).isEmpty)
    }

    @Test func previewOfferIsIgnoredWhenTheRingHadNoPreview() {
        var (m, _) = started(ctx(setting: false, network: .wifi))
        #expect(m.handle(.remote(pOffer(), fromDeviceID: "d1")).isEmpty)
    }

    @Test func aFingerprintMismatchFailsTheCallAndClosesEverything() {
        var (m, _) = started()
        _ = m.handle(.remote(pOffer(), fromDeviceID: "d1"))
        let fx = m.handle(.remote(pOffer(sdpFP: "sha-256 FF"), fromDeviceID: "d2"))
        #expect(m.state?.phase == .ended(.failed))
        #expect(closes(fx) == ["d1"])
        #expect(fx.contains(.closeMedia))
        #expect(accepts(fx).isEmpty)
    }

    @Test func previewAnswerGoesOutAddressedWithTheBufferedCandidates() {
        var (m, _) = started()
        _ = m.handle(.remote(pOffer(), fromDeviceID: "d1"))
        _ = m.handle(.previewMedia(device: "d1", .localCandidate(cand(1))))
        let fx = m.handle(.previewLocalAnswer(device: "d1", sdp(peerFP)))
        let sent = fx.compactMap { e -> CallSignalPayload? in if case .sendSignal(let p) = e { p } else { nil } }
        #expect(sent.first?.kind == .previewAnswer && sent.first?.toDeviceID == "d1" && sent.first?.dtlsFingerprint == peerFP)
        #expect(sent.contains { $0.kind == .candidate && $0.toDeviceID == "d1" && $0.candidate == cand(1) })
        // later ones go out at once, addressed
        let later = m.handle(.previewMedia(device: "d1", .localCandidate(cand(2))))
        #expect(later == [.sendSignal(CallSignalPayload(kind: .candidate, callID: "c1", candidate: cand(2), toDeviceID: "d1"))])
    }

    @Test func calleeCandidatesGoToTheirOwnConnection() {
        var (m, _) = started()
        let early = CallSignalPayload(kind: .candidate, callID: "c1", candidate: cand(7))
        _ = m.handle(.remote(early, fromDeviceID: "d1"))   // before d1's offer: buffered
        let fx = m.handle(.remote(pOffer(), fromDeviceID: "d1"))
        #expect(fx.contains(.previewAddCandidate(device: "d1", cand(7))))
        #expect(m.handle(.remote(CallSignalPayload(kind: .candidate, callID: "c1", candidate: cand(8)), fromDeviceID: "d1"))
            == [.previewAddCandidate(device: "d1", cand(8))])
    }

    @Test func previewStopTurnsThatDevicesVideoOff() {
        var (m, _) = started()
        _ = m.handle(.remote(pOffer(), fromDeviceID: "d1"))
        _ = m.handle(.remote(pOffer(), fromDeviceID: "d2"))
        let fx = m.handle(.remote(CallSignalPayload(kind: .previewStop, callID: "c1"), fromDeviceID: "d1"))
        #expect(fx == [.previewVideo(device: "d1", on: false)])
    }

    @Test func audioNeverOpensBeforeAnswered() {
        var (m, fx) = started()
        var all = fx
        all += m.handle(.remote(pOffer(), fromDeviceID: "d1"))
        all += m.handle(.previewMedia(device: "d1", .iceState(.connected)))
        all += m.handle(.tick)
        #expect(!all.contains(where: isOpenAudio))
        #expect(answered(&m, "d1").contains(where: isOpenAudio))
    }

    @Test func answeredByAPreviewingDevicePromotesItAndClosesTheOthers() {
        var (m, _) = started()
        for d in ["d1", "d2", "d3"] { _ = m.handle(.remote(pOffer(), fromDeviceID: d)) }
        _ = m.handle(.previewLocalAnswer(device: "d2", sdp(peerFP)))
        let fx = answered(&m, "d2")
        #expect(closes(fx) == ["d1", "d3"])
        #expect(fx.contains(.previewPromote(device: "d2")))
        #expect(fx.contains(where: isOpenAudio))
        #expect(!fx.contains(where: isAcceptOffer))
        // the answering device's offer payload arrives next and is not applied again
        let offer = CallSignalPayload(kind: .offer, callID: "c1", sdp: sdp(myFP), dtlsFingerprint: myFP, ceiling: .balanced)
        #expect(!m.handle(.remote(offer, fromDeviceID: "d2")).contains(where: isAcceptOffer))
        #expect(m.state?.phase == .connecting)
        // a promoted connection that is already up makes the call active
        #expect(m.handle(.previewMedia(device: "d2", .iceState(.connected))).isEmpty == false)
        #expect(m.state?.phase == .active)
    }

    @Test func promotedConnectionThatWasAlreadyUpActivatesAtOnce() {
        var (m, _) = started()
        _ = m.handle(.remote(pOffer(), fromDeviceID: "d1"))
        _ = m.handle(.previewLocalAnswer(device: "d1", sdp(peerFP)))
        _ = m.handle(.previewMedia(device: "d1", .iceState(.connected)))
        _ = answered(&m, "d1")
        #expect(m.state?.phase == .active)
    }

    @Test func aDifferentOfferFingerprintAfterPromotionFailsTheCall() {
        var (m, _) = started()
        _ = m.handle(.remote(pOffer(), fromDeviceID: "d1"))
        _ = m.handle(.previewLocalAnswer(device: "d1", sdp(peerFP)))
        _ = answered(&m, "d1")
        let bad = CallSignalPayload(kind: .offer, callID: "c1", sdp: sdp("sha-256 EE"), dtlsFingerprint: "sha-256 EE")
        _ = m.handle(.remote(bad, fromDeviceID: "d1"))
        #expect(m.state?.phase == .ended(.failed))
    }

    @Test func answeredByANonPreviewingDeviceClosesAllAndTakesTheNormalPath() {
        var (m, _) = started()
        for d in ["d1", "d2"] { _ = m.handle(.remote(pOffer(), fromDeviceID: d)) }
        let fx = answered(&m, "old")
        #expect(closes(fx) == ["d1", "d2"])
        #expect(!fx.contains(where: isPromote))
        let offer = CallSignalPayload(kind: .offer, callID: "c1", sdp: sdp(myFP), dtlsFingerprint: myFP, ceiling: .balanced)
        #expect(m.handle(.remote(offer, fromDeviceID: "old")).contains(where: isAcceptOffer))
    }

    @Test func aPreviewOfferAfterAnsweredIsIgnored() {
        var (m, _) = started()
        _ = answered(&m, "old")
        #expect(m.handle(.remote(pOffer(), fromDeviceID: "d1")).isEmpty)
    }

    @Test func everyEndReasonClosesEveryConnection() {
        for reason in ["declined", "missed", "hangup", "answered_elsewhere"] {
            var (m, _) = started()
            for d in ["d1", "d2"] { _ = m.handle(.remote(pOffer(), fromDeviceID: d)) }
            let fx = m.handle(.server(.ended(callID: "c1", reason: reason)))
            #expect(closes(fx) == ["d1", "d2"], "\(reason)")
            #expect(fx.contains(.closeMedia))
        }
        var (m, _) = started()
        _ = m.handle(.remote(pOffer(), fromDeviceID: "d1"))
        let fx = m.handle(.hangup)
        #expect(closes(fx) == ["d1"] && fx.contains(.closeMedia))
    }

    @Test func aFailedPreviewConnectionNeverFailsTheCall() {
        var (m, _) = started()
        _ = m.handle(.remote(pOffer(), fromDeviceID: "d1"))
        for s in [IceState.disconnected, .failed] { _ = m.handle(.previewMedia(device: "d1", .iceState(s))) }
        #expect(m.state?.phase == .ringing)
    }

    @Test func aNormalCallWithoutPreviewsStillRunsTheOldExchange() {
        var (m, _) = started(video: false)
        let a = answered(&m, "d1")
        #expect(a.contains(where: isOpenAudio) && closes(a).isEmpty)
        let offer = CallSignalPayload(kind: .offer, callID: "c1", sdp: sdp(myFP), dtlsFingerprint: myFP, ceiling: .balanced)
        #expect(m.handle(.remote(offer, fromDeviceID: "d1")).contains(where: isAcceptOffer))
    }
}

// MARK: Runner: the preview connections themselves

@MainActor
private final class PreviewRig {
    let signaling = FakeCallSignaling()
    let sealer = PlainCallSignalSealer()
    let media = FakeMediaSession()
    var runner: CallRunner!
    init() {
        media.offerSDP = sdp("sha-256 11:22")
        media.answerSDP = sdp(peerFP)
        runner = CallRunner(context: ctx(network: .wifi), callID: "c1", contactID: "bob", signaling: signaling,
                            sealer: sealer, clock: ManualClock(), makeMedia: { [media] in media },
                            tickInterval: .seconds(60), publish: { _ in }, record: { _, _, _, _ in })
    }
    func sealed(_ p: CallSignalPayload, from id: String) -> Data {
        let d = try! JSONEncoder().encode(p)
        sealer.setSender(id, of: d)
        return d
    }
    func offer(from device: String) async {
        await runner.ingest(.signal(callID: "c1", fromDeviceID: device, payload: sealed(pOffer(myFP), from: "bob/\(device)")))
        await runner.settled()
    }
}

@MainActor @Suite struct EarlyVideoRunnerTests {
    @Test func eachPreviewOfferGetsItsOwnSessionAndAnAddressedAnswer() async {
        let r = PreviewRig()
        r.runner.handle(.start(contact: bob, video: true, callID: "c1"))
        await r.runner.settled()
        await r.offer(from: "d1"); await r.offer(from: "d2")
        #expect(r.media.previewSessions.count == 2)
        for p in r.media.previewSessions {
            #expect(p.calls.contains("configure") && p.calls.contains("acceptOffer"))
            #expect(p.calls.contains(where: { $0.hasPrefix("setVideo(") && !$0.hasPrefix("setVideo(nil") }))
            #expect(!p.calls.contains("setAudioOpen(true)"))
        }
        #expect(!r.media.calls.contains("setAudioOpen(true)"))
        #expect(r.signaling.sent.map(\.frame) == ["call.invite", "call.signal", "call.signal"])
    }

    @Test func answeredByAPreviewingDevicePromotesItAndClosesTheOthers() async {
        let r = PreviewRig()
        r.runner.handle(.start(contact: bob, video: true, callID: "c1"))
        await r.runner.settled()
        await r.offer(from: "d1"); await r.offer(from: "d2")
        let own = CallSignalPayload(kind: .offer, callID: "c1", sdp: sdp(myFP), dtlsFingerprint: myFP, ceiling: .balanced)
        await r.runner.ingest(.answered(callID: "c1", deviceID: "d2", payload: r.sealed(own, from: "bob/d2")))
        await r.runner.settled()
        let (first, second) = (r.media.previewSessions[0], r.media.previewSessions[1])
        #expect(first.calls.contains("close"))                       // the other device's preview
        #expect(!second.calls.contains("close"))                     // the promoted one lives on
        #expect(second.calls.contains("adoptCamera"))
        #expect(second.calls.contains("setAudioOpen(true)"))         // audio opens on the promoted connection only
        #expect(r.media.calls.contains("close"))                     // the call's first session is replaced
        #expect(!r.media.calls.contains("acceptOffer"))              // no second negotiation
        // the promoted connection's events now drive the call
        second.emit(.iceState(.connected))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(r.runner.state?.phase == .active)
        await r.runner.shutdown()
        #expect(second.calls.contains("close"))
    }

    @Test func endingTheCallClosesEveryPreview() async {
        let r = PreviewRig()
        r.runner.handle(.start(contact: bob, video: true, callID: "c1"))
        await r.runner.settled()
        await r.offer(from: "d1"); await r.offer(from: "d2")
        await r.runner.ingest(.ended(callID: "c1", reason: "declined"))
        await r.runner.settled()
        #expect(r.media.previewSessions.allSatisfy { $0.calls.contains("close") })
        #expect(r.media.calls.contains("close"))
    }

    @Test func aMediaLayerWithoutSharedCameraMakesNoPreview() async {
        let r = PreviewRig()
        r.media.supportsPreview = false
        r.runner.handle(.start(contact: bob, video: true, callID: "c1"))
        await r.runner.settled()
        await r.offer(from: "d1")
        #expect(r.media.previewSessions.isEmpty)
        #expect(r.runner.state?.phase == .ringing)
    }
}


// MARK: Review fixes

private func pOffer(ceiling: DataMode) -> CallSignalPayload {
    CallSignalPayload(kind: .previewOffer, callID: "c1", sdp: sdp(myFP), dtlsFingerprint: myFP, ceiling: ceiling)
}
private func videoCalls(_ fx: [CallEffect]) -> [(VideoTier?, DataMode)] {
    fx.compactMap { if case .setVideo(let t, let c) = $0 { (t, c) } else { nil } }
}

@MainActor @Suite struct EarlyVideoReviewFixTests {
    @Test func aDeviceWhoseConnectionFailedTakesTheNormalPath() {
        var (m, _) = started()
        _ = m.handle(.remote(pOffer(), fromDeviceID: "d1"))
        _ = m.handle(.previewFailed(device: "d1"))
        let fx = answered(&m, "d1")
        #expect(!fx.contains(where: isPromote))
        let offer = CallSignalPayload(kind: .offer, callID: "c1", sdp: sdp(myFP), dtlsFingerprint: myFP, ceiling: .balanced)
        #expect(m.handle(.remote(offer, fromDeviceID: "d1")).contains(where: isAcceptOffer))
    }

    @Test func aPreviewThatNeverAnsweredIsNotPromoted() {
        var (m, _) = started()
        _ = m.handle(.remote(pOffer(), fromDeviceID: "d1"))   // accept still in flight: no previewAnswer sent
        let fx = answered(&m, "d1")
        #expect(!fx.contains(where: isPromote) && closes(fx) == ["d1"])   // the unfinished preview is closed
        #expect(m.handle(.previewLocalAnswer(device: "d1", sdp(peerFP))).isEmpty)
    }

    @Test func runnerFeedsAFailedPreviewBackSoTheCallStillConnects() async {
        let r = PreviewRig()
        r.media.supportsPreview = false
        r.runner.handle(.start(contact: bob, video: true, callID: "c1"))
        await r.runner.settled()
        await r.offer(from: "d1")
        let own = CallSignalPayload(kind: .offer, callID: "c1", sdp: sdp(myFP), dtlsFingerprint: myFP, ceiling: .balanced)
        await r.runner.ingest(.answered(callID: "c1", deviceID: "d1", payload: r.sealed(own, from: "bob/d1")))
        await r.runner.settled()
        #expect(r.media.calls.contains("acceptOffer"))
        #expect(r.runner.state?.phase == .connecting)
    }

    @Test func promotionAppliesThePeerCeilingAndResendsTheCallsVideo() {
        var (m, _) = started()
        _ = m.handle(.remote(pOffer(ceiling: .dataSaver), fromDeviceID: "d1"))
        _ = m.handle(.previewLocalAnswer(device: "d1", sdp(peerFP)))
        _ = m.handle(.remote(CallSignalPayload(kind: .previewStop, callID: "c1"), fromDeviceID: "d1"))
        let fx = answered(&m, "d1")
        let v = videoCalls(fx)
        #expect(v.count == 1 && v[0].0 != nil && v[0].1 <= .dataSaver)   // real tier, clamped to the peer's ceiling
    }

    @Test func theOfferAfterPromotionAppliesItsCeiling() {
        var (m, _) = started()
        _ = m.handle(.remote(pOffer(), fromDeviceID: "d1"))
        _ = m.handle(.previewLocalAnswer(device: "d1", sdp(peerFP)))
        _ = answered(&m, "d1")
        let offer = CallSignalPayload(kind: .offer, callID: "c1", sdp: sdp(myFP), dtlsFingerprint: myFP, ceiling: .dataSaver)
        let fx = m.handle(.remote(offer, fromDeviceID: "d1"))
        #expect(videoCalls(fx).allSatisfy { $0.1 <= .dataSaver })
        #expect(m.state?.effectiveMode ?? .high <= .dataSaver)
    }

    @Test func promotionWithTheCameraOffSendsNoVideo() {
        var (m, _) = started()
        _ = m.handle(.remote(pOffer(), fromDeviceID: "d1"))
        _ = m.handle(.previewLocalAnswer(device: "d1", sdp(peerFP)))
        _ = m.handle(.setVideo(false))
        let v = videoCalls(answered(&m, "d1"))
        #expect(v.count == 1 && v[0].0 == nil)
    }

    @Test func cameraOffWhileRingingSendsNoPreviewVideoAndALaterOfferStaysOff() {
        var (m, _) = started()
        _ = m.handle(.setVideo(false))
        let fx = m.handle(.remote(pOffer(), fromDeviceID: "d1"))
        #expect(fx.contains(where: { if case .previewAccept = $0 { true } else { false } }))
        #expect(!fx.contains(.previewVideo(device: "d1", on: true)))
    }

    @Test func cameraOffMidPreviewStopsEveryPreviewButNotOnesTheCalleeStopped() {
        var (m, _) = started()
        for d in ["d1", "d2", "d3"] { _ = m.handle(.remote(pOffer(), fromDeviceID: d)) }
        _ = m.handle(.remote(CallSignalPayload(kind: .previewStop, callID: "c1"), fromDeviceID: "d3"))
        let off = m.handle(.setVideo(false))
        #expect(off.contains(.previewVideo(device: "d1", on: false)) && off.contains(.previewVideo(device: "d2", on: false)))
        #expect(!off.contains(.previewVideo(device: "d3", on: false)))   // it already asked to stop
    }
}
