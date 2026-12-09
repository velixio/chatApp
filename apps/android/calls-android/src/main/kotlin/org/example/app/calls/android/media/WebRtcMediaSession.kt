package org.example.app.calls.android.media

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.util.Log
import androidx.core.content.ContextCompat
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import org.example.app.calls.android.CallService
import org.example.app.calls.policy.AudioProfile
import org.example.app.calls.policy.CapturePlan
import org.example.app.calls.policy.IceTransportPolicy
import org.example.app.calls.policy.MediaStats
import org.example.app.calls.policy.SdpMunger
import org.example.app.calls.policy.VideoLadder
import org.example.app.calls.policy.VideoTier
import org.example.app.calls.session.IceServer
import org.example.app.calls.session.MediaEvent
import org.example.app.calls.session.MediaSession
import org.example.app.contracts.DataMode
import org.example.app.contracts.IceCandidate
import org.example.app.core.settings.NoiseSuppression
import org.example.app.core.settings.UserSettings
import org.webrtc.AddIceObserver
import org.webrtc.AudioCapturePostProcessing
import org.webrtc.AudioSource
import org.webrtc.AudioTrack
import org.webrtc.Camera2Enumerator
import org.webrtc.CameraVideoCapturer
import org.webrtc.DataChannel
import org.webrtc.DefaultVideoDecoderFactory
import org.webrtc.DefaultVideoEncoderFactory
import org.webrtc.EglBase
import org.webrtc.MediaConstraints
import org.webrtc.MediaStream
import org.webrtc.MediaStreamTrack
import org.webrtc.PeerConnection
import org.webrtc.PeerConnectionFactory
import org.webrtc.RTCStatsReport
import org.webrtc.RtpSender
import org.webrtc.RtpTransceiver
import org.webrtc.SdpObserver
import org.webrtc.SessionDescription
import org.webrtc.SurfaceTextureHelper
import org.webrtc.VideoSink
import org.webrtc.VideoSource
import org.webrtc.VideoTrack
import org.webrtc.audio.JavaAudioDeviceModule

/** RNNoise's rate: 480 samples are 10 ms. */
const val RNNOISE_SAMPLE_RATE_HZ = 48_000

class MediaSessionException(message: String) : Exception(message)

/**
 * The process-wide [PeerConnectionFactory] (design §8.1, §8.2): the Opus PLC field trial, WebRTC's own AEC3 and
 * noise suppression with the hardware ones off, RNNoise in the capture hook ([CaptureHook]), hardware H.264 with
 * software VP8 as the fallback.
 */
object WebRtcFactory {
    private var instance: PeerConnectionFactory? = null
    private var egl: EglBase? = null

    @Synchronized
    fun shared(context: Context): PeerConnectionFactory = instance ?: run {
        val app = context.applicationContext
        PeerConnectionFactory.initialize(
            PeerConnectionFactory.InitializationOptions.builder(app)
                .setFieldTrials(AudioSetup.FIELD_TRIALS)
                .createInitializationOptions(),
        )
        val adm = JavaAudioDeviceModule.builder(app)
            // RNNoise needs 48 kHz capture (480-sample frames); some devices and emulators default to 16 kHz.
            .setInputSampleRate(RNNOISE_SAMPLE_RATE_HZ)
            .setUseHardwareAcousticEchoCanceler(AudioSetup.USE_HARDWARE_ACOUSTIC_ECHO_CANCELER)
            .setUseHardwareNoiseSuppressor(AudioSetup.USE_HARDWARE_NOISE_SUPPRESSOR)
            .createAudioDeviceModule()
        val eglBase = EglBase.create().also { egl = it }
        PeerConnectionFactory.builder()
            .setAudioDeviceModule(adm)
            .setAudioProcessingFactory(AudioCapturePostProcessing(CaptureHook.processor()))
            .setVideoEncoderFactory(DefaultVideoEncoderFactory(eglBase.eglBaseContext, true, false))
            .setVideoDecoderFactory(DefaultVideoDecoderFactory(eglBase.eglBaseContext))
            .createPeerConnectionFactory()
            .also { instance = it }
    }

    internal fun eglContext(): EglBase.Context? = egl?.eglBaseContext
}

/**
 * [MediaSession] over WebRTC: Unified Plan, one BUNDLE, Opus audio, and a video line in every call. The Android form of the
 * iPhone's `WebRTCMediaSession` (CallMedia). [settings] gives the noise setting when the call starts.
 */
class WebRtcMediaSession(context: Context, private val settings: UserSettings) : MediaSession {
    private val appContext = context.applicationContext
    private val channel = Channel<MediaEvent>(Channel.UNLIMITED)
    override val events: Flow<MediaEvent> = channel.receiveAsFlow()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val lock = Any()

