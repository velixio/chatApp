import Foundation
import AppCore

public struct AudioProfile: Sendable, Equatable {
    public var mode: DataMode
    public var maxAverageBitrate: Int, ptime: Int, maxPlaybackRate: Int, wireBudget: Int
    public var inbandFEC: Bool, dtx: Bool
    public init(mode: DataMode, maxAverageBitrate: Int, ptime: Int, maxPlaybackRate: Int, wireBudget: Int,
                inbandFEC: Bool, dtx: Bool) {
        self.mode = mode; self.maxAverageBitrate = maxAverageBitrate; self.ptime = ptime
        self.maxPlaybackRate = maxPlaybackRate; self.wireBudget = wireBudget
        self.inbandFEC = inbandFEC; self.dtx = dtx
    }
}

public enum MediaEvent: Sendable, Equatable {
    case localCandidate(IceCandidate)
    case iceState(IceState)
    case remoteVideo(Bool)
}

public protocol MediaSession: AnyObject, Sendable {
    var events: AsyncStream<MediaEvent> { get }
    func configure(iceServers: [IceServer], policy: IceTransportPolicy, video: Bool) async throws
    /// `caller` is true for the side that rings: it gathers candidates during the ring (`MediaLogic.candidatePoolSize`).
    /// The callee gathers nothing until it has its offer. The default ignores the role.
    func configure(iceServers: [IceServer], policy: IceTransportPolicy, video: Bool, caller: Bool) async throws
    /// Reports the first local camera frame (for the call's phase timing), once. A session that cannot may ignore it.
    func setFirstLocalFrameHandler(_ handler: @escaping @Sendable () -> Void)
    func makeOffer(receive: AudioProfile, iceRestart: Bool) async throws -> String
    func acceptOffer(_ sdp: String, send: AudioProfile, receive: AudioProfile) async throws -> String
    func acceptAnswer(_ sdp: String, send: AudioProfile) async throws
    func rollback() async throws
    func add(_ candidate: IceCandidate) async throws
    func setAudioMaxBitrate(_ bps: Int) async
    /// Reconnect: from now on this connection uses relay candidates only (ICE transport policy `relay`); it takes
    /// effect with the next ICE restart and lasts until the call ends. Never goes back.
    /// Returns whether the connection accepted the new configuration.
    @discardableResult func setRelayOnly() async -> Bool
    /// `ceiling` is the call's data-mode ceiling (own setting and peer's, whichever is lower); the tier must be clamped to it.
    func setVideo(_ tier: VideoTier?, ceiling: DataMode) async
    func setMuted(_ on: Bool) async
    func setNoiseSuppression(_ mode: NoiseSuppression) async
    /// `configure` leaves the microphone detached and the other side's audio off, so nothing is captured, sent or
    /// played before the call is answered. `true` attaches the microphone and turns the other side's audio on.
    func setAudioOpen(_ open: Bool) async
    /// Early video, caller: a second connection for one callee device that shares this session's camera and sends
    /// video only. Nil when the media layer cannot do that.
    func makePreviewSession() async -> MediaSession?
    /// Early video, caller: this session (a preview connection that is becoming the call) takes the running camera
    /// from `other`, the session it replaces, so that closing `other` does not stop the capture.
    func adoptCamera(from other: MediaSession) async
    func stats() async -> MediaStats
    func close() async
}

public extension MediaSession {
    /// Called once, when the camera's first frame reaches the local picture. The default never calls it.
    func setFirstLocalFrameHandler(_ handler: @escaping @Sendable () -> Void) {}
    func configure(iceServers: [IceServer], policy: IceTransportPolicy, video: Bool, caller: Bool) async throws {
        try await configure(iceServers: iceServers, policy: policy, video: video)
    }
    func setRelayOnly() async -> Bool { false }
    /// A session that cannot share its camera makes no preview connections.
    func makePreviewSession() async -> MediaSession? { nil }
    func adoptCamera(from other: MediaSession) async {}
}
