import Foundation
import AppCore
#if canImport(os)
import os
#endif

/// The call state machine: inputs in, effects out, no I/O. Caller and callee paths.
public struct CallSessionMachine: Sendable {
    /// Caps for what a peer can make us buffer before a call is answered.
    static let maxEarlyDevices = 8
    static let maxEarlyCandidatesPerDevice = 64
    static let maxPendingLocalCandidates = 64
    /// Early video: how many callee devices the caller streams a preview to at once.
    static let maxPreviewDevices = 4

    public private(set) var state: CallState?

    #if canImport(os)
    private static let logger = Logger(subsystem: "app.messenger", category: "calls")
    #endif
    private static func log(_ message: String) {
        #if canImport(os)
        logger.info("\(message, privacy: .public)")
        #endif
    }

    private var context: CallContext
    private let clock: Clock

    private var callID = ""
    private var outgoing = true
    public var isOutgoing: Bool { outgoing }
    private var adaptor = QualityAdaptor(ceiling: .ultraLow, videoWanted: false)
    private var reconnect = ReconnectPolicy(isCaller: true)
    private var escalation = RelayEscalation()
    private var peerCeiling: DataMode?

    private var answeringDevice: String?
    private var remoteDescriptionSet = false
    private var pinnedFingerprint: String?
    private var renegotiateOutstanding = false
    private var answerSent = false
    private var answerRequested = false          // callee: the user answered
    private var localOfferSDP: String?            // callee: our prewarmed offer
    private var pendingRenegotiateSince: Date?   // callee: accepted a renegotiate offer, owe the answer
    private var outstandingSince: Date?           // caller: our restart offer is out, answer not yet accepted
    private var lastHonouredRequest: Date?        // caller: last restart request we acted on
    /// Restarts are coalesced: one in flight at a time, and a peer's requests are honoured at most once per window.
    private static let restartWindow = ReconnectPolicy.retryEvery
    private static let staleAnswerAfter: TimeInterval = 10
    /// The server ends an unanswered ring as `missed` after 45 s; a caller waits that long plus a grace period.
    static let serverRingLimit: TimeInterval = 45
    static let ringGrace: TimeInterval = 5
    static let ringDeadline: TimeInterval = serverRingLimit + ringGrace
    /// From `call.answered` (caller) or the user's answer (callee) until the call is active.
    static let setupDeadline: TimeInterval = 30
    private var videoStartsOff = false
    /// The send profile the current remote description was munged with; a change of ptime, FEC or DTX needs a renegotiation.
    private var negotiatedSend: AudioProfile?
    private var pendingLocalCandidates: [IceCandidate] = []
    /// Remote candidates received before we can use them, by sending device.
    private var earlyRemoteCandidates: [String: [IceCandidate]] = [:]
    private var activeSince: Date?
    private var ringingSince: Date?   // when the ring went out (caller) or came in (callee)
    private var setupSince: Date?     // caller: call.answered; callee: the user answered
    private var everActive = false
    private var lastSentMode: DataMode?
    private var lastSentTier: VideoTier?
    private var lastSentCeiling: DataMode?   // the ceiling the media layer last got with a `.setVideo`

    // Early video (docs/protocol/calls.md "Early video").
    private struct PreviewPeer {
        var fingerprint: String
        var answerSent = false
        var pending: [IceCandidate] = []   // our candidates before the previewAnswer went out
        var iceUp = false
        var stopped = false               // the callee sent previewStop: never turn its video back on
        var ceiling: DataMode?            // its data ceiling, applied if it becomes the call
    }
    private var previews: [String: PreviewPeer] = [:]   // caller: one connection per callee device
    private var promotedDevice: String?                 // caller: the preview connection that became the call
    private var ringOfferedPreview = false              // caller: our ring carried `preview`
    private var ringHadPreview = false                  // callee: the ring carried `preview`
    private var previewSent = false                     // callee: we sent a previewOffer
    private var previewStopped = false                  // callee: we sent a previewStop (never resumes)
    private var previewIceUp = false                    // callee: the preview connection is connected

    public init(context: CallContext, clock: Clock) {
        self.context = context
        self.clock = clock
    }

    public mutating func handle(_ input: CallInput) -> [CallEffect] {
        switch input {
        case .start(let contact, let video, let id): return start(contact, video, id)
        case .incoming(let id, let contact, let device, let ring): return incoming(id, contact, device, ring)
        case .answer(let video): return answer(video)
        case .decline: return decline()
        case .hangup: return hangup()
        case .setPreference(let p): return setPreference(p)
        case .setVideo(let on): return setVideo(on)
        case .setMuted(let on): return live { $0.isMuted = on }.map { $0 + [.setMuted(on)] } ?? []
        case .setSpeaker(let on): return live { $0.isSpeakerOn = on } ?? []
        case .server(let e): return server(e)
        case .remote(let p, let device, let credentialDevice):
            // docs/protocol/calls.md check 2: the device in the MLS credential must be the frame's device.
            if let credentialDevice, credentialDevice != device { return [] }
            return remote(p, device)
        case .remoteRejected(_, let device):
            guard let answering = answeringDevice, device == answering else { return [] }
            return end(.failed, notifyServer: true)
        case .media(let e): return media(e)
        case .previewMedia(let device, let e): return previewMedia(device, e)
        case .previewLocalAnswer(let device, let sdp): return previewLocalAnswer(device, sdp)
        case .previewFailed(let device):
            if device != promotedDevice { previews[device] = nil }   // the device takes the normal path if it answers
            return []
        case .localOffer(let sdp): return localOffer(sdp)
        case .localAnswer(let sdp): return localAnswer(sdp)
        case .stats(let s): return stats(s)
        case .localFailure: return localFailure()
        case .pathChanged: return reconnectActions(reconnect.pathChanged(at: clock.now))
        case .tick: return tick()
        case .contextChanged(let c): return contextChanged(c)
        case .relayAvailable(let on): escalation.setRelayAvailable(on); return []
        }
    }