    // Behind `lock`.
    private var pc: PeerConnection? = null
    private var audioSource: AudioSource? = null
    private var audioTrack: AudioTrack? = null
    private var audioSender: RtpSender? = null
    private var videoSource: VideoSource? = null
    private var videoTrack: VideoTrack? = null
    private var videoSender: RtpSender? = null
    private var videoTrackTaken = false // `addTrack` took the local video track: the peer connection disposes it
    private var firstFrameHandler: (() -> Unit)? = null
    private var firstFrameProbe: VideoSink? = null
    private var lastVideoRequest: Pair<VideoTier?, DataMode>? = null // so the sender gets the tier's limits once it exists
    private var remoteTrack: VideoTrack? = null
    private var remoteAudio: MediaStreamTrack? = null // the other person's audio, disabled until [setAudioOpen]
    private var mainObserver: Observer? = null
    private var iceServers: List<IceServer> = emptyList()
    private var icePolicy = IceTransportPolicy.All
    private var pcConfig: PeerConnection.RTCConfiguration? = null // what `pc` was created with
    private var muted = false
    private var audioOpen = false
    private val previews = LinkedHashMap<String, PreviewConnection>() // early video, caller: one connection per ringing callee device
    private val remoteSinks = SinkSet<VideoSink>()
    private val localSinks = SinkSet<VideoSink>()
    private var pendingTier: VideoTier? = null // video wanted while the camera permission was missing
    private var capturer: CameraVideoCapturer? = null
    private var textureHelper: SurfaceTextureHelper? = null
    private var capturing: VideoTier? = null // the tier whose format the camera runs at
    @Volatile private var captureStarts = 0 // camera starts in this call (the call quality record counts the ones after the first)
    private var lastAdaptedTier: VideoTier? = null // the tier the video source output was last adapted to
    private var lastIcePath: String? = null
    private var sendProfile: AudioProfile? = null
    private var bweAudioBitrate: Int? = null // the Opus cap the estimator ceiling is derived from; null until known
    private var requestedAudioBitrate: Int? = null // the last setAudioMaxBitrate request; renegotiation keeps it
    private var bweVideoBitrate = 0 // the video sender's cap while video is on
    private var bweMax: Int? = null // the ceiling last applied
    private var closed = false
    private var aggregator = MediaStatsAggregator()
    @Volatile private var lastMedia: MediaStats? = null // the last sample, for the stats log line

    private val remoteOn = MutableStateFlow(false)
    private val front = MutableStateFlow(true)
    private val cameraFailed = MutableStateFlow(false)
    private var cameras = 0

    /** What the call screen draws and controls; published while the call has video. */
    private val surface = object : CallVideoSurface {
        // Once per session: the AAR's getEglBaseContext() returns a new object on every read, and the screen keys on it.
        private var egl: EglBase.Context? = null
        override val eglContext: EglBase.Context?
            get() = egl ?: WebRtcFactory.eglContext()?.also { egl = it } // a null read is retried, not kept
        override val remote = feed(remoteSinks) { remoteTrack }
        override val local = feed(localSinks) { videoTrack }
        override val remoteVideoOn: StateFlow<Boolean> = remoteOn.asStateFlow()
        override val cameraCount: Int get() = cameras
        override val frontCamera: StateFlow<Boolean> = front.asStateFlow()
        override val cameraProblem: StateFlow<Boolean> = cameraFailed.asStateFlow()
        override fun flipCamera() = flip()
        override fun cameraPermissionGranted() = retryCapture()
    }

    /** A renderer may attach before its track exists (the picture is published from the tap): it is kept and attached when the track arrives. */
    private fun feed(sinks: SinkSet<VideoSink>, track: () -> VideoTrack?) = object : VideoFeed {
        override fun attach(sink: VideoSink): Boolean = synchronized(lock) {
            if (closed || !sinks.add(sink)) return false
            track()?.addSink(sink)
            true
        }

        override fun detach(sink: VideoSink) {
            synchronized(lock) {
                if (sinks.remove(sink)) track()?.removeSink(sink)
            }
        }
    }

    /** Test hooks: the last audio source made, and a step that runs just before the audio transceiver is added. */
    internal var audioSourceForTesting: AudioSource? = null
    internal var beforeAudioTransceiverForTesting: (() -> Unit)? = null

    /** Test hook: `maxBitrateBps` of the audio sender's first encoding. */
    internal val audioMaxBitrateForTesting: Int?
        get() = synchronized(lock) { audioSender }?.parameters?.encodings?.firstOrNull()?.maxBitrateBps

    /** Test hook: the bandwidth estimator ceiling last applied with `setBitrate`. */
    internal val bweMaxForTesting: Int?
        get() = synchronized(lock) { bweMax }

    /** Test hook: the flattened stats report (the `outbound-rtp` payload counters are not in [MediaStats]). */
    internal suspend fun rawStatsForTesting(): List<RawStat> = rawStats()

