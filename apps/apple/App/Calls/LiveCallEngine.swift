import Foundation
import os
import AppCore
import CallCore
#if os(iOS)
import AVFoundation
import CallKit
import UIKit
#endif

/// What the call engine tells the device metrics.
enum CallMetricsEvent { case start, video, end }

/// The real call engine: one `CallRunner` (machine + effects) per call, WebSocket signaling in, ChatStore history out.
/// All decisions live in CallCore; this class connects them to the app, CallKit (iPhone) and the Mac ringer.
/// Owner review required (handles call payload sealing and the DTLS fingerprint path).
@MainActor
final class LiveCallEngine {
    private enum EarlyAction { case answer(video: Bool), end }

    private let chat: any ChatStore
    let signaling: any CallSignaling
    private let sealer: any CallSignalSealer
    private let clock: CallCore.Clock
    private let makeMedia: @MainActor () -> MediaSession
    private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "app", category: "calls")

    private var server: ServerPolicy
    private var settings: UserSettings
    private var network: NetworkType
    /// This device's ID: a preview answer addressed to another device is dropped.
    private let deviceID: String
    /// Early video: the incoming screen (iPhone) or banner (Mac) is on screen, the app is active and not locked.
    private var previewAvailable = false
    private var lastPreviewing = false

    private var runner: CallRunner?
    /// Tells the caller this device is ringing (once per call). Set by AppModel; nil in tests.
    var ringingReporter: RingingReporter?
    private var ringingTask: Task<Void, Never>?
    private var eventsTask: Task<Void, Never>?
    /// Whether the UI has been shown this call's state (an unanswered Mac ring stays out of the UI).
    private var shownToUI = false
    private var showsIncoming: Bool
    private var reportedConnected = false
    private var reportedFailure = false
    private var reportedMetricsEnd = false
    private var outgoing = false
    /// Bumped by every video-off, so a video-on parked behind the camera prompt does not undo it.
    private var videoAskGeneration = 0
    /// Answer or end taps that arrived before the engine knew the call (lower-cased server call ID).
    private var earlyActions: [String: EarlyAction] = [:]

    private(set) var state: CallState?
    var onChange: ((CallState?) -> Void)?
    /// Newest call stats, for the info sheet.
    var onStats: ((MediaStats?) -> Void)?
    /// A call was written to history: the chat list and call history should refresh.
    var onHistory: (() -> Void)?
    /// An incoming call's preview video started or stopped (the Mac banner grows while it shows).
    var onPreview: ((Bool) -> Void)?
    /// Device health metrics: the call became active (`start`), its camera changed (`video`) or it ended (`end`).
    /// The third value is the call's totals so far, given with `end` (the last stats the call had).
    var onMetrics: ((CallMetricsEvent, Bool, MetricCallTotals?) -> Void)?
    /// A call ended: its quality record (no one is named in it). See `CallQualityUploader`.
    var onQuality: ((CallQualityRecord) -> Void)?
    private var lastBusyCallID: String?
    /// The device is on wired Ethernet (Mac); only the call quality record tells it apart from Wi-Fi.
    var isWired = false
    private var metricsVideo = false
    private var lastStats: MediaStats?

    #if os(iOS)
    let audio = AudioSessionBridge()
    var callKit: CallKitController?
    var voip: VoIPPushCenter?
    /// Server call ID to the CallKit UUID that VoIP push made for it (push calls only).
    private var pushKitIDs: [String: UUID] = [:]
    private var endLatch = SystemEndLatch()
    /// Our camera was on in the last state seen, to notice the moment it turns on.
    private var sawVideoOn = false
    #else
    var ringer: MacRinger?
    #endif

    init(chat: any ChatStore, signaling: any CallSignaling, sealer: any CallSignalSealer,
         server: ServerPolicy, settings: UserSettings, network: NetworkType,
         deviceID: String = "",
         clock: CallCore.Clock = SystemClock(),
         makeMedia: @escaping @MainActor () -> MediaSession = { LiveMedia.make() }) {
        self.chat = chat; self.signaling = signaling; self.sealer = sealer
        self.server = server; self.settings = settings; self.network = network
        self.deviceID = deviceID
        self.clock = clock; self.makeMedia = makeMedia
        #if os(iOS)
        showsIncoming = true    // CallKit rings on iPhone; the call screen shows under it
        #else
        showsIncoming = false   // Mac: the banner and notification ring; the call window opens on answer
        #endif
        #if os(iOS)
        // After every stored property is set: the closure captures self.
        audio.onExternalChange = { [weak self] connected in self?.applySpeaker(.externalChanged(connected: connected)) }
        #endif
        eventsTask = Task { [weak self] in
            guard let events = self?.signaling.events else { return }
            for await event in events {
                guard let self else { return }
                await self.route(event)
            }
        }
    }

    /// Sign-out or wipe. Call it while the connection is still up: a live call is hung up (the hangup is sent),
    /// its media is closed, and this returns once every effect has run.
    func shutdown() async {
        eventsTask?.cancel(); eventsTask = nil
        await runner?.shutdown()
    }

    /// Before the connection is stopped without a sign-out: a pending hang-up gets a short time to get out, then gives up.
    func finishHangup() async { await runner?.finishHangup() }

    // MARK: - Settings and network

    func update(server: ServerPolicy, settings: UserSettings) {
        self.server = server; self.settings = settings
        pushContext()
    }


    private func context(for contactID: String?) -> CallContext {
        let isContact = contactID.map { id in chat.contacts.contains { $0.id == id } } ?? true
        // Early video needs a strict answer: an unknown contact is never a contact here, and a blocked one is not either.
        let saved = contactID.map { id in chat.contacts.contains { $0.id == id } && !chat.blockedIDs.contains(id) } ?? false
        return CallContext(server: server, settings: settings, network: network, isContact: isContact,
                           isSavedContact: saved, canShowPreview: previewAvailable, deviceID: deviceID)
    }

    /// Early video: whether this device can show the caller's video right now. The machine sends or withdraws its
    /// preview offer when this changes.
    func setPreviewAvailable(_ on: Bool) {
        guard on != previewAvailable else { return }
        previewAvailable = on
        pushContext()
    }

    private func pushContext() {
        guard let runner else { return }
        runner.update(context: context(for: runner.contactID))
    }

    // MARK: - Calls

    private var tapAt: Date?
    private var pendingBeforeInvite: (@Sendable () async -> Void)?

    #if os(iOS)
    private var hangupBackground = UIBackgroundTaskIdentifier.invalid
    /// Hang-ups being sent, across calls: one call's hang-up settling must not end the protection of another's.
    private var hangupsPending = 0

    private func beginHangupBackground() {
        hangupsPending += 1
        guard hangupBackground == .invalid else { return }
        hangupBackground = UIApplication.shared.beginBackgroundTask { [weak self] in self?.expireHangupBackground() }
    }

    private func endHangupBackground() {
        hangupsPending = max(0, hangupsPending - 1)
        if hangupsPending == 0 { expireHangupBackground() }
    }

    /// Ends the system task (when its time ran out, or when no hang-up is pending).
    private func expireHangupBackground() {
        guard hangupBackground != .invalid else { return }
        UIApplication.shared.endBackgroundTask(hangupBackground)
        hangupBackground = .invalid
    }
    #endif

    private var hasLiveCall: Bool { runner.map { !$0.isFinished } ?? false }

    private func makeRunner(callID: String, contactID: String) -> CallRunner {
        let log = self.log
        let r = CallRunner(
            context: context(for: contactID), callID: callID, contactID: contactID,
            signaling: signaling, sealer: sealer, clock: clock, makeMedia: makeMedia,
            publish: { [weak self] in self?.apply($0, callID: callID) },
            record: { [weak self] summary, contactID, outgoing, date in
                self?.chat.recordCall(summary, contactID: contactID, outgoing: outgoing, at: date)
                self?.onHistory?()
            },
            onStats: { [weak self] in self?.lastStats = $0; self?.onStats?($0) },
            onQuality: { [weak self] in self?.onQuality?($0) },
            wired: isWired,
            log: { log.debug("\($0, privacy: .public)") })
        runner = r
        shownToUI = false
        #if os(iOS)
        // CallKit's end action is fulfilled at once, so iOS may suspend the app before the hang-up is on the wire: hold a
        // background task from the hang-up until the runner has sent it or given up.
        r.hangupStarted = { [weak self] in self?.beginHangupBackground() }
        r.hangupSettled = { [weak self] in self?.endHangupBackground() }
        endLatch.begin()
        sawVideoOn = false
        #endif
        reportedConnected = false
        reportedFailure = false
        metricsVideo = false
        reportedMetricsEnd = false
        lastStats = nil
        if lastPreviewing { lastPreviewing = false; onPreview?(false) }
        onStats?(nil)
        return r
    }

    /// Takes the machine's state to the UI and reacts to the end of the call.
    private func apply(_ s: CallState?, callID: String) {
        guard runner?.callID == callID else { return }
        if s?.phase != .incoming { ringingTask?.cancel() }   // answered, declined or ended: stop waiting for the socket
        let hidden = s?.phase == .incoming && !showsIncoming
        if !hidden { shownToUI = true }
        state = shownToUI ? s : nil
        if shownToUI { onChange?(s) }
        guard let s else { return }
        if s.isPreviewing != lastPreviewing { lastPreviewing = s.isPreviewing; onPreview?(s.isPreviewing) }
        #if os(iOS)
        if s.isVideoOn != sawVideoOn {
            sawVideoOn = s.isVideoOn
            if s.isVideoOn, !s.isEnded { applySpeaker(.videoTurnedOn) }
        }
        #endif
        if s.phase == .active, !reportedConnected {
            reportedConnected = true
            #if os(iOS)
            audio.logState()
            #endif
            metricsVideo = s.isVideoOn
            onMetrics?(.start, s.isVideoOn, nil)
            platformConnected(callID: callID)
        }
        if reportedConnected, !s.isEnded, s.isVideoOn != metricsVideo {
            metricsVideo = s.isVideoOn
            onMetrics?(.video, s.isVideoOn, nil)
        }
        if case .ended(let reason) = s.phase {
            if reportedConnected, !reportedMetricsEnd { reportedMetricsEnd = true; onMetrics?(.end, metricsVideo, endTotals(elapsed: s.elapsed)) }
            if reason == .failed, !reportedFailure { reportedFailure = true; ReportHub.shared.report(.callSetupFailed) }
            platformEnded(callID: callID, reason: reason)
        }
    }

    private func endTotals(elapsed: Double) -> MetricCallTotals? {
        guard let lastStats else { return nil }
        return MetricCallTotals(bytesSent: lastStats.wireBytesSent, bytesReceived: lastStats.wireBytesReceived, seconds: Int(elapsed))
    }

    private func beginIncoming(callID: String, contact: Contact, device: String, ring: CallSignalPayload) {
        let r = makeRunner(callID: callID, contactID: contact.id)
        outgoing = false
        #if os(iOS)
        audio.configure()
        #endif
        r.handle(.incoming(callID: callID, contact: contact, fromDeviceID: device, ring: ring))
        if let early = earlyActions.removeValue(forKey: callID.lowercased()) {
            switch early {
            case .answer(let video): send(.answer(video: video), to: r)
            case .end: r.handle(.hangup)
            }
        }
    }

    // MARK: Server events

    private func route(_ event: CallServerEvent) async {
        if case .ring(let id, let from, let device, let video, let payload) = event {
            await handleRing(callID: id, from: from, device: device, video: video, payload: payload)
        } else if let runner {
            await runner.ingest(event)
        }
    }

    private func handleRing(callID: String, from account: String, device: String, video: Bool, payload: Data) async {
        if let runner, runner.callID == callID { return }   // the push path already has it
        guard !hasLiveCall else {
            log.debug("ring ignored: already in a call")
            // Busy: this device was rung while in another call. The ring is not verified at this point (it is not
            // opened while busy), so a forged one can make a record; the one-record-per-call-ID dedup, the queue cap
            // of 20 and the server's rate limit bound that.
            if lastBusyCallID != callID {
                lastBusyCallID = callID
                let mode = DataModePolicy.ceiling(server: server, settings: settings.call, network: network, inCall: nil)
                onQuality?(CallQualityRecorder.busy(startedAt: clock.now, video: video, network: network, mode: mode, wired: isWired))
            }
            return
        }
        // The ring must come from the device the server names: the MLS credential's device binds the call to it.
        guard let opened = try? await sealer.open(payload, from: account), opened.senderDeviceID == device,
              opened.payload.kind == .ring, opened.payload.callID == callID else { return }
        let ring = opened.payload
        let contact = chat.contact(id: account)
            ?? Contact(id: account, displayName: String(localized: "Unknown"), username: "")
        guard chat.incomingCall(from: contact, video: video) == .ring else {
            chat.recordCall(video ? .missedVideo : .missedAudio, contactID: account, outgoing: false, at: clock.now)
            onHistory?()
            return
        }
        beginIncoming(callID: callID, contact: contact, device: device, ring: ring)
        #if os(iOS)
        if voip?.shouldReportWebSocketRing(callID: callID) ?? true {
            guard let kit = UUID(uuidString: callID), let callKit else { return }
            callKit.reportIncoming(callID: kit, name: contact.displayName, handle: contact.id, video: video) { [weak self] error in
                // CallKit refused (Do Not Disturb, blocked): the call never rings, so it is missed.
                guard error != nil else { self?.reportRinging(callID: callID, callerID: account); return }
                self?.runner?.handle(.server(.ended(callID: callID, reason: "missed")))
            }
        }
        #else
        if ringer?.ring(callID: callID, caller: contact, video: video) == true { reportRinging(callID: callID, callerID: account) }
        #endif
    }

    /// The ring UI is showing for a verified incoming call: tell the caller, once. Never for a call that is no longer
    /// ringing here by the time the socket is up; a failure is ignored (see `RingingReporter`).
    /// Both paths go through `RingingReportRule`: a blocked caller, a stranger, or a store that cannot tell yet gets none.
    private func reportRinging(callID: String, callerID: String) {
        guard let reporter = ringingReporter,
              RingingReportRule.shouldReport(callerID: callerID, blockedIDs: chat.blockedIDs,
                                             savedContact: chat.contact(id: callerID)) else { return }
        ringingTask?.cancel()
        ringingTask = Task {
            await reporter.ringing(callID: callID) { [weak self] in
                await MainActor.run {
                    guard let self, let r = self.runner else { return false }
                    return r.callID == callID && !r.isFinished && r.state?.phase == .incoming
                }
            }
        }
    }

    // MARK: Platform

    private func platformConnected(callID: String) {
        #if os(iOS)
        if outgoing, let kit = kitID(callID) { callKit?.reportConnected(callID: kit) }
        #endif
    }

    private func platformEnded(callID: String, reason: CallEndReason) {
        #if os(iOS)
        if let kit = kitID(callID) {
            if endLatch.shouldReportEnd() { callKit?.reportEnded(callID: kit, reason: CXCallEndedReason(CallKitEndKind(reason))) }
            if let pushKit = pushKitIDs.removeValue(forKey: callID) { voip?.pushCallFinished(kitCallID: pushKit) }
        }
        #else
        ringer?.ended(callID: callID)
        #endif
        earlyActions[callID.lowercased()] = nil
    }

    #if os(iOS)
    private func kitID(_ callID: String) -> UUID? { pushKitIDs[callID] ?? UUID(uuidString: callID) }

    private func matches(_ kit: UUID) -> String? {
        guard let id = runner?.callID, id.lowercased() == kit.uuidString.lowercased() else { return nil }
        return id
    }
    #endif
}