    // MARK: - Inputs

    private var ownCeiling: DataMode {
        DataModePolicy.ceiling(server: context.server, settings: context.settings.call, network: context.network,
                               inCall: state?.inCallPreference)
    }
    private var effectiveCeiling: DataMode { min(ownCeiling, peerCeiling ?? .high) }

    private mutating func start(_ contact: Contact, _ video: Bool, _ id: String) -> [CallEffect] {
        if let s = state, !s.isEnded { return [] }
        resetCall(id, outgoing: true)
        ringingSince = clock.now

        let ceiling = ownCeiling
        let videoOn = video && !VideoLadder.startsOff(ceiling: ceiling, network: context.network, settings: context.settings.call)
        Self.log("start: isVideoCall=\(video) videoStartsOff=\(video && !videoOn) tier=\(String(describing: videoOn ? VideoLadder.allowed(ceiling: ceiling) : nil))")
        adaptor = QualityAdaptor(ceiling: ceiling, videoWanted: videoOn)
        lastSentMode = adaptor.currentMode
        lastSentTier = adaptor.currentTier
        state = CallState(contact: contact, phase: .ringing, isVideoCall: video, isVideoOn: videoOn,
                          isSpeakerOn: video, effectiveMode: ceiling, network: context.network)
        let policy = RelayDecision.policy(context.settings.ipHiding, isContact: context.isContact)
        // Early video: only a video call that really starts with video, to a saved contact, with the setting on.
        ringOfferedPreview = video && videoOn && context.isSavedContact && context.settings.showVideoBeforeAnswering
        // Ring first: the invite goes out as soon as the call id exists. The runner sends it alongside the media setup
        // (TURN fetch, peer connection, camera) and not behind it; ICE candidates still wait for the peer connection.
        var fx: [CallEffect] = [
            .sendInvite(CallSignalPayload(kind: .ring, callID: id, video: video, ceiling: ceiling,
                                          preview: ringOfferedPreview ? true : nil)),
        ]
        // The camera starts at once, before the peer connection exists (the runner opens the media session first and
        // fetches the TURN servers in the background), so the caller sees their own picture at the tap. Nothing is
        // sent: no offer exists yet (the callee makes it), and `closeMedia` stops the capture if the call ends unanswered.
        if let tier = adaptor.currentTier {
            fx.append(.setVideo(tier, ceiling: effectiveCeiling))   // lastSentCeiling stays nil: the first sync re-sends
        }
        fx += [
            .configureMedia(policy: policy, video: video),
            .setNoiseSuppression(context.settings.noiseSuppression),
            .publish(state),
        ]
        return fx
    }

    private mutating func resetCall(_ id: String, outgoing isOutgoing: Bool) {
        callID = id
        outgoing = isOutgoing
        peerCeiling = nil
        answeringDevice = nil; remoteDescriptionSet = false; answerSent = false
        answerRequested = false; localOfferSDP = nil; pendingRenegotiateSince = nil
        outstandingSince = nil; lastHonouredRequest = nil; negotiatedSend = nil
        pinnedFingerprint = nil; renegotiateOutstanding = false
        pendingLocalCandidates = []; earlyRemoteCandidates = [:]
        activeSince = nil; ringingSince = nil; setupSince = nil
        everActive = false; lastSentMode = nil; lastSentTier = nil; lastSentCeiling = nil
        reconnect = ReconnectPolicy(isCaller: isOutgoing)
        escalation = RelayEscalation()
        previews = [:]; promotedDevice = nil; ringOfferedPreview = false
        ringHadPreview = false; previewSent = false; previewStopped = false; previewIceUp = false
    }

    private mutating func incoming(_ id: String, _ contact: Contact, _ device: String, _ ring: CallSignalPayload) -> [CallEffect] {
        if let s = state, !s.isEnded { return [] }
        guard ring.kind == .ring, ring.callID == id else { return [] }
        resetCall(id, outgoing: false)
        ringingSince = clock.now
        answeringDevice = device              // the exchange is bound to the caller's device from the ring
        peerCeiling = ring.ceiling
        ringHadPreview = ring.preview == true
        let video = ring.video ?? false
        let ceiling = ownCeiling
        // The camera start depends on this device only; the quality ceiling below still uses both sides.
        videoStartsOff = VideoLadder.startsOff(ceiling: ownCeiling, network: context.network, settings: context.settings.call)
        adaptor = QualityAdaptor(ceiling: effectiveCeiling, videoWanted: false)
        lastSentMode = adaptor.currentMode
        lastSentTier = nil
        state = CallState(contact: contact, phase: .incoming, isVideoCall: video, isVideoOn: false,
                          effectiveMode: adaptor.currentMode, network: context.network)
        let policy = RelayDecision.policy(context.settings.ipHiding, isContact: context.isContact)
        return [
            .configureMedia(policy: policy, video: video && !videoStartsOff),
            .setNoiseSuppression(context.settings.noiseSuppression),
            .makeOffer(receive: .for(ceiling), iceRestart: false),
            .publish(state),
        ]
    }