    override suspend fun configure(iceServers: List<IceServer>, policy: IceTransportPolicy, video: Boolean, caller: Boolean) {
        synchronized(lock) {
            if (closed) throw MediaSessionException("closed")
            if (pc != null) throw MediaSessionException("already configured")
        }
        val f = WebRtcFactory.shared(appContext)
        synchronized(lock) {
            this.iceServers = iceServers
            icePolicy = policy
        }
        val observer = Observer(null)
        val config = rtcConfig(iceServers, policy, caller)
        val peer = f.createPeerConnection(config, observer) ?: throw MediaSessionException("no peer connection")
        try {
            attach(f, peer, video, config)
        } catch (e: Exception) {
            peer.dispose()
            synchronized(lock) {
                // The peer connection disposed the local video track if it had taken it; otherwise stop the camera and dispose it here.
                // Either way `close` must not dispose it again; the source is still `close`'s.
                val t = videoTrack
                if (!videoTrackTaken && t != null) {
                    stopCapture()
                    firstFrameProbe?.let { t.removeSink(it) }
                    localSinks.forEach { t.removeSink(it) }
                    t.dispose()
                }
                firstFrameProbe = null
                videoTrack = null
                videoTrackTaken = false
            }
            throw e
        }
        synchronized(lock) { mainObserver = observer }
        // Every call has a video line (see [attach]), so the surface and the remote-video monitor exist whatever [video] is.
        // Counting cameras does not open one.
        cameras = try { Camera2Enumerator(appContext).deviceNames.size } catch (_: Exception) { 0 }
        startRemoteVideoMonitor()
        // Under the lock, with the closed check: a close that ran in between must not leave its surface published.
        synchronized(lock) { if (!closed) CallVideo.publish(surface) }
        // The camera may already run (it starts before the peer connection): the sender now gets the tier's limits.
        synchronized(lock) { lastVideoRequest }?.let { (tier, ceiling) -> if (tier != null) setVideo(tier, ceiling) }
    }

    override fun setFirstLocalFrameHandler(handler: () -> Unit) {
        synchronized(lock) { firstFrameHandler = handler }
    }

    /**
     * The camera's video source and track, made once and without a peer connection: the local picture is published and the
     * camera can start at the tap, and the peer connection's video sender takes this same track when it is built.
     * A probe reports the first local frame. Null once closed.
     */
    private fun ensureLocalVideo(): VideoTrack? = synchronized(lock) {
        if (closed) return null
        videoTrack?.let { return it }
        val f = WebRtcFactory.shared(appContext)
        val source = f.createVideoSource(false)
        val track = f.createVideoTrack("video0", source).apply { setEnabled(false) } // off until setVideo(tier)
        val fired = java.util.concurrent.atomic.AtomicBoolean(false)
        val probe = VideoSink { if (fired.compareAndSet(false, true)) synchronized(lock) { firstFrameHandler }?.invoke() }
        track.addSink(probe)
        videoSource = source
        videoTrack = track
        firstFrameProbe = probe
        CallVideo.publish(surface)
        track
    }

    /**
     * Every call negotiates one audio line and one video line, even an audio call ([video] is not used here): that way
     * video can be turned on in the middle of the call with no new offer. Nothing is captured or sent on the video line
     * until [setVideo] is given a tier, and the camera is never opened before that.
     *
     * The senders come from `addTrack`, not `addTransceiver`: when the remote offer is applied, libwebrtc reuses only
     * transceivers made by `addTrack`. With `addTransceiver` the side that answers got new receive-only lines, so it
     * sent nothing and its remote video track was a dead one.
     */
    @Suppress("UNUSED_PARAMETER")
    private fun attach(f: PeerConnectionFactory, peer: PeerConnection, video: Boolean, config: PeerConnection.RTCConfiguration) {
        val noise = settings.noiseSuppression
        CaptureHook.enabled = AudioSetup.processing(noise).rnnoise
        CaptureHook.resetForCall()
        val aSource = f.createAudioSource(audioConstraints(noise)).also { audioSourceForTesting = it }
        var aTrack: AudioTrack? = null
        var aSender: RtpSender? = null
        var vTrack: VideoTrack? = null
        var vSender: RtpSender? = null
        var vRemote: VideoTrack? = null
        try {
            aTrack = f.createAudioTrack("audio0", aSource)
            beforeAudioTransceiverForTesting?.invoke()
            aSender = peer.addTrack(aTrack, STREAM_IDS)
            closeAudio(peer, aSender) // nothing is captured or heard until setAudioOpen(true)
            vTrack = ensureLocalVideo() ?: throw MediaSessionException("closed while configuring")
            val sender = peer.addTrack(vTrack, STREAM_IDS)
            synchronized(lock) { videoTrackTaken = true }
            vSender = sender
            // The transceiver `addTrack` made for the video sender: its receiver is where the other person's video arrives.
            val transceiver = peer.transceivers.first { it.sender.id() == sender.id() }
            vRemote = transceiver.receiver.track() as? VideoTrack
            preferH264(f, transceiver)
            val aRemote = remoteAudioOf(peer, aSender)
            synchronized(lock) {
                remoteAudio = aRemote
                if (closed) throw MediaSessionException("closed while configuring")
                pc = peer
                pcConfig = config
                audioSource = aSource
                audioTrack = aTrack
                audioSender = aSender
                videoSender = vSender
                remoteTrack = vRemote
                // Renderers that attached before the other person's track existed.
                vRemote?.let { t -> remoteSinks.forEach { t.addSink(it) } }
            }
        } catch (e: Exception) {
            // A track a transceiver took is disposed with the peer connection (the caller disposes it); the rest here.
            if (aSender == null) aTrack?.dispose()
            aSource.dispose() // the video source and track are the session's own (`ensureLocalVideo`); `close` disposes them
            throw e
        }
    }

    /** The audio sender sends no track and the other person's audio is disabled, until [setAudioOpen]. */
    private fun closeAudio(peer: PeerConnection, sender: RtpSender) {
        sender.setTrack(null, false)
        remoteAudioOf(peer, sender)?.setEnabled(false)
    }