// MARK: - CallEngine

extension LiveCallEngine: @MainActor CallEngine {
    /// The button press that starts the next call, so the phase-timing lines measure from it and not from when the call
    /// object was made (after the pre-call checks).
    func noteTap() { tapAt = Date() }

    /// For the next call started: awaited by the invite before it is sealed (see `CallRunner.beforeInvite`).
    func setBeforeInvite(_ work: (@Sendable () async -> Void)?) { pendingBeforeInvite = work }

    func start(with contact: Contact, video: Bool) {
        guard !hasLiveCall else { return }
        let callID = UUID().uuidString.lowercased()
        let r = makeRunner(callID: callID, contactID: contact.id)
        if let tap = tapAt, Date().timeIntervalSince(tap) < 10 { r.noteTap(at: tap) }
        tapAt = nil
        r.beforeInvite = pendingBeforeInvite
        pendingBeforeInvite = nil
        outgoing = true
        #if os(iOS)
        audio.configure()
        if let kit = UUID(uuidString: callID) { callKit?.requestStart(contact: contact, video: video, callID: kit) }
        #endif
        send(.start(contact: contact, video: video, callID: callID), to: r)
    }

    func setPreference(_ preference: ModePreference) { runner?.handle(.setPreference(preference)) }
    func setMuted(_ on: Bool) { runner?.handle(.setMuted(on)) }
    func setSpeaker(_ on: Bool) {
        #if os(iOS)
        applySpeaker(.userTapped(on))
        #else
        runner?.handle(.setSpeaker(on))
        #endif
    }