    private mutating func answer(_ video: Bool) -> [CallEffect] {
        guard isLive, !outgoing, state?.phase == .incoming, !answerRequested else { return [] }
        answerRequested = true
        setupSince = clock.now
        let on = video && (state?.isVideoCall ?? false) && !videoStartsOff
        adaptor = QualityAdaptor(ceiling: effectiveCeiling, videoWanted: on)   // fresh start with the answer's video choice
        let tier = adaptor.currentTier
        // lastSentTier stays nil (set at ring) so syncMedia below emits .setVideo and the camera starts.
        Self.log("answer: isVideoCall=\(state?.isVideoCall ?? false) videoStartsOff=\(videoStartsOff) tier=\(String(describing: tier))")
        update { $0.phase = .connecting; $0.isVideoOn = tier != nil; $0.isVideoWanted = on; $0.isSpeakerOn = on }
        var fx: [CallEffect] = []
        if let sdp = localOfferSDP { fx += sendAnswer(sdp) }
        guard isLive else { return fx }
        // Nothing was captured or played before this point: open the microphone and the other side's audio now.
        fx.append(.openAudio)
        update { $0.isPreviewing = false }
        if remoteDescriptionSet, previewIceUp {
            // The preview connection is already negotiated: no answer to wait for.
            markActive()
            update { $0.phase = .active }
        }
        fx += syncMedia()   // the callee's video choice is made now (camera starts on a normal answer too)
        fx.append(.publish(state))
        return fx
    }

    private mutating func decline() -> [CallEffect] {
        guard isLive, !outgoing, state?.phase == .incoming else { return [] }
        return [.sendDecline] + end(.declined, notifyServer: false)
    }

    /// Callee: sends our prewarmed offer, then the candidates gathered while ringing.
    private mutating func sendAnswer(_ sdp: String) -> [CallEffect] {
        guard let fingerprint = SDPMunger.fingerprint(in: sdp) else { return end(.failed, notifyServer: true) }
        answerSent = true
        var fx: [CallEffect] = [.sendAnswer(CallSignalPayload(kind: .offer, callID: callID, sdp: sdp,
                                                             dtlsFingerprint: fingerprint, ceiling: ownCeiling))]
        for c in pendingLocalCandidates { fx.append(.sendSignal(CallSignalPayload(kind: .candidate, callID: callID, candidate: c))) }
        pendingLocalCandidates = []
        return fx
    }

    private mutating func bufferEarly(_ c: IceCandidate, from device: String) {
        if earlyRemoteCandidates[device] == nil, earlyRemoteCandidates.count >= Self.maxEarlyDevices { return }
        if (earlyRemoteCandidates[device]?.count ?? 0) >= Self.maxEarlyCandidatesPerDevice { return }
        earlyRemoteCandidates[device, default: []].append(c)
    }

    private mutating func server(_ e: CallServerEvent) -> [CallEffect] {
        switch e {
        case .answered(let id, let device, _):
            guard outgoing, id == callID, isLive, answeringDevice == nil else { return [] }
            answeringDevice = device
            setupSince = clock.now
            // Keep only the answering device's buffered candidates.
            earlyRemoteCandidates = earlyRemoteCandidates.filter { $0.key == device }
            // Early video: every other preview closes at once; the answering device's keeps going when it has one.
            var fx: [CallEffect] = []
            for other in previews.keys.sorted() where other != device || !(previews[device]?.answerSent ?? false) {
                fx.append(.previewClose(device: other))
                previews[other] = nil
            }
            if let peer = previews[device], peer.answerSent {
                if let c = peer.ceiling { setPeerCeiling(c) }
                fx.append(.previewPromote(device: device))
                promotedDevice = device
                remoteDescriptionSet = true
                answerSent = true   // the previewAnswer is our answer
                pinnedFingerprint = peer.fingerprint
                negotiatedSend = .for(.balanced)   // what the preview connection was negotiated with
                update { $0.phase = .connecting }
                if peer.iceUp {
                    markActive()
                    update { $0.phase = .active }
                }
            }
            fx.append(.openAudio)   // never before call.answered
            if promotedDevice != nil {
                // The preview connection sent video at 180p (or none, or had been stopped): send the call's real video now.
                let tier = adaptor.currentTier
                lastSentTier = tier
                lastSentCeiling = effectiveCeiling
                fx.append(.setVideo(tier, ceiling: effectiveCeiling))
                fx += syncMedia()
                fx.append(.publish(state))
            }
            return fx
        case .ended(let id, let reason):
            guard id == callID, isLive else { return [] }
            return end(Self.reason(reason), notifyServer: false)
        case .ringing(let id):
            // A notice only: the label changes, nothing else. Before the answer, for this call, once.
            guard outgoing, id == callID, isLive, answeringDevice == nil,
                  state?.phase == .ringing, state?.peerRinging == false else { return [] }
            return live { $0.peerRinging = true } ?? []
        case .ring, .signal:
            return []   // payloads reach the machine as `.remote` after the engine opens them
        }
    }