    private fun remoteAudioOf(peer: PeerConnection, sender: RtpSender): MediaStreamTrack? =
        peer.transceivers.firstOrNull { it.sender.id() == sender.id() }?.receiver?.track()

    override suspend fun setRelayOnly(): Boolean {
        val (peer, created) = synchronized(lock) { pc to pcConfig }
        if (peer == null || created == null) return false
        return try {
            peer.setConfiguration(relayOnlyConfig(created)).also { ok -> if (ok) synchronized(lock) { icePolicy = IceTransportPolicy.Relay } }
        } catch (_: Exception) {
            false
        }
    }

    override suspend fun makeOffer(receive: AudioProfile, iceRestart: Boolean): String {
        val peer = requirePc()
        val constraints = MediaConstraints().apply {
            if (iceRestart) mandatory.add(MediaConstraints.KeyValuePair("IceRestart", "true"))
        }
        val offer = create(peer, offer = true, constraints)
        val munged = SdpMunger.apply(receive, offer)
        setLocal(peer, SessionDescription(SessionDescription.Type.OFFER, munged))
        return munged
    }

    override suspend fun acceptOffer(sdp: String, send: AudioProfile, receive: AudioProfile): String {
        val peer = requirePc()
        // The remote offer's Opus parameters describe what we send; ours go in the answer.
        setRemote(peer, SessionDescription(SessionDescription.Type.OFFER, SdpMunger.apply(send, sdp)))
        applySendProfile(send)
        val answer = create(peer, offer = false, MediaConstraints())
        val munged = SdpMunger.apply(receive, answer)
        setLocal(peer, SessionDescription(SessionDescription.Type.ANSWER, munged))
        return munged
    }

    override suspend fun acceptAnswer(sdp: String, send: AudioProfile) {
        val peer = requirePc()
        setRemote(peer, SessionDescription(SessionDescription.Type.ANSWER, SdpMunger.apply(send, sdp)))
        applySendProfile(send)
    }

    override suspend fun rollback() {
        setLocal(requirePc(), SessionDescription(SessionDescription.Type.ROLLBACK, ""))
    }

    override suspend fun add(candidate: IceCandidate) {
        val peer = requirePc()
        val c = org.webrtc.IceCandidate(candidate.sdpMid ?: "", candidate.sdpMLineIndex, candidate.sdp)
        suspendCancellableCoroutine { k ->
            peer.addIceCandidate(c, object : AddIceObserver {
                override fun onAddSuccess() = k.resume(Unit)
                override fun onAddFailure(error: String) = k.resumeWithException(MediaSessionException("add candidate: $error"))
            })
        }
    }

    override suspend fun setAudioMaxBitrate(bps: Int) {
        val (sender, profile) = synchronized(lock) {
            requestedAudioBitrate = bps
            audioSender to sendProfile
        }
        sender ?: return
        val cap = MediaLogic.senderBitrateCap(bps, profile)
        val params = sender.parameters
        params.encodings.forEach { it.maxBitrateBps = cap }
        sender.setParameters(params)
        applyBweCeiling(audioBitrate = cap)
    }

    override suspend fun setVideo(tier: VideoTier?, ceiling: DataMode) {
        val effective = VideoLadder.effectiveTier(tier, ceiling)
        // Video turned on in a call that started as audio: the call's service must carry the camera type before the camera
        // opens (Android 14). Only when the camera is about to start, not on each quality change. Does nothing when no call service runs.
        if (effective != null && synchronized(lock) { capturing == null }) CallService.cameraGranted(appContext)
        val localTrack = ensureLocalVideo() ?: return // the camera does not wait for the peer connection
        synchronized(lock) {
            lastVideoRequest = tier to ceiling
            val track = localTrack
            val sender = videoSender
            if (effective == null) {
                lastAdaptedTier = null
                track.setEnabled(false)
                pendingTier = null
                cameraFailed.value = false
                stopCapture()
                bweVideoBitrate = 0
                return@synchronized
            }
            val spec = VideoLadder.spec(effective)
            if (sender != null) {
                val params = sender.parameters
                params.encodings.forEach {
                    it.maxBitrateBps = spec.maxBps
                    it.maxFramerate = spec.fps
                }
                sender.setParameters(params)
            }
            // The camera runs at the ceiling's format; a tier inside it only scales the picture down.
            val plan = CapturePlan.decide(effective, ceiling, capturing)
            if (plan.restartCapture) startCapture(plan.captureTier)
            if (plan.restartCapture || lastAdaptedTier != effective) {
                videoSource?.adaptOutputFormat(plan.outputWidth, plan.outputHeight, plan.outputFps)
                lastAdaptedTier = effective
                callLog(plan.logLine(effective))
            }
            track.setEnabled(true)
            bweVideoBitrate = MediaLogic.bweVideoCeiling(effective, ceiling)
        }
        applyBweCeiling()
    }

    override suspend fun setMuted(on: Boolean) {
        synchronized(lock) { muted = on; audioTrack }?.setEnabled(!on)
    }