    #if os(iOS)
    /// `SpeakerPlan` decides where the sound goes; the call state then shows the real result.
    private func applySpeaker(_ event: SpeakerEvent) {
        guard let r = runner, let s = r.state, !s.isEnded else { return }
        let decision = SpeakerPlan.decide(wantsSpeaker: s.isSpeakerOn, externalConnected: audio.externalConnected,
                                          videoOn: s.isVideoOn, event: event)
        // Before CallKit activates the session an override is lost; `callKitAudioDidActivate` applies it again.
        if audio.isActive { audio.setSpeaker(decision.overrideToSpeaker) }
        if s.isSpeakerOn != decision.showsSpeaker { r.handle(.setSpeaker(decision.showsSpeaker)) }
    }
    #endif
    func setVideo(_ on: Bool) { if let runner { send(.setVideo(on), to: runner) } }
    func end() { hangUpFromApp(.hangup) }
    /// Accept in our own UI. iPhone: a call CallKit knows is answered through a `CXAnswerCallAction` request, like
    /// the system banner; it comes back as `callKitAnswer`. Refused or unknown to CallKit: answer here.
    func answer(video: Bool) {
        guard let runner else { return }
        #if os(iOS)
        if hasLiveCall, let kit = kitID(runner.callID), let callKit {
            callKit.requestAnswer(callID: kit) { [weak self] in
                guard let self, let r = self.runner else { return }
                self.send(.answer(video: video), to: r)
            }
            return
        }
        #endif
        send(.answer(video: video), to: runner)
    }
    func decline() { hangUpFromApp(.decline) }