    private mutating func remote(_ p: CallSignalPayload, _ device: String) -> [CallEffect] {
        guard p.callID == callID, isLive else { return [] }
        switch p.kind {
        case .candidate:
            guard let c = p.candidate else { return [] }
            // Early video: a caller candidate addressed to another callee device is not ours.
            if !outgoing, let to = p.toDeviceID, to != context.deviceID { return [] }
            guard let answering = answeringDevice else {
                if previews[device] != nil { return [.previewAddCandidate(device: device, c)] }
                bufferEarly(c, from: device)   // before call.answered: per device, capped
                return []
            }
            guard device == answering else { return [] }
            if remoteDescriptionSet { return [.addCandidate(c)] }
            bufferEarly(c, from: answering)
            return []
        case .offer:
            if outgoing, promotedDevice != nil, device == answeringDevice {
                // The answering device's preview connection is already the call: this offer must be the one it made.
                guard FingerprintCheck.isValid(sdp: p.sdp, claimed: p.dtlsFingerprint, pinned: pinnedFingerprint, requirePin: true) else {
                    return end(.failed, notifyServer: true)
                }
                if let c = p.ceiling { setPeerCeiling(c) }
                let tier = adaptor.currentTier
                lastSentTier = tier
                lastSentCeiling = effectiveCeiling
                return [.setVideo(tier, ceiling: effectiveCeiling), .publish(state)]
            }
            guard outgoing, let answering = answeringDevice, !remoteDescriptionSet, device == answering else { return [] }
            guard let sdp = p.sdp, let claimed = p.dtlsFingerprint,
                  FingerprintCheck.isValid(sdp: sdp, claimed: claimed) else {
                return end(.failed, notifyServer: true)
            }
            if let c = p.ceiling { setPeerCeiling(c) }
            remoteDescriptionSet = true
            pinnedFingerprint = claimed
            negotiatedSend = .for(state?.effectiveMode ?? ownCeiling)
            var fx: [CallEffect] = [.acceptOffer(sdp: sdp, send: .for(state?.effectiveMode ?? ownCeiling),
                                                receive: .for(ownCeiling))]
            for c in earlyRemoteCandidates.removeValue(forKey: answering) ?? [] { fx.append(.addCandidate(c)) }
            update { $0.phase = .connecting }
            fx += syncMedia()   // the peer's ceiling may be lower than ours: clamp video now
            fx.append(.publish(state))
            return fx
        case .answer:
            // Bound to the caller's device from the ring (WebSocket frame, or the push's MLS credential). An empty
            // device binds to nothing.
            guard !outgoing, answerSent, !remoteDescriptionSet, let bound = answeringDevice, !bound.isEmpty,
                  device == bound else { return [] }
            guard let sdp = p.sdp, let claimed = p.dtlsFingerprint, FingerprintCheck.isValid(sdp: sdp, claimed: claimed) else {
                return end(.failed, notifyServer: true)
            }
            let answering = device
            answeringDevice = device
            if let c = p.ceiling { setPeerCeiling(c) }
            remoteDescriptionSet = true
            pinnedFingerprint = claimed
            negotiatedSend = .for(state?.effectiveMode ?? ownCeiling)
            var fx: [CallEffect] = [.acceptAnswer(sdp: sdp, send: .for(state?.effectiveMode ?? ownCeiling))]
            for c in earlyRemoteCandidates.removeValue(forKey: answering) ?? [] { fx.append(.addCandidate(c)) }
            fx += syncMedia()   // the peer's ceiling may be lower than ours: clamp video now
            fx.append(.publish(state))
            return fx
        case .previewOffer:
            return previewOffer(p, device)
        case .previewAnswer:
            return previewAnswerReceived(p, device)
        case .previewStop:
            guard outgoing, answeringDevice == nil, previews[device] != nil else { return [] }
            previews[device]?.stopped = true
            return [.previewVideo(device: device, on: false)]
        case .renegotiate:
            guard device == answeringDevice, remoteDescriptionSet, answerSent else { return [] }
            // `renegotiate` without an SDP is a restart REQUEST from the callee: only the caller acts on it, and it
            // answers with its own ICE-restart offer. `renegotiate` with an SDP is an OFFER (mode change or restart).
            guard let sdp = p.sdp else {
                guard outgoing else { return [] }
                let now = clock.now
                // Never start our own offer while we still owe an answer (have-remote-offer).
                if let since = pendingRenegotiateSince, now.timeIntervalSince(since) < Self.staleAnswerAfter { return [] }
                if renegotiateOutstanding, let since = outstandingSince, now.timeIntervalSince(since) < Self.restartWindow { return [] }
                if let last = lastHonouredRequest, now.timeIntervalSince(last) < Self.restartWindow { return [] }
                lastHonouredRequest = now
                renegotiateOutstanding = true
                outstandingSince = now
                return [.makeOffer(receive: .for(ownCeiling), iceRestart: true)]
            }
            let now = clock.now
            // One offer to answer at a time: a second one before we answered the first is not accepted.
            if let since = pendingRenegotiateSince, now.timeIntervalSince(since) < Self.staleAnswerAfter { return [] }
            guard FingerprintCheck.isValid(sdp: sdp, claimed: p.dtlsFingerprint, pinned: pinnedFingerprint, requirePin: true) else {
                return end(.failed, notifyServer: true)
            }
            var fx: [CallEffect] = []
            if renegotiateOutstanding {
                // Glare: the caller's offer wins. The caller ignores the callee's offer while its own is fresh;
                // the callee (or a caller whose offer went stale) rolls its own offer back first.
                // DEVIATION (owner to confirm): the plan only has the callee roll back. A caller rolls back too when
                // its own offer is stale (>= restartWindow with no answer), so a lost answer cannot block the peer's
                // offer forever. A fresh caller offer still always wins.
                let fresh = outstandingSince.map { now.timeIntervalSince($0) < Self.restartWindow } ?? false
                if outgoing && fresh { return [] }
                fx.append(.rollback)
                renegotiateOutstanding = false
                outstandingSince = nil
            }
            if let c = p.ceiling { setPeerCeiling(c) }
            pendingRenegotiateSince = now
            let send = AudioProfile.for(state?.effectiveMode ?? ownCeiling)
            negotiatedSend = send
            fx.append(.acceptOffer(sdp: sdp, send: send, receive: .for(ownCeiling)))
            return fx + syncMedia()
        case .renegotiateAnswer:
            guard device == answeringDevice, remoteDescriptionSet, renegotiateOutstanding, let sdp = p.sdp else { return [] }
            // The fingerprint must match the SDP and the one pinned from the original offer or answer.
            guard FingerprintCheck.isValid(sdp: sdp, claimed: p.dtlsFingerprint, pinned: pinnedFingerprint, requirePin: true) else {
                return end(.failed, notifyServer: true)
            }
            renegotiateOutstanding = false
            outstandingSince = nil
            let send = AudioProfile.for(state?.effectiveMode ?? ownCeiling)
            negotiatedSend = send
            return [.acceptAnswer(sdp: sdp, send: send)]
        case .modeChange:
            guard device == answeringDevice else { return [] }
            if let c = p.ceiling { setPeerCeiling(c) }
            return syncMedia() + [.publish(state)] + renegotiationIfNeeded()
        case .ring:
            return []
        }
    }

