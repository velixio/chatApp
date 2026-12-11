import Foundation
import AVFoundation
import CoreMedia
import AppCore
import CallCore
import os
@preconcurrency import WebRTC

public enum MediaSessionError: Error, Equatable {
    case notConfigured, alreadyConfigured, noDescription
}

/// `MediaSession` over WebRTC (Unified Plan, one BUNDLE, Opus audio, optional H.264 video).
/// Written against the M156 Objective-C API; see the M1 report for what is verified.
// @unchecked Sendable: every mutable field is read and written under `lock`; the RTC objects are only used behind it.
public final class WebRTCMediaSession: MediaSession, @unchecked Sendable {
    public let events: AsyncStream<MediaEvent>
    private let continuation: AsyncStream<MediaEvent>.Continuation
    private let lock = NSLock()
    private let delegate = Delegate()

    private var pc: RTCPeerConnection?
    private var audioSource: RTCAudioSource?
    private var audioTrack: RTCAudioTrack?
    private var audioSender: RTCRtpSender?
    private var videoSource: RTCVideoSource?
    private var videoTrack: RTCVideoTrack?
    private var videoSender: RTCRtpSender?
    private var capturer: RTCCameraVideoCapturer?
    private var sendProfile: AudioProfile?
    private var bweAudioBitrate: Int?   // the Opus cap the estimator ceiling is derived from; nil until known
    private var requestedAudioBitrate: Int?   // the last `setAudioMaxBitrate` request; renegotiation keeps it
    private var bweVideoBitrate = 0     // the video sender's cap while video is on
    private var bweMax: Int?            // the ceiling last applied
    private var statsSampler: StatsSampler?
    private var videoController: VideoController?
    private var remoteRenderers: [RemoteRendererForwarder] = []   // behind `lock`
    /// Strong reference to the remote track wrapper: `RTCRtpReceiver.track` makes a new wrapper per call and a
    /// wrapper's dealloc removes the sinks added through it. Behind `lock`.
    private var remoteTrack: RTCVideoTrack?
    private var lastLoggedRemoteFrames = -1                        // behind `lock`
    private var lastRemoteLogKey = ""                              // behind `lock`
    private var lastRemoteLogAt: Date?                             // behind `lock`
    private static let log = Logger(subsystem: "app.messenger", category: "calls")
    private var localRenderers: [any RTCVideoRenderer] = []    // behind `lock`
    private var localAttachments = 0                           // renderers handed to the video track (tests); behind `lock`
    private var closed = false
    private var monitor: Task<Void, Never>?

    private var _noiseSuppressionHandler: (@Sendable (NoiseSuppression) -> Void)?   // behind `lock`
    /// Applies the noise suppression mode (set to `NoiseSuppressionController.apply`). Safe from any thread.
    public var noiseSuppressionHandler: (@Sendable (NoiseSuppression) -> Void)? {
        get { lock.withLock { _noiseSuppressionHandler } }
        set { lock.withLock { _noiseSuppressionHandler = newValue } }
    }
    private let prewarm: Bool
    /// Early video: the call's camera source, when this is a preview connection that shares it (nil otherwise).
    private let sharedSource: RTCVideoSource?
    private let following: VideoController?
    /// Nothing is captured, sent or played until the call is answered (`setAudioOpen`). Behind `lock`.
    private var audioOpen = false

    /// Test hook: `maxBitrateBps` of the audio sender's first encoding.
    var audioMaxBitrateForTesting: Int? { lock.withLock { audioSender }?.parameters.encodings.first?.maxBitrateBps?.intValue }

    /// Test hook: the bandwidth estimator ceiling last applied with `setBweMinBitrateBps`.
    var bweMaxForTesting: Int? { lock.withLock { bweMax } }

    /// Test hook: the flattened stats report (`outbound-rtp` payload counters and `targetBitrate` are not in `MediaStats`).
    func rawStatsForTesting() async -> [RawStat] {
        guard let pc = lock.withLock({ pc }) else { return [] }
        return await StatsReader(pc: pc).rawStats()
    }

    /// Test hook: how many local renderers have been attached to the video track.
    var localAttachmentsForTesting: Int { lock.withLock { localAttachments } }

