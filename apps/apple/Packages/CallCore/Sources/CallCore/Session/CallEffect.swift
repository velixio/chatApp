import Foundation
import AppCore

public enum CallEffect: Sendable, Equatable {
    case sendInvite(CallSignalPayload), sendAnswer(CallSignalPayload), sendSignal(CallSignalPayload)
    case sendDecline, sendHangup
    case configureMedia(policy: IceTransportPolicy, video: Bool)   // engine fetches iceServers first
    case makeOffer(receive: AudioProfile, iceRestart: Bool)        // engine replies with `.localOffer(sdp)`
    case acceptOffer(sdp: String, send: AudioProfile, receive: AudioProfile)  // engine replies with `.localAnswer(sdp)`
    case acceptAnswer(sdp: String, send: AudioProfile)
    case rollback, addCandidate(IceCandidate)
    case setAudioMaxBitrate(Int), setVideo(VideoTier?, ceiling: DataMode), setMuted(Bool), setNoiseSuppression(NoiseSuppression)
    case closeMedia
    /// Reconnect: from now on this call gathers and uses relay candidates only (`MediaSession.setRelayOnly`), before the restart.
    case setRelayOnly(attempt: Int)
    /// Opens the microphone and remote audio (`MediaSession.setAudioOpen(true)`). Never before `call.answered` (caller)
    /// or Accept (callee).
    case openAudio
    // Early video, caller side: one preview connection per ringing callee device.
    case previewAccept(device: String, sdp: String)          // engine replies with `.previewLocalAnswer`
    case previewAddCandidate(device: String, IceCandidate)
    case previewVideo(device: String, on: Bool)
    case previewClose(device: String)
    case previewPromote(device: String)                      // that connection becomes the call's media
    case recordHistory(CallSummary, outgoing: Bool)
    case publish(CallState?)
}