    /// End or Decline in our own UI. iPhone: a call CallKit knows is ended through a `CXEndCallAction` request, which
    /// comes back as `callKitEnd` and hangs up there; the call is never reported to CallKit as ended by the other side.
    private func hangUpFromApp(_ input: CallInput) {
        #if os(iOS)
        let kit = runner.flatMap { hasLiveCall ? kitID($0.callID) : nil }
        if InAppHangup.route(systemKnowsCall: kit != nil && callKit != nil) == .requestSystemEnd, let kit, let callKit {
            callKit.requestEnd(callID: kit) { [weak self] in self?.runner?.handle(input) }   // refused: hang up here
            return
        }
        #endif
        runner?.handle(input)
    }

    /// Sends `input` to the runner; `CameraPlan` decides how the camera permission fits in. Answering never waits for
    /// the prompt. Once the permission is decided every input is handled synchronously, so a later input (video off,
    /// hang-up) cannot overtake one parked in a Task. Only `start` and `setVideo(true)` wait for the prompt, here on
    /// the main actor and not inside the runner's effect queue, and then re-check the call before handling.
    private func send(_ input: CallInput, to r: CallRunner) {
        if case .setVideo(false) = input { videoAskGeneration += 1 }
        let generation = videoAskGeneration
        switch CameraPlan.plan(for: input, status: CameraAccess.status) {
        case .handleNow:
            r.handle(input)
        case .answerAsAudio:
            r.handle(.answer(video: false))
        case .answerAsAudioThenAsk:
            r.handle(.answer(video: false))
            Task { @MainActor in
                guard await CameraAccess.ensure(), self.runner === r, !r.isFinished, generation == self.videoAskGeneration else { return }
                r.handle(.setVideo(true))
            }
        case .askThenHandle:
            Task { @MainActor in
                _ = await CameraAccess.ensure()
                guard self.runner === r, !r.isFinished, generation == self.videoAskGeneration else { return }
                r.handle(input)
            }
        }
    }