    override suspend fun setAudioOpen(open: Boolean) {
        val (sender, track, remote) = synchronized(lock) {
            audioOpen = open
            Triple(audioSender, audioTrack, remoteAudio)
        }
        remote?.setEnabled(open)
        sender?.setTrack(if (open) track else null, false)
    }

    // Early video, caller. Each preview connection has its own audio and video lines (as the call's has), so the connection
    // can become the call's own. Its video track reads the call's one video source: one camera, one capturer.

    override suspend fun previewAccept(device: String, sdp: String, send: AudioProfile, receive: AudioProfile): String {
        val f = WebRtcFactory.shared(appContext)
        val (servers, policy, aSource, vSource) = synchronized(lock) {
            if (closed || pc == null) throw MediaSessionException("not configured")
            if (device in previews) throw MediaSessionException("preview exists")
            Quad(iceServers, icePolicy, audioSource ?: throw MediaSessionException("no audio source"), videoSource ?: throw MediaSessionException("no video source"))
        }
        val observer = Observer(device)
        val config = rtcConfig(servers, policy)
        val peer = f.createPeerConnection(config, observer) ?: throw MediaSessionException("no peer connection")
        try {
            val aTrack = f.createAudioTrack("audio0", aSource)
            val aSender = peer.addTrack(aTrack, STREAM_IDS)
            closeAudio(peer, aSender) // a preview never sends audio
            val vTrack = f.createVideoTrack("video0", vSource).apply { setEnabled(false) } // off until previewVideo(on)
            val vSender = peer.addTrack(vTrack, STREAM_IDS)
            val transceiver = peer.transceivers.first { it.sender.id() == vSender.id() }
            preferH264(f, transceiver)
            val connection = PreviewConnection(
                peer, observer, aTrack, aSender, vTrack, vSender, transceiver.receiver.track() as? VideoTrack, remoteAudioOf(peer, aSender), send, config,
            )
            setRemote(peer, SessionDescription(SessionDescription.Type.OFFER, SdpMunger.apply(send, sdp)))
            val answer = create(peer, offer = false, MediaConstraints())
            val munged = SdpMunger.apply(receive, answer)
            setLocal(peer, SessionDescription(SessionDescription.Type.ANSWER, munged))
            synchronized(lock) {
                if (closed) throw MediaSessionException("closed")
                previews[device] = connection
            }
            return munged
        } catch (e: Exception) {
            observer.active = false
            peer.dispose()
            throw e
        }
    }

    override suspend fun previewAdd(device: String, candidate: IceCandidate) {
        val peer = synchronized(lock) { previews[device]?.pc } ?: return
        val c = org.webrtc.IceCandidate(candidate.sdpMid ?: "", candidate.sdpMLineIndex, candidate.sdp)
        suspendCancellableCoroutine { k ->
            peer.addIceCandidate(c, object : AddIceObserver {
                override fun onAddSuccess() = k.resume(Unit)
                override fun onAddFailure(error: String) = k.resumeWithException(MediaSessionException("add preview candidate: $error"))
            })
        }
    }

    /** On: the lowest tier goes out on this connection, and the camera starts if nothing has started it. Off: this connection stops, and the camera if nothing else needs it. */
    override suspend fun previewVideo(device: String, on: Boolean) {
        if (on && synchronized(lock) { capturing == null }) CallService.cameraGranted(appContext)
        synchronized(lock) {
            if (closed) return
            val p = previews[device] ?: return
            if (on) {
                val spec = VideoLadder.spec(VideoTier.P180)
                val params = p.videoSender.parameters
                params.encodings.forEach {
                    it.maxBitrateBps = spec.maxBps
                    it.maxFramerate = spec.fps
                }
                p.videoSender.setParameters(params)
                if (capturing == null) startCapture(VideoTier.P180)
                p.videoTrack.setEnabled(true)
            } else {
                p.videoTrack.setEnabled(false)
            }
            p.sending = on
            if (!on) stopCaptureIfIdle()
        }
    }

    override suspend fun previewClose(device: String) {
        val p = synchronized(lock) {
            val removed = previews.remove(device) ?: return
            removed.observer.active = false
            removed.videoTrack.setEnabled(false)
            stopCaptureIfIdle()
            removed
        }
        p.pc.dispose() // closes the connection and disposes its transceivers and tracks
    }

    override suspend fun previewPromote(device: String) {
        val old: PeerConnection?
        val oldObserver: Observer?
        val promoted: PreviewConnection
        synchronized(lock) {
            if (closed) throw MediaSessionException("closed")
            promoted = previews.remove(device) ?: throw MediaSessionException("no preview connection")
            // The renderers on the screen move to the tracks of the connection that stays.
            val oldRemote = remoteTrack
            val oldLocal = videoTrack
            remoteSinks.forEach { oldRemote?.removeSink(it); promoted.remoteVideo?.addSink(it) }
            localSinks.forEach { oldLocal?.removeSink(it); promoted.videoTrack.addSink(it) }
            old = pc
            oldObserver = mainObserver
            oldObserver?.active = false
            pc = promoted.pc
            pcConfig = promoted.config
            mainObserver = promoted.observer
            promoted.observer.device = null // its events are the call's from now on
            audioTrack = promoted.audioTrack
            audioSender = promoted.audioSender
            videoTrack = promoted.videoTrack
            videoSender = promoted.videoSender
            remoteTrack = promoted.remoteVideo
            remoteAudio = promoted.remoteAudio
            promoted.audioTrack.setEnabled(!muted)
            bweMax = null // the ceiling is applied again on the new connection
            aggregator = MediaStatsAggregator() // its counters start from zero on the new connection
        }
        old?.dispose()
        applySendProfile(promoted.send)
    }