    private mutating func localAnswer(_ sdp: String) -> [CallEffect] {
        if pendingRenegotiateSince != nil {
            guard isLive else { return [] }
            pendingRenegotiateSince = nil
            guard let fingerprint = SDPMunger.fingerprint(in: sdp) else { return end(.failed, notifyServer: true) }
            return [.sendSignal(CallSignalPayload(kind: .renegotiateAnswer, callID: callID, sdp: sdp,
                                                  dtlsFingerprint: fingerprint, ceiling: ownCeiling))]
        }
        guard outgoing, isLive, remoteDescriptionSet, !answerSent else { return [] }
        answerSent = true
        var fx: [CallEffect] = [.sendSignal(CallSignalPayload(
            kind: .answer, callID: callID, sdp: sdp, dtlsFingerprint: SDPMunger.fingerprint(in: sdp), ceiling: ownCeiling))]
        for c in pendingLocalCandidates { fx.append(.sendSignal(CallSignalPayload(kind: .candidate, callID: callID, candidate: c))) }
        pendingLocalCandidates = []
        return fx
    }

    private mutating func localOffer(_ sdp: String) -> [CallEffect] {
        if !outgoing, !answerSent {
            // Callee: our prewarmed offer. It goes out only once the user answers.
            guard isLive, localOfferSDP == nil else { return [] }
            localOfferSDP = sdp
            return answerRequested ? sendAnswer(sdp) + [.publish(state)] : previewOfferEffects()
        }
        // After the answer, either side: an offer we asked for (ICE restart or mode change).
        guard isLive, answerSent, renegotiateOutstanding else { return [] }
        guard let fingerprint = SDPMunger.fingerprint(in: sdp) else { return end(.failed, notifyServer: true) }
        return [.sendSignal(CallSignalPayload(kind: .renegotiate, callID: callID, sdp: sdp,
                                              dtlsFingerprint: fingerprint, ceiling: ownCeiling))]
    }

    private mutating func media(_ e: MediaEvent) -> [CallEffect] {
        guard isLive else { return [] }
        switch e {
        case .localCandidate(let c):
            if answerSent || previewSent { return [.sendSignal(CallSignalPayload(kind: .candidate, callID: callID, candidate: c))] }
            if pendingLocalCandidates.count < Self.maxPendingLocalCandidates { pendingLocalCandidates.append(c) }
            return []
        case .remoteVideo:
            return []
        case .iceState(let s):
            if !outgoing, state?.phase == .incoming {
                // Early video: the preview connection. Losing it never fails or restarts a call that is only ringing.
                previewIceUp = s == .connected || s == .completed
                return []
            }
            let actions = reconnect.ice(s, at: clock.now)
            var fx = reconnectActions(actions)
            if (s == .connected || s == .completed), state?.phase == .connecting || state?.phase == .ringing {
                markActive()
                update { $0.phase = .active }
                fx.append(.publish(state))
            }
            return fx
        }
    }

    /// A restart during a reconnect counts as an attempt; a path change while connected does not.
    private mutating func relayOnlyBeforeRestart() -> [CallEffect] {
        guard state?.phase == .reconnecting, let n = escalation.restartStarted() else { return [] }
        return [.setRelayOnly(attempt: n)]
    }