    /// The device's network changed (the app model reports each change, with the path monitor's verdict on whether it
    /// matters to a call). `network` is always the device's current network, so a call that begins starts from it,
    /// not from where the last call left off. What to do is `NetworkChange`'s decision, carried out by the runner.
    func networkChanged(_ type: NetworkType, meaningful: Bool) {
        let old = network
        network = type
        guard let runner, !runner.isFinished else { return }
        runner.networkChanged(from: old, to: type, meaningful: meaningful, context: context(for: runner.contactID))
    }

    func setNetwork(_ type: NetworkType) { networkChanged(type, meaningful: false) }

    func reset() {
        guard runner?.isFinished ?? true else { return }
        runner = nil
        state = nil
        shownToUI = false
        onStats?(nil)
        onChange?(nil)
    }
}

// MARK: - Mac ringing (called by AppModel's `MacRingHandling` when live)

#if os(macOS)
extension LiveCallEngine {
    func ringAnswer(callID: String, video: Bool) {
        if let runner, runner.callID == callID { send(.answer(video: video), to: runner) }
        else { earlyActions[callID.lowercased()] = .answer(video: video) }   // launched by the notification: the ring comes next
    }

    func ringDecline(callID: String) {
        if let runner, runner.callID == callID { runner.handle(.decline) }
        else { Task { try? await signaling.decline(callID: callID) } }
    }