    /// Test hook: how many renderers are registered (remote, local).
    var rendererCountsForTesting: (remote: Int, local: Int) { lock.withLock { (remoteRenderers.count, localRenderers.count) } }

    // MARK: Video views

    /// True on a device with a front and a back camera. Always false on a Mac.
    public static var canSwitchCamera: Bool { VideoController.canSwitchCamera }

    /// Shows the other side's video in `renderer` (an `RTCMTLVideoView`). The renderer is kept until removed
    /// and is attached to the remote track as soon as one exists, so adding it before the call connects is fine.
    public func addRemoteRenderer(_ renderer: any RTCVideoRenderer) {
        lock.withLock {
            guard !remoteRenderers.contains(where: { $0.target === renderer }) else { return }
            remoteRenderers.append(RemoteRendererForwarder(renderer))
        }
        refreshRemoteRenderers()
    }

    public func removeRemoteRenderer(_ renderer: any RTCVideoRenderer) {
        let (track, removed): (RTCVideoTrack?, [RemoteRendererForwarder]) = lock.withLock {
            let gone = remoteRenderers.filter { $0.target === renderer }
            remoteRenderers.removeAll { $0.target === renderer }
            return (remoteTrack, gone)
        }
        for f in removed { track?.remove(f) }
    }

    /// Shows the camera preview in `renderer`. Frames arrive while video is on.
    public func addLocalRenderer(_ renderer: any RTCVideoRenderer) {
        let track: RTCVideoTrack? = lock.withLock { localRenderers.append(renderer); return videoTrack }
        guard let track else { return }   // `ensureLocalVideo` attaches it when the video track exists
        track.add(renderer)
        lock.withLock { localAttachments += 1 }
    }

    public func removeLocalRenderer(_ renderer: any RTCVideoRenderer) {
        let track: RTCVideoTrack? = lock.withLock { localRenderers.removeAll { $0 === renderer }; return videoTrack }
        track?.remove(renderer)
    }

    /// Switches between the front and back camera while video is on. Does nothing otherwise.
    public func switchCamera() async {
        let controller = lock.withLock { videoController }
        await controller?.switchCamera()
    }

    /// Attaches every registered remote renderer to the stored remote video track wrapper, once there is one.
    /// The wrapper is kept (see `remoteTrack`); it is replaced only when the native track id changes.
    private func refreshRemoteRenderers() {
        let (pc, ours): (RTCPeerConnection?, RTCRtpSender?) = lock.withLock { (self.pc, videoSender) }
        let fresh = Self.remoteVideoTrack(of: pc, ours: ours)   // WebRTC is queried outside the lock
        let (old, oldForwarders, track, toAttach, changedTo): (RTCVideoTrack?, [RemoteRendererForwarder], RTCVideoTrack?, [RemoteRendererForwarder], String?) = lock.withLock {
            if closed { return (nil, [], nil, [], nil) }
            var changedTo: String?
            var old: RTCVideoTrack?
            var oldForwarders: [RemoteRendererForwarder] = []
            if let fresh, remoteTrack?.trackId != fresh.trackId {
                old = remoteTrack
                oldForwarders = remoteRenderers
                for f in remoteRenderers { f.attachedTrackId = nil }
                remoteTrack = fresh
                changedTo = fresh.trackId
            }
            guard let current = remoteTrack else { return (old, oldForwarders, nil, [], changedTo) }
            let pending = remoteRenderers.filter { $0.attachedTrackId != current.trackId }
            for f in pending { f.attachedTrackId = current.trackId }
            return (old, oldForwarders, current, pending, changedTo)
        }
        if let changedTo { Self.log.info("remoteTrack changed track=\(changedTo, privacy: .public)") }
        for f in oldForwarders { old?.remove(f) }
        guard let track else { return }
        for f in toAttach {
            track.add(f)
            // A concurrent remove or track change may have run while this was outside the lock: undo the attach.
            let stale = lock.withLock { !(remoteRenderers.contains { $0 === f } && remoteTrack === track) }
            if stale { track.remove(f) }
        }
    }