    private mutating func reconnectActions(_ actions: [ReconnectAction]) -> [CallEffect] {
        guard isLive else { return [] }
        var fx: [CallEffect] = []
        for a in actions {
            switch a {
            case .showReconnecting:
                update { $0.phase = .reconnecting; $0.banner = .reconnecting }
                fx.append(.publish(state))
            case .restartIce:
                let now = clock.now
                // Never start our own offer while we still owe an answer (have-remote-offer).
                if let since = pendingRenegotiateSince, now.timeIntervalSince(since) < Self.staleAnswerAfter { break }
                if renegotiateOutstanding, let since = outstandingSince, now.timeIntervalSince(since) < Self.restartWindow { break }
                renegotiateOutstanding = true
                outstandingSince = now
                fx += relayOnlyBeforeRestart()
                fx.append(.makeOffer(receive: .for(ownCeiling), iceRestart: true))
            case .requestRestart:
                if let since = pendingRenegotiateSince, clock.now.timeIntervalSince(since) < Self.staleAnswerAfter { break }
                fx += relayOnlyBeforeRestart()
                fx.append(.sendSignal(CallSignalPayload(kind: .renegotiate, callID: callID)))   // callee asks; no SDP
            case .recovered:
                escalation.recovered()
                markActive()
                update { $0.phase = .active; $0.banner = nil }
                fx.append(.publish(state))
            case .giveUp:
                update { $0.banner = .connectionLost }
                fx += end(.connectionLost, notifyServer: true)
            }
        }
        return fx
    }

    private mutating func tick() -> [CallEffect] {
        guard isLive else { return [] }
        var fx: [CallEffect] = []
        if let since = activeSince, state?.phase == .active || state?.phase == .reconnecting {
            let e = clock.now.timeIntervalSince(since)
            if e != state?.elapsed { update { $0.elapsed = e }; fx.append(.publish(state)) }
        }
        if let expired = deadline() { return fx + expired }
        fx += reconnectActions(reconnect.tick(at: clock.now))
        return fx
    }

    /// An unanswered ring (either side), or any call that is answered but never connects, ends here.
    private mutating func deadline() -> [CallEffect]? {
        let now = clock.now
        let phase = state?.phase
        if let setup = setupSince, phase == .ringing || phase == .connecting,
           now.timeIntervalSince(setup) >= Self.setupDeadline {
            return end(.failed, notifyServer: true)
        }
        guard let rang = ringingSince, now.timeIntervalSince(rang) >= Self.ringDeadline else { return nil }
        if outgoing, setupSince == nil, phase == .ringing {
            return end(.missed, notifyServer: true)   // cancels the ring
        }
        // A callee whose "call.ended missed" was lost gives up locally. The server owns the missed state: send nothing.
        if !outgoing, phase == .incoming {
            return end(.missed, notifyServer: false)
        }
        return nil
    }

    private static func logChange(_ c: TierChange?) { if let c { log(c.logLine) } }

    private mutating func stats(_ s: MediaStats) -> [CallEffect] {
        guard isLive, state?.phase == .active || state?.phase == .reconnecting else { return [] }
        let out = adaptor.ingest(s)
        if let change = out.change { Self.log(change.logLine) }
        update {
            $0.effectiveMode = out.mode
            $0.quality = out.quality
            $0.isVideoOn = out.video != nil
            if $0.phase != .reconnecting { $0.banner = out.banner }
            $0.bytesUsed = s.wireBytesSent + s.wireBytesReceived
        }
        var fx = syncMedia()
        fx.append(.publish(state))
        return fx + renegotiationIfNeeded()
    }

    /// Instant media changes: bitrate and video tier follow the adaptor without renegotiation.
    private mutating func syncMedia() -> [CallEffect] {
        var fx: [CallEffect] = []
        let mode = adaptor.currentMode, tier = adaptor.currentTier
        if mode != lastSentMode {
            lastSentMode = mode
            fx.append(.setAudioMaxBitrate(AudioProfile.for(mode).maxAverageBitrate))
        }
        // The media layer clamps the tier to the ceiling it is given, so a ceiling change re-sends a running tier.
        let ceiling = effectiveCeiling
        if tier != lastSentTier || (tier != nil && ceiling != lastSentCeiling) {
            lastSentTier = tier
            lastSentCeiling = ceiling
            fx.append(.setVideo(tier, ceiling: ceiling))
        }
        return fx
    }

    /// A change of my send ptime, FEC or DTX needs a new offer; bitrate-only changes do not.
    private mutating func renegotiationIfNeeded() -> [CallEffect] {
        guard isLive, state?.phase == .active, remoteDescriptionSet, answerSent, let negotiated = negotiatedSend else { return [] }
        let want = AudioProfile.for(state?.effectiveMode ?? ownCeiling)
        guard want.ptime != negotiated.ptime || want.inbandFEC != negotiated.inbandFEC || want.dtx != negotiated.dtx else { return [] }
        let now = clock.now
        if renegotiateOutstanding, let since = outstandingSince, now.timeIntervalSince(since) < Self.restartWindow { return [] }
        if let since = pendingRenegotiateSince, now.timeIntervalSince(since) < Self.staleAnswerAfter { return [] }
        renegotiateOutstanding = true
        outstandingSince = now
        return [.makeOffer(receive: .for(ownCeiling), iceRestart: false)]
    }

    private func modeChangeSignal() -> [CallEffect] {
        guard answerSent else { return [] }   // before that, the ring/offer/answer ceiling already carries it
        return [.sendSignal(CallSignalPayload(kind: .modeChange, callID: callID, ceiling: ownCeiling))]
    }

    private mutating func setPreference(_ p: ModePreference) -> [CallEffect] {
        guard isLive else { return [] }
        let before = ownCeiling
        update { $0.inCallPreference = p }
        Self.logChange(adaptor.setCeiling(effectiveCeiling))
        let mode = adaptor.currentMode
        update { $0.effectiveMode = mode }
        var fx = syncMedia()
        if ownCeiling != before { fx += modeChangeSignal() }
        fx.append(.publish(state))
        return fx + renegotiationIfNeeded()
    }

