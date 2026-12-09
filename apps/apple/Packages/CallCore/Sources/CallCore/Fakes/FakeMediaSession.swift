import Foundation
import AppCore

public final class FakeMediaSession: MediaSession, @unchecked Sendable {
    public let events: AsyncStream<MediaEvent>
    private let continuation: AsyncStream<MediaEvent>.Continuation
    private let lock = NSLock()
    private var _calls: [String] = []
    public var offerSDP = "fake-offer"
    public var answerSDP = "fake-answer"
    public var statsResult = MediaStats()

    public init() { (events, continuation) = AsyncStream.makeStream(of: MediaEvent.self) }
    /// Every `makeOffer` call, in order.
    public var offers: [(receive: AudioProfile, iceRestart: Bool)] { lock.lock(); defer { lock.unlock() }; return _offers }
    private var _offers: [(receive: AudioProfile, iceRestart: Bool)] = []
    public var calls: [String] { lock.lock(); defer { lock.unlock() }; return _calls }
    public func emit(_ event: MediaEvent) { continuation.yield(event) }
    private func recOffer(_ receive: AudioProfile, _ iceRestart: Bool) { lock.lock(); _offers.append((receive, iceRestart)); lock.unlock() }
    private func rec(_ s: String) { lock.lock(); _calls.append(s); lock.unlock() }

    /// The role the last `configure(... caller:)` was given; nil when the plain overload was used.
    public var configuredAsCaller: Bool? { lock.lock(); defer { lock.unlock() }; return _caller }
    private var _caller: Bool?
    /// When set, `configure` throws it.
    public var configureError: Error?
    /// The servers the last `configure` got.
    public var configuredServers: [IceServer]? { lock.withLock { _servers } }
    private var _servers: [IceServer]?
    public func configure(iceServers: [IceServer], policy: IceTransportPolicy, video: Bool) async throws { rec("configure") }
    public func configure(iceServers: [IceServer], policy: IceTransportPolicy, video: Bool, caller: Bool) async throws {
        lock.withLock { _caller = caller; _servers = iceServers }
        rec("configure")
        if let configureError { throw configureError }
    }
    /// What `setRelayOnly` reports.
    public var relayOnlyResult = true
    public func setRelayOnly() async -> Bool { rec("setRelayOnly"); return relayOnlyResult }
    public func makeOffer(receive: AudioProfile, iceRestart: Bool) async throws -> String { rec("makeOffer"); recOffer(receive, iceRestart); return offerSDP }
    public func acceptOffer(_ sdp: String, send: AudioProfile, receive: AudioProfile) async throws -> String { rec("acceptOffer"); return answerSDP }
    public func acceptAnswer(_ sdp: String, send: AudioProfile) async throws { rec("acceptAnswer") }
    public func rollback() async throws { rec("rollback") }
    public func add(_ candidate: IceCandidate) async throws { rec("add") }
    public func setAudioMaxBitrate(_ bps: Int) async { rec("setAudioMaxBitrate(\(bps))") }
    public func setVideo(_ tier: VideoTier?, ceiling: DataMode) async { rec("setVideo(\(tier.map { "\($0)" } ?? "nil"),\(ceiling))") }
    public func setMuted(_ on: Bool) async { rec("setMuted(\(on))") }
    public func setNoiseSuppression(_ mode: NoiseSuppression) async { rec("setNoiseSuppression(\(mode.rawValue))") }
    public func setAudioOpen(_ open: Bool) async { rec("setAudioOpen(\(open))") }
    /// Preview sessions this one made, in order.
    public var previewSessions: [FakeMediaSession] { lock.lock(); defer { lock.unlock() }; return _previews }
    private var _previews: [FakeMediaSession] = []
    public var supportsPreview = true
    public func makePreviewSession() async -> MediaSession? {
        guard supportsPreview else { return nil }
        let p = FakeMediaSession(); p.offerSDP = offerSDP; p.answerSDP = answerSDP
        lock.withLock { _previews.append(p) }
        rec("makePreviewSession")
        return p
    }
    public func adoptCamera(from other: MediaSession) async { rec("adoptCamera") }
    public func stats() async -> MediaStats { rec("stats"); return statsResult }
    public func close() async { rec("close"); continuation.finish() }
}