    /// Logs the remote render counters on the first frame, when the renderers or track change, then at most every 30 s.
    private func logRemoteRender() {
        let now = Date()
        let (frames, size, count, id, doLog): (Int, CGSize, Int, String?, Bool) = lock.withLock {
            let frames = remoteRenderers.map { $0.frames }.max() ?? 0
            let size = remoteRenderers.last?.size ?? .zero
            let count = remoteRenderers.count, id = remoteTrack?.trackId
            let key = "\(count)/\(id ?? "")"
            let first = frames > 0 && lastLoggedRemoteFrames <= 0
            let keyChanged = key != lastRemoteLogKey && (frames > 0 || count > 0)
            let periodic = frames != lastLoggedRemoteFrames && frames > 0
                && now.timeIntervalSince(lastRemoteLogAt ?? .distantPast) >= 30
            guard first || keyChanged || periodic else { return (frames, size, count, id, false) }
            lastLoggedRemoteFrames = frames
            lastRemoteLogKey = key
            lastRemoteLogAt = now
            return (frames, size, count, id, true)
        }
        guard doLog else { return }
        Self.log.info("remoteRender frames=\(frames, privacy: .public) size=\(Int(size.width), privacy: .public)x\(Int(size.height), privacy: .public) renderers=\(count, privacy: .public) track=\(id ?? "none", privacy: .public)")
    }

    /// The receiver track of our own video transceiver (the one whose sender is `ours`), else the first video
    /// transceiver that has been negotiated (non-empty `mid`), else the first video transceiver.
    private static func remoteVideoTrack(of pc: RTCPeerConnection?, ours: RTCRtpSender?) -> RTCVideoTrack? {
        guard let pc else { return nil }
        let video = pc.transceivers.filter { $0.mediaType == .video }
        let pick = ours.flatMap { o in video.first { $0.sender.senderId == o.senderId } }
            ?? video.first { !$0.mid.isEmpty }
            ?? video.first
        return pick?.receiver.track as? RTCVideoTrack
    }

    public convenience init(prewarm: Bool = false) { self.init(prewarm: prewarm, sharedSource: nil, following: nil) }

    private init(prewarm: Bool, sharedSource: RTCVideoSource?, following: VideoController?) {
        self.prewarm = prewarm
        self.sharedSource = sharedSource
        self.following = following
        (events, continuation) = AsyncStream.makeStream(of: MediaEvent.self)
        delegate.owner = self
    }

    // MARK: MediaSession

    public func configure(iceServers: [IceServer], policy: IceTransportPolicy, video: Bool) async throws {
        try await configure(iceServers: iceServers, policy: policy, video: video, caller: false)
    }

    public func configure(iceServers: [IceServer], policy: IceTransportPolicy, video: Bool, caller: Bool) async throws {
        if lock.withLock({ pc != nil }) { throw MediaSessionError.alreadyConfigured }
        let factory = MediaFactory.shared()

        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.continualGatheringPolicy = .gatherContinually
        config.bundlePolicy = .maxBundle
        config.rtcpMuxPolicy = .require
        config.iceTransportPolicy = policy == .relay ? .relay : .all
        config.iceCandidatePoolSize = MediaLogic.candidatePoolSize(prewarm: prewarm, caller: caller)
        config.iceServers = iceServers.map {
            RTCIceServer(urlStrings: $0.urls, username: $0.username, credential: $0.credential)
        }

        guard let pc = factory.peerConnection(with: config, constraints: Self.emptyConstraints, delegate: delegate) else {
            throw MediaSessionError.notConfigured
        }

        // Why `add(_:streamIds:)` and not `addTransceiver`: in this app the callee makes the offer and the caller
        // answers. When a remote offer is applied, WebRTC reuses only transceivers that were created by `add(track)`
        // (JSEP 5.10); one made with `addTransceiver` is left alone and a new receive-only one is created for the
        // offer's line. With `addTransceiver` the answering side therefore never sent its audio or video, and its
        // first video transceiver was the unused one, so the other person's video never showed. `add(track)` makes
        // the same transceiver work whether this side offers or answers.
        let aSource = factory.audioSource(with: Self.emptyConstraints)
        let aTrack = factory.audioTrack(with: aSource, trackId: "audio0")
        let aSender = pc.add(aTrack, streamIds: ["call"])
        aSender?.track = nil   // the line stays sendrecv; the microphone attaches in `setAudioOpen(true)`

        // Every call negotiates a video line, audio-only calls included (the `video` argument is kept for the
        // MediaSession protocol but does not change this), so video can be turned on mid-call without a new offer.
        // Nothing is captured or sent until `setVideo(tier)`: the track starts disabled and detached from the sender,
        // the same state `VideoController.setVideo(nil, ...)` leaves it in, and the capturer is not started.
        // The camera source, track and capturer may already exist: `setVideo` and `addLocalRenderer` create them before
        // the peer connection does, so the camera and the local picture start at the tap and not after the TURN fetch.
        guard let (_, vTrack, controller) = ensureLocalVideo() else { throw MediaSessionError.notConfigured }
        let vSender = pc.add(vTrack, streamIds: ["call"])
        vSender?.track = nil   // the line stays sendrecv; no frames until setVideo turns the camera on
        startRemoteVideoMonitor()
        lock.withLock {
            self.pc = pc
            audioSource = aSource; audioTrack = aTrack; audioSender = aSender
            videoSender = vSender
        }
        if let vSender { controller.attach(sender: vSender) }
        applyAudioGate()
    }