    private mutating func setVideo(_ on: Bool) -> [CallEffect] {
        guard isLive else { return [] }
        Self.logChange(adaptor.setVideoWanted(on))
        let tier = adaptor.currentTier
        let mode = adaptor.currentMode
        update { $0.isVideoOn = tier != nil; $0.isVideoWanted = on; $0.effectiveMode = mode; $0.videoTurnedOffByPerson = !on }
        // syncMedia sends the audio bitrate for a changed mode; the video effect always goes out, as before.
        var fx = syncMedia()
        if !fx.contains(where: { if case .setVideo = $0 { true } else { false } }) {
            lastSentTier = tier
            lastSentCeiling = effectiveCeiling
            fx.append(.setVideo(tier, ceiling: effectiveCeiling))
        }
        fx.append(.publish(state))
        // Early video: every preview follows our camera, except the ones whose callee asked us to stop.
        if outgoing, answeringDevice == nil {
            for d in previews.keys.sorted() where !(previews[d]?.stopped ?? true) { fx.append(.previewVideo(device: d, on: tier != nil)) }
        }
        return fx
    }

    private mutating func contextChanged(_ c: CallContext) -> [CallEffect] {
        let before = ownCeiling
        context = c
        guard isLive else { return [] }
        Self.logChange(adaptor.setCeiling(effectiveCeiling))
        let mode = adaptor.currentMode
        update { $0.network = c.network; $0.effectiveMode = mode }
        var fx = syncMedia()
        if ownCeiling != before { fx += modeChangeSignal() }
        fx.append(.publish(state))
        return fx + renegotiationIfNeeded() + previewTransition()
    }

    /// A ringing callee failing on its own must not decline: that would end the call on the caller and every
    /// other device. Once answered, or when calling, the peer is told.
    private mutating func localFailure() -> [CallEffect] {
        guard isLive else { return [] }
        let ringingCallee = !outgoing && state?.phase == .incoming
        return end(.failed, notifyServer: !ringingCallee)
    }

    private mutating func hangup() -> [CallEffect] {
        guard isLive else { return [] }
        if !outgoing, state?.phase == .incoming { return decline() }
        return end(.hungUp, notifyServer: true)
    }

    // MARK: - Early video

    /// Callee: every condition for showing the caller's video before Accept holds right now.
    private var previewAllowed: Bool {
        !outgoing && state?.phase == .incoming && !answerRequested && ringHadPreview && (state?.isVideoCall ?? false)
            && context.settings.showVideoBeforeAnswering && context.isSavedContact && context.canShowPreview
    }

    /// Callee: the ringing acknowledgement. It carries the offer we prepared while ringing and the candidates gathered
    /// so far; the same SDP goes out again with `call.answer` on Accept.
    private mutating func previewOfferEffects() -> [CallEffect] {
        guard isLive, previewAllowed, !previewSent, !previewStopped, let sdp = localOfferSDP,
              let fingerprint = SDPMunger.fingerprint(in: sdp) else { return [] }
        previewSent = true
        var fx: [CallEffect] = [.sendSignal(CallSignalPayload(kind: .previewOffer, callID: callID, sdp: sdp,
                                                             dtlsFingerprint: fingerprint, ceiling: ownCeiling))]
        for c in pendingLocalCandidates { fx.append(.sendSignal(CallSignalPayload(kind: .candidate, callID: callID, candidate: c))) }
        pendingLocalCandidates = []
        return fx
    }

    /// Callee: the device became able to show the preview (offer now), or unable (stop; it does not resume,
    /// because the caller has already detached its video).
    private mutating func previewTransition() -> [CallEffect] {
        guard isLive, !outgoing, state?.phase == .incoming, !answerRequested else { return [] }
        if previewAllowed { return previewOfferEffects() }
        guard previewSent, !previewStopped else { return [] }
        previewStopped = true
        update { $0.isPreviewing = false }
        return [.sendSignal(CallSignalPayload(kind: .previewStop, callID: callID)), .publish(state)]
    }

    /// Callee: the caller's answer to our `previewOffer`, addressed to this device.
    private mutating func previewAnswerReceived(_ p: CallSignalPayload, _ device: String) -> [CallEffect] {
        guard !outgoing, previewSent, !remoteDescriptionSet, let bound = answeringDevice, !bound.isEmpty, device == bound,
              !context.deviceID.isEmpty, p.toDeviceID == context.deviceID else { return [] }
        guard let sdp = p.sdp, let claimed = p.dtlsFingerprint, FingerprintCheck.isValid(sdp: sdp, claimed: claimed) else {
            return end(.failed, notifyServer: true)
        }
        if let c = p.ceiling { setPeerCeiling(c) }
        remoteDescriptionSet = true
        pinnedFingerprint = claimed
        negotiatedSend = .for(state?.effectiveMode ?? ownCeiling)
        var fx: [CallEffect] = [.acceptAnswer(sdp: sdp, send: .for(state?.effectiveMode ?? ownCeiling))]
        for c in earlyRemoteCandidates.removeValue(forKey: device) ?? [] { fx.append(.addCandidate(c)) }
        if answerRequested {
            fx += syncMedia()   // accepted while the answer was on its way: this is the normal answer now
        } else if !previewStopped {
            update { $0.isPreviewing = true }
        }
        fx.append(.publish(state))
        return fx
    }

