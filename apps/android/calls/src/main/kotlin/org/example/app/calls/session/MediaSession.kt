package org.example.app.calls.session

import kotlinx.coroutines.flow.Flow
import org.example.app.calls.policy.AudioProfile
import org.example.app.calls.policy.IceTransportPolicy
import org.example.app.calls.policy.MediaStats
import org.example.app.calls.policy.VideoTier
import org.example.app.contracts.DataMode
import org.example.app.contracts.IceCandidate
import org.example.app.core.settings.NoiseSuppression

/** A STUN or TURN server from `GET /v1/turn` (server design §7.4). */
data class IceServer(val urls: List<String>, val username: String, val credential: String)

/**
 * One call's peer connection. Mirrors the iPhone's `MediaSession` (CallCore). The engine runs [CallEffect]s on
 * it; only SDP that passed the fingerprint check reaches [acceptOffer] or [acceptAnswer]. Task E5 provides the
 * WebRTC implementation.
 */
interface MediaSession {
    val events: Flow<MediaEvent>
    /** [caller] is true for the side that rings: it gathers candidates during the ring ([CallPhaseTimer.candidatePoolSize]). */
    suspend fun configure(iceServers: List<IceServer>, policy: IceTransportPolicy, video: Boolean, caller: Boolean = false)

    /** Called once, when the camera's first frame reaches the local picture (the call's phase timing). The default never calls it. */
    fun setFirstLocalFrameHandler(handler: () -> Unit) {}
    /**
     * Reconnect: from now on this connection uses relay candidates only (ICE transport policy relay); it takes effect with
     * the next ICE restart and lasts until the call ends. Returns false when the configuration was refused or is not supported; the normal
     * restart goes on either way.
     */
    suspend fun setRelayOnly(): Boolean = false
    suspend fun makeOffer(receive: AudioProfile, iceRestart: Boolean): String
    suspend fun acceptOffer(sdp: String, send: AudioProfile, receive: AudioProfile): String
    suspend fun acceptAnswer(sdp: String, send: AudioProfile)
    suspend fun rollback()
    suspend fun add(candidate: IceCandidate)
    suspend fun setAudioMaxBitrate(bps: Int)

    /** `ceiling` is the call's data-mode ceiling (own setting and the peer's, whichever is lower); the tier must be clamped to it. */
    suspend fun setVideo(tier: VideoTier?, ceiling: DataMode)
    /**
     * Audio is closed from [configure] on: the microphone is not attached and incoming audio is disabled. This opens
     * both. The machine asks for it only after the answer (callee) or `call.answered` (caller).
     */
    suspend fun setAudioOpen(open: Boolean) {}

    // Early video, caller. One preview connection per ringing callee device, all from the call's one camera source.

    /** Sets the device's offer on a new connection (video only, sent at the lowest tier once [previewVideo] turns it on) and returns the answer. */
    suspend fun previewAccept(device: String, sdp: String, send: AudioProfile, receive: AudioProfile): String =
        throw UnsupportedOperationException("no preview connections")

    suspend fun previewAdd(device: String, candidate: IceCandidate) {}
    suspend fun previewVideo(device: String, on: Boolean) {}
    suspend fun previewClose(device: String) {}

    /** The device's preview connection becomes this session's connection. The unused one is closed. */
    suspend fun previewPromote(device: String) {}

    suspend fun setMuted(on: Boolean)
    suspend fun setNoiseSuppression(mode: NoiseSuppression)
    suspend fun stats(): MediaStats
    suspend fun close()
}

/** Makes a fresh [MediaSession] for each call. */
fun interface MediaSessionFactory {
    fun create(): MediaSession
}