    /** Behind `lock`. The camera stops when no preview sends and the call's own video is off. */
    private fun stopCaptureIfIdle() {
        if (previews.values.none { it.sending } && videoTrack?.enabled() != true) stopCapture()
    }

    /** RNNoise follows the setting at once; WebRTC's own noise suppression is set when the call starts. */
    override suspend fun setNoiseSuppression(mode: NoiseSuppression) {
        CaptureHook.enabled = AudioSetup.processing(mode).rnnoise
    }

    override suspend fun stats(): MediaStats {
        val raw = rawStats()
        // The adaptor reads an estimate at the ceiling as capped.
        return synchronized(lock) {
            aggregator.aggregate(raw, sendingVideo = videoTrack?.enabled() == true).copy(bweCeiling = bweMax?.toDouble(), captureStarts = captureStarts)
                .also { lastMedia = it }
        }
    }

    override suspend fun close() {
        val peer: PeerConnection?
        val toClose: List<PreviewConnection>
        synchronized(lock) {
            if (closed) return
            closed = true
            CallVideo.clear(surface) // the screen lets go of its renderers
            // Renderers come off the tracks before the peer connection disposes them.
            remoteSinks.closeAll { remoteTrack?.removeSink(it) }
            localSinks.closeAll { videoTrack?.removeSink(it) }
            firstFrameProbe?.let { videoTrack?.removeSink(it) }
            firstFrameProbe = null
            remoteTrack = null
            stopCapture()
            peer = pc
            pc = null
            mainObserver?.active = false
            toClose = previews.values.toList()
            previews.clear()
            toClose.forEach { it.observer.active = false }
        }
        scope.cancel()
        toClose.forEach { it.pc.dispose() }
        peer?.dispose() // closes the connection and disposes its transceivers and tracks
        synchronized(lock) {
            if (peer == null) videoTrack?.dispose() // no peer connection took it: dispose it here
            videoSource?.dispose()
            audioSource?.dispose()
            textureHelper?.dispose()
            audioTrack = null; audioSender = null; audioSource = null
            videoTrack = null; videoSender = null; videoSource = null; textureHelper = null
        }
        channel.close()
    }

    // Internals

    /** Records the negotiated send profile and re-applies the ceiling with the current Opus cap (a lower request survives renegotiation). */
    private fun applySendProfile(send: AudioProfile) {
        val requested = synchronized(lock) {
            sendProfile = send
            requestedAudioBitrate
        }
        applyBweCeiling(audioBitrate = MediaLogic.senderBitrateCap(requested ?: send.maxAverageBitrate, send))
    }

    /**
     * Caps WebRTC's bandwidth estimate (and with it the pacer's padding and the probes) at the mode's wire budget, plus
     * the video cap while video is on. Applied whenever the send profile, the Opus cap or the video tier changes.
     */
    private fun applyBweCeiling(audioBitrate: Int? = null) {
        val (peer, max) = synchronized(lock) {
            if (audioBitrate != null) bweAudioBitrate = audioBitrate
            val audio = bweAudioBitrate ?: return
            val max = MediaLogic.bweMaxBitrate(audio, bweVideoBitrate)
            if (max == bweMax) return
            bweMax = max
            pc to max
        }
        peer?.setBitrate(null, null, max)
    }

    private fun requirePc(): PeerConnection = synchronized(lock) { pc } ?: throw MediaSessionException("not configured")

    private companion object {
        val STREAM_IDS = listOf("call")
    }

    private fun audioConstraints(noise: NoiseSuppression): MediaConstraints {
        val p = AudioSetup.processing(noise)
        return MediaConstraints().apply {
            mandatory.add(MediaConstraints.KeyValuePair("googEchoCancellation", p.echoCancellation.toString()))
            mandatory.add(MediaConstraints.KeyValuePair("googNoiseSuppression", p.webRtcNoiseSuppression.toString()))
            mandatory.add(MediaConstraints.KeyValuePair("googAutoGainControl", "true"))
            mandatory.add(MediaConstraints.KeyValuePair("googHighpassFilter", "true"))
        }
    }

    /** H.264 constrained baseline first (design §8.2); a codec list WebRTC refuses leaves its default order. */
    private fun preferH264(f: PeerConnectionFactory, transceiver: RtpTransceiver) {
        val codecs = f.getRtpSenderCapabilities(MediaStreamTrack.MediaType.MEDIA_TYPE_VIDEO).codecs
        transceiver.setCodecPreferences(VideoCodecOrder.order(codecs) { VideoCodec(it.name, it.parameters ?: emptyMap()) })
    }

