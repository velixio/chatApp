package org.example.app.core.calls

import kotlinx.coroutines.flow.StateFlow

enum class CallEndReason { HungUp, ConnectionLost, Declined, Missed, AnsweredElsewhere, Failed,
    /** The server has calls switched off: nothing was placed and no call line is written. */
    Unavailable,
    /** The account is suspended on this server: nothing was placed and no call line is written. */
    AccountSuspended }

sealed interface CallPhase {
    data object Connecting : CallPhase
    data object Active : CallPhase
    data object Reconnecting : CallPhase
    /** Outgoing call, waiting for the other person to answer. */
    data object Ringing : CallPhase
    /** A ringing call shown in the app. */
    data object Incoming : CallPhase
    data class Ended(val reason: CallEndReason) : CallPhase
}

enum class CallQuality(val titleKey: String) {
    Good("call_quality_good"),
    Weak("call_quality_weak"),
}

/** Explains what the app did when the network changed. The UI resolves `textKey` from string resources. */
enum class CallBanner(val textKey: String) {
    VideoLowered("call_banner_video_lowered"),
    AudioOnly("call_banner_audio_only"),
    Reconnecting("call_banner_reconnecting"),
    ConnectionLost("call_banner_connection_lost"),
}

data class CallState(
    val contactId: String,
    val phase: CallPhase,
    val isVideoCall: Boolean,
    val isVideoOn: Boolean,
    val effectiveMode: DataMode,
    val network: NetworkType,
    val isMuted: Boolean = false,
    val isSpeakerOn: Boolean = false,
    val quality: CallQuality = CallQuality.Good,
    val banner: CallBanner? = null,
    val elapsed: Double = 0.0,
    val bytesUsed: Long = 0,
    val inCallPreference: ModePreference? = null,
    /** Incoming video call: the caller's video is arriving before the answer (early video). */
    val isPreviewing: Boolean = false,
    /** A video call whose camera did not start because this device's mode is Data saver or Ultra-low, and the person has not touched video since. */
    val videoOffForData: Boolean = false,
    /** Caller, before the answer: the callee's phone is ringing (the server said so). The label only; no transition depends on it. */
    val calleeRinging: Boolean = false,
) {
    val isEnded: Boolean get() = phase is CallPhase.Ended

    /** Whole seconds on the call clock; the UI formats it. */
    val elapsedSeconds: Long get() = elapsed.toLong()
}

/** Runs calls. `SimulatedCallEngine` now; the WebRTC engine after Phase 0. `state` is null when there is no call. */
interface CallEngine {
    val state: StateFlow<CallState?>
    /** True while a hang-up is still being sent (it is tried again for up to 10 s): the app keeps its socket open and the call service running. */
    val hangupPending: StateFlow<Boolean> get() = NoHangupPending
    fun start(contactId: String, video: Boolean)
    fun answer(video: Boolean)
    fun decline()
    fun hangUp()
    fun setMode(preference: ModePreference)
    fun setMuted(on: Boolean)
    fun setSpeaker(on: Boolean)
    fun setVideo(on: Boolean)
    fun setNetwork(type: NetworkType)
    /** Forgets a finished call. */
    fun reset()
    /** The incoming-call screen is on screen (true) or gone (false): only then can a caller's video be shown before the answer. */
    fun setPreviewVisible(visible: Boolean) {}
}

private val NoHangupPending: StateFlow<Boolean> = kotlinx.coroutines.flow.MutableStateFlow(false)