    func ringStatus(callID: String) async -> CallStatus? { try? await signaling.status(callID: callID) }

    /// The ring ran out, or the call was already over when the user answered.
    func ringFinished(callID: String, kind: CallKitEndKind) {
        guard let runner, runner.callID == callID, !runner.isFinished else { return }
        runner.handle(.server(.ended(callID: callID, reason: kind == .unanswered ? "missed" : "hangup")))
    }
}
#endif

// MARK: - CallKit and VoIP push (iPhone)

#if os(iOS)
extension LiveCallEngine: CallKitCallHandling {
    func callKitAnswer(callID: UUID) {
        if matches(callID) != nil {
            if let runner {
                let video = runner.state?.isVideoCall ?? false
                send(.answer(video: video), to: runner)
            }
        } else {
            earlyActions[callID.uuidString.lowercased()] = .answer(video: false)
        }
    }

    func callKitEnd(callID: UUID) {
        if matches(callID) != nil {
            endLatch.systemEnded(liveCall: hasLiveCall)
            runner?.handle(.hangup)
        } else {
            earlyActions[callID.uuidString.lowercased()] = .end
        }
    }

    func callKitSetMuted(callID: UUID, muted: Bool) {
        if matches(callID) != nil { runner?.handle(.setMuted(muted)) }
    }

    func callKitAudioDidActivate(_ session: AVAudioSession) {
        audio.didActivate(session)
        applySpeaker(.audioActivated)
    }
    func callKitAudioDidDeactivate(_ session: AVAudioSession) { audio.didDeactivate(session) }

    func callKitReset() {
        endLatch.systemEnded(liveCall: hasLiveCall)
        runner?.handle(.hangup)
        earlyActions = [:]
    }
}

extension LiveCallEngine: VoIPPushHandling {
    func engineKnows(callID: String) -> Bool { runner?.callID == callID && hasLiveCall }

    func voipPushDidResolveRing(kitCallID: UUID, contact: Contact, ring: CallSignalPayload, device: String, answer: Bool) {
        guard !hasLiveCall else {
            callKit?.reportEnded(callID: kitCallID, reason: .unanswered)
            voip?.pushCallFinished(kitCallID: kitCallID)
            return
        }
        pushKitIDs[ring.callID] = kitCallID
        if answer { earlyActions[ring.callID.lowercased()] = .answer(video: ring.video ?? false) }
        // Bound to the caller's device from the push's MLS credential: answers from other devices are dropped.
        beginIncoming(callID: ring.callID, contact: contact, device: device, ring: ring)
        reportRinging(callID: ring.callID, callerID: contact.id)   // CallKit has reported this call: its ring UI is up
    }

    func voipPushDeclined(kitCallID: UUID, contact: Contact, ring: CallSignalPayload) {
        Task { try? await signaling.decline(callID: ring.callID) }
        recordMissed(ring: ring, contact: contact)
        voip?.pushCallFinished(kitCallID: kitCallID)
    }

    func voipPushDidEnd(kitCallID: UUID, reason: EndReason, resolution: VoIPPushResolution) {
        if reason == .unanswered, case let .ring(ring, contact) = resolution.payload {
            recordMissed(ring: ring, contact: contact)   // strangers' calls land in their message request
        }
    }

    func voipPushEndedAfterRing(kitCallID: UUID, callID: String, kind: CallKitEndKind) {
        let why: String = switch kind {
        case .unanswered: "missed"
        case .answeredElsewhere: "answered_elsewhere"
        case .failed, .remoteEnded: "hangup"
        }
        if runner?.callID == callID, hasLiveCall {
            pushKitIDs[callID] = kitCallID
            endLatch.systemEnded(liveCall: true)   // the system call is already ended
            runner?.handle(.server(.ended(callID: callID, reason: why)))
        } else {
            voip?.pushCallFinished(kitCallID: kitCallID)
        }
    }

    private func recordMissed(ring: CallSignalPayload, contact: Contact) {
        chat.recordCall((ring.video ?? false) ? .missedVideo : .missedAudio, contactID: contact.id, outgoing: false, at: clock.now)
        onHistory?()
    }
}
#endif