    /// The call's camera pieces, made once and without a peer connection: the video source and track (disabled, detached
    /// from any sender), the capturer (none on a preview connection, which shares the call's) and the controller.
    /// Local renderers registered so far attach to the track here, and a probe reports the first local frame.
    private func ensureLocalVideo() -> (RTCVideoSource, RTCVideoTrack, VideoController)? {
        // Nil once closed: a late `setVideo` or `configure` must not make a camera that `close` already let go of.
        enum Early { case closed, ready((RTCVideoSource, RTCVideoTrack, VideoController)), none }
        let early: Early = lock.withLock {
            if closed { return .closed }
            guard let s = videoSource, let t = videoTrack, let c = videoController else { return .none }
            return .ready((s, t, c))
        }
        switch early {
        case .closed: return nil
        case .ready(let existing): return existing
        case .none: break
        }
        let factory = MediaFactory.shared()
        let source = sharedSource ?? factory.videoSource()
        let track = factory.videoTrack(with: source, trackId: "video0")
        track.isEnabled = false
        // A preview connection shares the call's capturer and never owns one.
        let cap: RTCCameraVideoCapturer? = sharedSource == nil ? RTCCameraVideoCapturer(delegate: source) : nil
        let controller = VideoController(source: source, track: track, sender: nil, capturer: cap, following: following)
        let probe = FirstFrameProbe { [weak self] in self?.firstLocalFrameHandler?() }
        let (won, waiting): ((RTCVideoSource, RTCVideoTrack, VideoController)?, [any RTCVideoRenderer]) = lock.withLock {
            if closed { return (nil, []) }
            if let s = videoSource, let t = videoTrack, let c = videoController { return ((s, t, c), []) }
            videoSource = source; videoTrack = track; capturer = cap; videoController = controller
            firstFrameProbe = probe
            return ((source, track, controller), localRenderers)
        }
        guard let winner = won else { return nil }
        if winner.1 === track {
            track.add(probe)
            // Local renderers added before the video track existed (the stage shows from ringing) attach now.
            for r in waiting { track.add(r) }
            lock.withLock { localAttachments += waiting.count }
        }
        return winner
    }

    private var _firstLocalFrameHandler: (@Sendable () -> Void)?   // behind `lock`
    private var firstLocalFrameHandler: (@Sendable () -> Void)? { lock.withLock { _firstLocalFrameHandler } }
    private var firstFrameProbe: FirstFrameProbe?                  // behind `lock`

    public func setFirstLocalFrameHandler(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { _firstLocalFrameHandler = handler }
    }

    // MARK: Early video

    /// A second connection that shares this session's camera, for one callee device. Video only until it is promoted.
    public func makePreview() -> WebRTCMediaSession? {
        let shared: (RTCVideoSource, VideoController?)? = lock.withLock { videoSource.map { ($0, videoController) } }
        guard let shared else { return nil }
        return WebRTCMediaSession(prewarm: false, sharedSource: shared.0, following: shared.1)
    }

    public func makePreviewSession() async -> MediaSession? { makePreview() }