    /// Caller: a callee device's `previewOffer`. Each gets its own connection, up to `maxPreviewDevices`.
    private mutating func previewOffer(_ p: CallSignalPayload, _ device: String) -> [CallEffect] {
        guard outgoing, ringOfferedPreview, answeringDevice == nil, !device.isEmpty, previews[device] == nil,
              previews.count < Self.maxPreviewDevices else { return [] }
        guard let sdp = p.sdp, let claimed = p.dtlsFingerprint, FingerprintCheck.isValid(sdp: sdp, claimed: claimed) else {
            return end(.failed, notifyServer: true)
        }
        previews[device] = PreviewPeer(fingerprint: claimed, ceiling: p.ceiling)
        var fx: [CallEffect] = [.previewAccept(device: device, sdp: sdp)]
        for c in earlyRemoteCandidates.removeValue(forKey: device) ?? [] { fx.append(.previewAddCandidate(device: device, c)) }
        // Video only; audio opens after call.answered. Nothing is sent while our camera is off.
        if adaptor.currentTier != nil { fx.append(.previewVideo(device: device, on: true)) }
        return fx
    }

    /// Caller: our answer to one device's preview offer, addressed to that device.
    private mutating func previewLocalAnswer(_ device: String, _ sdp: String) -> [CallEffect] {
        guard outgoing, isLive, var peer = previews[device], !peer.answerSent,
              answeringDevice == nil || device == promotedDevice,
              let fingerprint = SDPMunger.fingerprint(in: sdp) else { return [] }
        peer.answerSent = true
        var fx: [CallEffect] = [.sendSignal(CallSignalPayload(kind: .previewAnswer, callID: callID, sdp: sdp,
                                                             dtlsFingerprint: fingerprint, ceiling: ownCeiling, toDeviceID: device))]
        for c in peer.pending {
            fx.append(.sendSignal(CallSignalPayload(kind: .candidate, callID: callID, candidate: c, toDeviceID: device)))
        }
        peer.pending = []
        previews[device] = peer
        return fx
    }

    /// Caller: an event from one preview connection. Once a connection is promoted its events are the call's own.
    /// A preview that fails to connect never fails the call.
    private mutating func previewMedia(_ device: String, _ e: MediaEvent) -> [CallEffect] {
        guard outgoing, isLive else { return [] }
        if device == promotedDevice { return media(e) }
        guard var peer = previews[device] else { return [] }
        switch e {
        case .localCandidate(let c):
            if peer.answerSent {
                return [.sendSignal(CallSignalPayload(kind: .candidate, callID: callID, candidate: c, toDeviceID: device))]
            }
            if peer.pending.count < Self.maxPendingLocalCandidates { peer.pending.append(c) }
        case .iceState(let s):
            peer.iceUp = s == .connected || s == .completed
        case .remoteVideo:
            break
        }
        previews[device] = peer
        return []
    }

    // MARK: - Helpers

    var hasBufferedState: Bool {
        !pendingLocalCandidates.isEmpty || !earlyRemoteCandidates.isEmpty || answeringDevice != nil
    }

    private var isLive: Bool { state.map { !$0.isEnded } ?? false }

    private mutating func setPeerCeiling(_ c: DataMode) {
        peerCeiling = c
        Self.logChange(adaptor.setCeiling(effectiveCeiling))
        let mode = adaptor.currentMode
        update { $0.effectiveMode = mode }
    }

    private mutating func markActive() {
        if !everActive { everActive = true; activeSince = clock.now }
    }

    private mutating func update(_ change: (inout CallState) -> Void) {
        guard var s = state else { return }
        change(&s)
        state = s
    }

    private mutating func live(_ change: (inout CallState) -> Void) -> [CallEffect]? {
        guard isLive else { return nil }
        update(change)
        return [.publish(state)]
    }

    private mutating func end(_ reason: CallEndReason, notifyServer: Bool) -> [CallEffect] {
        guard isLive, let s = state else { return [] }
        let duration = activeSince.map { clock.now.timeIntervalSince($0) } ?? 0
        let wasActive = everActive
        update {
            $0.phase = .ended(reason)
            if reason != .connectionLost { $0.banner = nil }
            if wasActive { $0.elapsed = duration }
        }
        let summary: CallSummary
        if everActive {
            summary = s.isVideoCall ? .video(duration: duration) : .audio(duration: duration)
        } else {
            summary = s.isVideoCall
                ? (outgoing ? .video(duration: 0) : .missedVideo)
                : (outgoing ? .audio(duration: 0) : .missedAudio)
        }
        pendingLocalCandidates = []
        earlyRemoteCandidates = [:]
        localOfferSDP = nil
        pendingRenegotiateSince = nil
        outstandingSince = nil
        lastHonouredRequest = nil
        answeringDevice = nil
        pinnedFingerprint = nil
        renegotiateOutstanding = false
        var fx: [CallEffect] = []
        if notifyServer { fx.append(.sendHangup) }
        // Early video: every connection that is not the call's own closes with it.
        for d in previews.keys.sorted() where d != promotedDevice { fx.append(.previewClose(device: d)) }
        previews = [:]; promotedDevice = nil
        update { $0.isPreviewing = false }
        fx.append(.closeMedia)
        if reason != .answeredElsewhere { fx.append(.recordHistory(summary, outgoing: outgoing)) }
        fx.append(.publish(state))
        return fx
    }

    private static func reason(_ server: String) -> CallEndReason {
        switch server {
        case "declined": .declined
        case "missed": .missed
        case "hangup": .hungUp
        case "answered_elsewhere": .answeredElsewhere
        default: .failed
        }
    }
}