    // Behind `lock`. Without the camera permission nothing starts: the call goes on as audio and the screen is told.
    private fun startCapture(tier: VideoTier) {
        val source = videoSource ?: return
        if (ContextCompat.checkSelfPermission(appContext, Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            pendingTier = tier
            cameraFailed.value = true
            return
        }
        pendingTier = null
        val spec = VideoLadder.spec(tier)
        val cam = capturer ?: run {
            val enumerator = Camera2Enumerator(appContext)
            val name = enumerator.deviceNames.firstOrNull { enumerator.isFrontFacing(it) }
                ?: enumerator.deviceNames.firstOrNull() ?: run { cameraFailed.value = true; return }
            val helper = SurfaceTextureHelper.create("CallCamera", WebRtcFactory.eglContext())
                ?: run { cameraFailed.value = true; return }
            front.value = enumerator.isFrontFacing(name)
            val created = enumerator.createCapturer(name, object : CameraVideoCapturer.CameraEventsHandler {
                override fun onCameraError(errorDescription: String) { cameraFailed.value = true }
                override fun onCameraDisconnected() { cameraFailed.value = true }
                override fun onCameraFreezed(errorDescription: String) = Unit
                override fun onCameraOpening(cameraName: String) = Unit
                override fun onFirstFrameAvailable() { cameraFailed.value = false }
                override fun onCameraClosed() = Unit
            })
            if (created == null) {
                helper.dispose()
                cameraFailed.value = true
                return
            }
            created.also {
                it.initialize(helper, appContext, source.capturerObserver)
                textureHelper = helper
                capturer = it
            }
        }
        cameraFailed.value = false
        if (capturing == null) {
            cam.startCapture(spec.width, spec.height, spec.fps)
            captureStarts++
        } else cam.changeCaptureFormat(spec.width, spec.height, spec.fps)
        capturing = tier
    }

    /** The permission arrived after video was asked for: starts the camera at the tier that was waiting. */
    private fun retryCapture() {
        val started = synchronized(lock) {
            if (closed) return
            val tier = pendingTier ?: return
            startCapture(tier)
            capturing != null
        }
        // The call's service started without the camera type; add it now (Android 14 cuts a camera without it in the background).
        if (started) CallService.cameraGranted(appContext)
    }

    private fun flip() {
        val cam = synchronized(lock) { if (closed || capturing == null) null else capturer } ?: return
        cam.switchCamera(object : CameraVideoCapturer.CameraSwitchHandler {
            override fun onCameraSwitchDone(isFrontCamera: Boolean) { front.value = isFrontCamera }
            override fun onCameraSwitchError(errorDescription: String) = Unit
        })
    }

    // Behind `lock`.
    private fun stopCapture() {
        if (capturing != null) {
            try {
                capturer?.stopCapture()
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
            }
            capturing = null
        }
        if (closed) {
            capturer?.dispose()
            capturer = null
        }
    }

    /** Logs the selected candidate pair's types (never addresses); [onlyIfChanged] skips a repeat of the last line. */
    private fun logIcePath(onlyIfChanged: Boolean) {
        scope.launch {
            val line = CallDiagnostics.icePathLine(rawStats()) ?: return@launch
            val same = synchronized(lock) { (line == lastIcePath).also { lastIcePath = line } }
            if (!(onlyIfChanged && same)) callLog(line)
        }
    }

    private fun callLog(line: String) {
        Log.i("Calls", line)
    }

    private suspend fun rawStats(): List<RawStat> {
        // getStats is called under the lock, after the closed check, so close() cannot dispose the connection in between.
        val report: RTCStatsReport = suspendCancellableCoroutine<RTCStatsReport?> { k ->
            val started = synchronized(lock) {
                val peer = pc
                if (closed || peer == null || !k.isActive) false else {
                    peer.getStats { r -> if (k.isActive) runCatching { k.resume(r) } } // at most once; a late report after cancel is dropped
                    true
                }
            }
            if (!started && k.isActive) k.resume(null)
        } ?: return emptyList()
        return report.statsMap.values.map { StatsMapper.flatten(it.id, it.type, it.members) }
    }

    /** Polls the inbound video frame counter and emits [MediaEvent.RemoteVideo] when the peer starts or stops sending. */
    private fun startRemoteVideoMonitor() {
        scope.launch {
            val detector = RemoteVideoDetector()
            var n = 0
            while (isActive) {
                delay(1_000)
                val report = rawStats()
                val frames = report.firstOrNull { it.type == "inbound-rtp" && it.strings["kind"] == "video" }?.numbers?.get("framesDecoded")
                // Every 2 s while video is on either way.
                if (++n % 2 == 0 && (remoteOn.value || synchronized(lock) { videoTrack?.enabled() == true })) {
                    CallDiagnostics.videoStatsLine(report, lastMedia)?.let { callLog(it) }
                }
                detector.sample(frames)?.let {
                    remoteOn.value = it
                    channel.trySend(MediaEvent.RemoteVideo(it))
                }
            }
        }
    }

    private suspend fun create(peer: PeerConnection, offer: Boolean, constraints: MediaConstraints): String =
        suspendCancellableCoroutine { k ->
            val observer = object : SdpObserverAdapter() {
                override fun onCreateSuccess(sdp: SessionDescription) = k.resume(sdp.description)
                override fun onCreateFailure(error: String) = k.resumeWithException(MediaSessionException("create: $error"))
            }
            if (offer) peer.createOffer(observer, constraints) else peer.createAnswer(observer, constraints)
        }

    private suspend fun setLocal(peer: PeerConnection, d: SessionDescription) = suspendCancellableCoroutine { k ->
        peer.setLocalDescription(setObserver(k), d)
    }

    private suspend fun setRemote(peer: PeerConnection, d: SessionDescription) = suspendCancellableCoroutine { k ->
        peer.setRemoteDescription(setObserver(k), d)
    }

    private fun setObserver(k: kotlinx.coroutines.CancellableContinuation<Unit>) = object : SdpObserverAdapter() {
        override fun onSetSuccess() = k.resume(Unit)
        override fun onSetFailure(error: String) = k.resumeWithException(MediaSessionException("set description: $error"))
    }

    private open class SdpObserverAdapter : SdpObserver {
        override fun onCreateSuccess(sdp: SessionDescription) = Unit
        override fun onSetSuccess() = Unit
        override fun onCreateFailure(error: String) = Unit
        override fun onSetFailure(error: String) = Unit
    }

    /** One preview connection of a caller (early video). */
    private class PreviewConnection(
        val pc: PeerConnection,
        val observer: Observer,
        val audioTrack: AudioTrack,
        val audioSender: RtpSender,
        val videoTrack: VideoTrack,
        val videoSender: RtpSender,
        val remoteVideo: VideoTrack?,
        val remoteAudio: MediaStreamTrack?,
        val send: AudioProfile,
        val config: PeerConnection.RTCConfiguration,
        var sending: Boolean = false,
    )

    private data class Quad<A, B, C, D>(val a: A, val b: B, val c: C, val d: D)

    /**
     * A connection's events. A preview connection (`device` set) reports as [MediaEvent.PreviewIce] and
     * [MediaEvent.PreviewCandidate]; once promoted, `device` is null and it reports as the call's own. A connection that
     * was closed or replaced ([active] false) reports nothing.
     */
    private inner class Observer(@Volatile var device: String?) : PeerConnection.Observer {
        @Volatile var active = true

        override fun onIceConnectionChange(state: PeerConnection.IceConnectionState) {
            if (!active) return
            val d = device
            if (d == null) {
                callLog(CallDiagnostics.iceStateLine(state.name))
                if (state == PeerConnection.IceConnectionState.CONNECTED) logIcePath(onlyIfChanged = false)
            }
            MediaLogic.iceState(state.name)?.let { channel.trySend(if (d == null) MediaEvent.IceStateChanged(it) else MediaEvent.PreviewIce(d, it)) }
        }

        override fun onIceCandidate(candidate: org.webrtc.IceCandidate) {
            if (!active) return
            val c = IceCandidate(candidate.sdp, candidate.sdpMid, candidate.sdpMLineIndex)
            val d = device
            channel.trySend(if (d == null) MediaEvent.LocalCandidate(c) else MediaEvent.PreviewCandidate(d, c))
        }

        override fun onSelectedCandidatePairChanged(event: org.webrtc.CandidatePairChangeEvent) {
            if (active && device == null) logIcePath(onlyIfChanged = true)
        }

        override fun onSignalingChange(state: PeerConnection.SignalingState) = Unit
        override fun onIceConnectionReceivingChange(receiving: Boolean) = Unit
        override fun onIceGatheringChange(state: PeerConnection.IceGatheringState) = Unit
        override fun onIceCandidatesRemoved(candidates: Array<out org.webrtc.IceCandidate>) = Unit
        override fun onAddStream(stream: MediaStream) = Unit
        override fun onRemoveStream(stream: MediaStream) = Unit
        override fun onDataChannel(channel: DataChannel) = Unit
        override fun onRenegotiationNeeded() = Unit
    }
}

/** The configuration a peer connection is created with. */
internal fun rtcConfig(iceServers: List<IceServer>, policy: IceTransportPolicy, caller: Boolean = false) = PeerConnection.RTCConfiguration(
    iceServers.map {
        PeerConnection.IceServer.builder(it.urls).setUsername(it.username).setPassword(it.credential).createIceServer()
    },
).apply {
    sdpSemantics = PeerConnection.SdpSemantics.UNIFIED_PLAN
    continualGatheringPolicy = PeerConnection.ContinualGatheringPolicy.GATHER_CONTINUALLY
    bundlePolicy = PeerConnection.BundlePolicy.MAXBUNDLE
    rtcpMuxPolicy = PeerConnection.RtcpMuxPolicy.REQUIRE
    iceCandidatePoolSize = org.example.app.calls.session.CallPhaseTimer.candidatePoolSize(caller)
    iceTransportsType = when (policy) {
        IceTransportPolicy.Relay -> PeerConnection.IceTransportsType.RELAY
        IceTransportPolicy.All -> PeerConnection.IceTransportsType.ALL
    }
}

/**
 * Relay-only for a live connection: the configuration the connection was created with, with only the transport type
 * changed (a different candidate pool size or server list would make `setConfiguration` refuse it).
 */
internal fun relayOnlyConfig(created: PeerConnection.RTCConfiguration): PeerConnection.RTCConfiguration =
    created.apply { iceTransportsType = PeerConnection.IceTransportsType.RELAY }