    /// This preview connection becomes the call: it takes the running camera from `other`, which is about to close.
    public func adoptCamera(from other: MediaSession) async {
        guard let other = other as? WebRTCMediaSession else { return }
        let (cap, old) = other.lock.withLock { () -> (RTCCameraVideoCapturer?, VideoController?) in
            let r = (other.capturer, other.videoController)
            other.capturer = nil; other.videoController = nil   // so closing `other` does not stop the capture
            return r
        }
        guard let cap else { return }
        lock.withLock {
            guard let vSource = videoSource, let vTrack = videoTrack, let vSender = videoSender else { return }
            let controller = VideoController(source: vSource, track: vTrack, sender: vSender, capturer: cap)
            controller.inherit(from: old)
            videoController = controller
            capturer = cap
        }
    }

    public func setAudioOpen(_ open: Bool) async {
        lock.withLock { audioOpen = open }
        applyAudioGate()
    }

    /// Attaches the microphone and turns the other side's audio on, or the reverse, to match `audioOpen`. Safe to repeat.
    /// Called again after every remote description, because the receivers appear then.
    private func applyAudioGate() {
        let (pc, sender, track, open): (RTCPeerConnection?, RTCRtpSender?, RTCAudioTrack?, Bool) =
            lock.withLock { (self.pc, audioSender, audioTrack, audioOpen) }
        sender?.track = open ? track : nil
        // A nil track only mutes the send stream (it still sends encoded silence); an inactive encoding stops it.
        if let sender {
            let ok = Self.setEncodingsActive(sender, open)
            if open {
                let active = Self.encodingsActive(sender)
                CallDiagnostics.log(MediaLogic.audioOpenLine(ok: ok, sendActive: active, noEncodings: sender.parameters.encodings.isEmpty))
                if !ok {
                    // The write was refused (WebRTC's transaction-id rule): try once more later, from a fresh read.
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { [weak self] in
                        guard let self else { return }
                        // Hold the lock across the check and the write, so a hang-up cannot slip in between.
                        self.lock.withLock {
                            guard self.audioOpen, !self.closed else { return }
                            let ok2 = Self.setEncodingsActive(sender, true)
                            CallDiagnostics.log(MediaLogic.audioOpenLine(ok: ok2, sendActive: Self.encodingsActive(sender), noEncodings: sender.parameters.encodings.isEmpty))
                        }
                    }
                }
            }
        }
        guard let pc else { return }
        for t in pc.transceivers where t.mediaType == .audio { t.receiver.track?.isEnabled = open }
    }

    /// Sets every encoding's `isActive` from a fresh read of the parameters, then reads them back. True when the
    /// encodings now read as `active` (nothing to write counts as done).
    private static func setEncodingsActive(_ sender: RTCRtpSender, _ active: Bool) -> Bool {
        let params = sender.parameters
        if MediaLogic.needsEncodingWrite(encodingsActive: params.encodings.map(\.isActive), want: active) {
            for e in params.encodings { e.isActive = active }
            sender.parameters = params
        }
        let e = sender.parameters.encodings
        return !e.isEmpty && e.allSatisfy { $0.isActive == active }   // no encodings: not done
    }

    private static func encodingsActive(_ sender: RTCRtpSender) -> Bool {
        let e = sender.parameters.encodings
        return !e.isEmpty && e.allSatisfy(\.isActive)
    }

    /// Test hook: whether the audio sender has a microphone track attached.
    var audioSenderHasTrackForTesting: Bool { lock.withLock { audioSender }?.track != nil }

    /// Reconnect through the relay: the next ICE restart gathers and uses relay candidates only. One-way for the call.
    public func setRelayOnly() async -> Bool {
        guard let pc = lock.withLock({ self.pc }) else { return false }
        let config = pc.configuration
        config.iceTransportPolicy = .relay
        return pc.setConfiguration(config)
    }

    public func makeOffer(receive: AudioProfile, iceRestart: Bool) async throws -> String {
        let pc = try requirePC()
        let constraints = iceRestart
            ? RTCMediaConstraints(mandatoryConstraints: ["IceRestart": "true"], optionalConstraints: nil)
            : Self.emptyConstraints
        let offer = try await Self.offer(pc, constraints)
        let munged = SDPMunger.apply(receive, to: offer)
        try await Self.setLocal(pc, RTCSessionDescription(type: .offer, sdp: munged))
        return munged
    }

    public func acceptOffer(_ sdp: String, send: AudioProfile, receive: AudioProfile) async throws -> String {
        let pc = try requirePC()
        // The remote offer's Opus parameters describe what we send; ours go in the answer.
        try await Self.setRemote(pc, RTCSessionDescription(type: .offer, sdp: SDPMunger.apply(send, to: sdp)))
        applySendProfile(send)
        applyAudioGate()
        refreshRemoteRenderers()
        let answer = try await Self.answer(pc, Self.emptyConstraints)
        let munged = SDPMunger.apply(receive, to: answer)
        try await Self.setLocal(pc, RTCSessionDescription(type: .answer, sdp: munged))
        return munged
    }

    public func acceptAnswer(_ sdp: String, send: AudioProfile) async throws {
        let pc = try requirePC()
        try await Self.setRemote(pc, RTCSessionDescription(type: .answer, sdp: SDPMunger.apply(send, to: sdp)))
        applySendProfile(send)
        applyAudioGate()
        refreshRemoteRenderers()
    }

    public func rollback() async throws {
        let pc = try requirePC()
        try await Self.setLocal(pc, RTCSessionDescription(type: .rollback, sdp: ""))
    }

    public func add(_ candidate: IceCandidate) async throws {
        let pc = try requirePC()
        let c = RTCIceCandidate(sdp: candidate.sdp, sdpMLineIndex: candidate.sdpMLineIndex, sdpMid: candidate.sdpMid)
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            pc.add(c) { error in
                if let error { k.resume(throwing: error) } else { k.resume() }
            }
        }
    }

    public func setAudioMaxBitrate(_ bps: Int) async {
        let (sender, profile) = lock.withLock { requestedAudioBitrate = bps; return (audioSender, sendProfile) }
        guard let sender else { return }
        let cap = profile.map { MediaLogic.senderBitrateCap(requested: bps, profile: $0) } ?? bps
        let params = sender.parameters
        for e in params.encodings { e.maxBitrateBps = NSNumber(value: cap) }
        sender.parameters = params
        applyBweCeiling(audioBitrate: cap)
    }

    public func setVideo(_ tier: VideoTier?, ceiling: DataMode) async {
        if lock.withLock({ closed }) { return }
        guard let controller = ensureLocalVideo()?.2 else { return }   // the camera does not wait for the peer connection
        // The estimator may probe up to the highest tier the ceiling allows, not just the current tier's budget. It is
        // raised before the camera starts: while the call was audio only it sat at the audio budget.
        let video = MediaLogic.bweVideoCeiling(tier: MediaLogic.effectiveTier(tier, ceiling: ceiling), ceiling: ceiling)
        applyBweCeiling(videoBitrate: video)
        await controller.setVideo(tier, ceiling: ceiling)
    }

    public func setMuted(_ on: Bool) async {
        lock.withLock { audioTrack }?.isEnabled = !on
    }

    public func setNoiseSuppression(_ mode: NoiseSuppression) async {
        noiseSuppressionHandler?(mode)   // via the locked accessor
    }

    public func stats() async -> MediaStats {
        let sampler: StatsSampler? = lock.withLock {
            if statsSampler == nil, let pc { statsSampler = StatsSampler(source: StatsReader(pc: pc)) }
            return statsSampler
        }
        var s = await sampler?.sample() ?? MediaStats()
        s.bweCeiling = lock.withLock { bweMax }.map { Double($0) }   // the adaptor reads an estimate at it as capped
        return s
    }

    public func close() async {
        let (pc, cap) = lock.withLock { () -> (RTCPeerConnection?, RTCCameraVideoCapturer?) in
            if closed { return (nil, nil) }
            closed = true
            monitor?.cancel(); monitor = nil
            let r = (self.pc, capturer)
            self.pc = nil; capturer = nil
            audioTrack = nil; audioSender = nil; audioSource = nil
            videoTrack = nil; videoSender = nil; videoSource = nil; videoController = nil; statsSampler = nil
            firstFrameProbe = nil
            remoteRenderers = []; localRenderers = []; remoteTrack = nil
            return r
        }
        if let cap { await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in cap.stopCapture { k.resume() } } }
        pc?.close()
        continuation.finish()
    }

    // MARK: Internals

    private static var emptyConstraints: RTCMediaConstraints {
        RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
    }

    /// Records the negotiated send profile and re-applies the ceiling with the current Opus cap (a lower
    /// `setAudioMaxBitrate` request survives renegotiation).
    private func applySendProfile(_ send: AudioProfile) {
        let requested: Int? = lock.withLock { sendProfile = send; return requestedAudioBitrate }
        applyBweCeiling(audioBitrate: MediaLogic.senderBitrateCap(requested: requested ?? send.maxAverageBitrate, profile: send))
    }

    /// Caps WebRTC's bandwidth estimate (and with it the pacer's padding and the probes) at the mode's wire budget,
    /// plus the video cap while video is on. Applied whenever the send profile, the Opus cap or the video tier changes.
    private func applyBweCeiling(audioBitrate: Int? = nil, videoBitrate: Int? = nil) {
        let target: (RTCPeerConnection, Int)? = lock.withLock {
            if let audioBitrate { bweAudioBitrate = audioBitrate }
            if let videoBitrate { bweVideoBitrate = videoBitrate }
            guard let audio = bweAudioBitrate else { return nil }
            let ceiling = MediaLogic.bweMaxBitrate(audioBitrate: audio, videoBitrate: bweVideoBitrate)
            guard ceiling != bweMax else { return nil }
            bweMax = ceiling
            return self.pc.map { ($0, ceiling) }
        }
        guard let target else { return }
        _ = target.0.setBweMinBitrateBps(nil, currentBitrateBps: nil, maxBitrateBps: NSNumber(value: target.1))
    }

    private func requirePC() throws -> RTCPeerConnection {
        guard let pc = lock.withLock({ pc }) else { throw MediaSessionError.notConfigured }
        return pc
    }

    /// Polls the inbound video frame counter and emits `.remoteVideo` when the peer starts or stops sending.
    private func startRemoteVideoMonitor() {
        let task = Task { [weak self] in
            var detector = RemoteVideoDetector()
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, let pc = self.lock.withLock({ self.pc }) else { return }
                let frames: Double? = await withCheckedContinuation { (k: CheckedContinuation<Double?, Never>) in
                    pc.statistics { report in
                        let v = report.statistics.values.first {
                            $0.type == "inbound-rtp" && ($0.values["kind"] as? String) == "video"
                        }
                        k.resume(returning: (v?.values["framesDecoded"] as? NSNumber)?.doubleValue)
                    }
                }
                self.refreshRemoteRenderers()   // the remote track can change on renegotiation
                ticks += 1
                if ticks % 2 == 0 { self.logRemoteRender() }
                if let changed = detector.sample(frames: frames) { self.continuation.yield(.remoteVideo(changed)) }
            }
        }
        lock.withLock { monitor = task }
    }

    // The SDP text (a Sendable String) crosses the continuation, never the non-Sendable RTCSessionDescription.
    private static func offer(_ pc: RTCPeerConnection, _ c: RTCMediaConstraints) async throws -> String {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<String, Error>) in
            pc.offer(for: c) { sdp, error in
                if let sdp { k.resume(returning: sdp.sdp) } else { k.resume(throwing: error ?? MediaSessionError.noDescription) }
            }
        }
    }
    private static func answer(_ pc: RTCPeerConnection, _ c: RTCMediaConstraints) async throws -> String {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<String, Error>) in
            pc.answer(for: c) { sdp, error in
                if let sdp { k.resume(returning: sdp.sdp) } else { k.resume(throwing: error ?? MediaSessionError.noDescription) }
            }
        }
    }
    private static func setLocal(_ pc: RTCPeerConnection, _ d: RTCSessionDescription) async throws {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            pc.setLocalDescription(d) { error in if let error { k.resume(throwing: error) } else { k.resume() } }
        }
        logNegotiated(pc, "setLocalDescription \(d.type.diagnosticName)", sdp: d.sdp)
    }
    private static func setRemote(_ pc: RTCPeerConnection, _ d: RTCSessionDescription) async throws {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            pc.setRemoteDescription(d) { error in if let error { k.resume(throwing: error) } else { k.resume() } }
        }
        logNegotiated(pc, "setRemoteDescription \(d.type.diagnosticName)", sdp: d.sdp)
    }

    /// Diagnostics only: the m-line summary of the applied description and every transceiver's directions.
    private static func logNegotiated(_ pc: RTCPeerConnection, _ label: String, sdp: String) {
        if sdp.isEmpty { return }   // rollback
        CallDiagnostics.log(CallDiagnostics.sdpSummary(label, sdp: sdp))
        for t in pc.transceivers {
            var current = RTCRtpTransceiverDirection.inactive
            let hasCurrent = t.currentDirection(&current)
            CallDiagnostics.log(CallDiagnostics.transceiverLine(
                mediaType: t.mediaType.diagnosticName, mid: t.mid.isEmpty ? nil : t.mid,
                direction: t.direction.diagnosticName, currentDirection: hasCurrent ? current.diagnosticName : nil))
        }
    }

    // MARK: Delegate

    // @unchecked Sendable: `owner` is set once in the session's init, before WebRTC can call the delegate.
    private final class Delegate: NSObject, RTCPeerConnectionDelegate, @unchecked Sendable {
        weak var owner: WebRTCMediaSession?

        func peerConnection(_ pc: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
        func peerConnection(_ pc: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
        func peerConnection(_ pc: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
        func peerConnectionShouldNegotiate(_ pc: RTCPeerConnection) {}
        func peerConnection(_ pc: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
        func peerConnection(_ pc: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
        func peerConnection(_ pc: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

        func peerConnection(_ pc: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
            if let s = MediaLogic.iceState(fromRTCRaw: newState.rawValue) {
                CallDiagnostics.log(CallDiagnostics.iceStateLine(s))
                owner?.continuation.yield(.iceState(s))
            }
        }
        func peerConnection(_ pc: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
            owner?.continuation.yield(.localCandidate(
                IceCandidate(sdp: candidate.sdp, sdpMid: candidate.sdpMid, sdpMLineIndex: candidate.sdpMLineIndex)))
        }
    }
}


private extension RTCSdpType {
    var diagnosticName: String {
        switch self {
        case .offer: "offer"
        case .prAnswer: "pranswer"
        case .answer: "answer"
        case .rollback: "rollback"
        @unknown default: "unknown"
        }
    }
}

private extension RTCRtpMediaType {
    var diagnosticName: String {
        switch self {
        case .audio: "audio"
        case .video: "video"
        case .data: "data"
        case .unsupported: "unsupported"
        @unknown default: "unknown"
        }
    }
}

extension RTCRtpTransceiverDirection {
    var diagnosticName: String {
        switch self {
        case .sendRecv: "sendrecv"
        case .sendOnly: "sendonly"
        case .recvOnly: "recvonly"
        case .inactive: "inactive"
        case .stopped: "stopped"
        @unknown default: "unknown"
        }
    }
}

/// Forwards frames to the real renderer and counts them, so device logs show whether frames reach the view.
final class RemoteRendererForwarder: NSObject, RTCVideoRenderer, @unchecked Sendable {
    let target: any RTCVideoRenderer
    var attachedTrackId: String?   // guarded by the session's lock
    private let counterLock = NSLock()
    private var _frames = 0
    private var _size = CGSize.zero

    init(_ target: any RTCVideoRenderer) { self.target = target }

    var frames: Int { counterLock.withLock { _frames } }
    var size: CGSize { counterLock.withLock { _size } }

    func setSize(_ size: CGSize) {
        counterLock.withLock { _size = size }
        target.setSize(size)
    }

    func renderFrame(_ frame: RTCVideoFrame?) {
        if frame != nil { counterLock.withLock { _frames += 1 } }
        target.renderFrame(frame)
    }
}

/// Reports the first frame the local video track delivers (the first picture the self-view can show), once.
private final class FirstFrameProbe: NSObject, RTCVideoRenderer, @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private let onFirst: @Sendable () -> Void
    init(_ onFirst: @escaping @Sendable () -> Void) { self.onFirst = onFirst }
    func setSize(_ size: CGSize) {}
    func renderFrame(_ frame: RTCVideoFrame?) {
        guard frame != nil, lock.withLock({ defer { fired = true }; return !fired }) else { return }
        onFirst()
    }
}
