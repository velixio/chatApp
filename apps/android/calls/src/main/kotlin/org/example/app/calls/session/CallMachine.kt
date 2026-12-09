package org.example.app.calls.session

import kotlinx.coroutines.CancellationException
import org.example.app.calls.policy.AudioProfile
import org.example.app.calls.policy.IceState
import org.example.app.calls.policy.QualityAdaptor
import org.example.app.calls.policy.ReconnectAction
import org.example.app.calls.policy.RelayEscalation
import org.example.app.calls.policy.ReconnectPolicy
import org.example.app.calls.policy.RelayDecision
import org.example.app.calls.policy.VideoLadder
import org.example.app.calls.policy.VideoTier
import org.example.app.contracts.CallSealException
import org.example.app.contracts.CallSignalPayload
import org.example.app.contracts.CallSignalPayload.Kind
import org.example.app.contracts.CallSignalSealer
import org.example.app.contracts.DataMode
import org.example.app.contracts.IceCandidate
import org.example.app.core.calls.CallBanner
import org.example.app.core.calls.CallEndReason
import org.example.app.core.calls.CallPhase
import org.example.app.core.calls.CallQuality
import org.example.app.core.calls.CallState
import org.example.app.core.calls.DataModePolicy
import org.example.app.core.calls.NetworkType
import org.example.app.core.chats.CallSummary
import org.example.app.core.chats.Contact
import org.example.app.calls.policy.CallBanner as PolicyBanner
import org.example.app.calls.policy.CallQuality as PolicyQuality
import org.example.app.calls.policy.IPHiding as PolicyIPHiding
import org.example.app.core.calls.DataMode as CoreMode

/**
 * The 1:1 call state machine, caller and callee: events in, effects out, no I/O ([handle]). A port of the
 * iPhone's `CallSessionMachine` (CallCore), transition for transition, with calling/lane-k's push binding
 * and local-failure rule.
 *
 * [ingest] adds the receiver checks of docs/protocol/calls.md for a server frame: it opens the payload with
 * [sealer] (decryption, sender account), drops one whose `callID` differs from the frame's, and lets each
 * frame carry only the kinds that travel in it. The rest (device binding, state, fingerprint) is in [handle].
 *
 * Not thread-safe: the engine calls it from one coroutine at a time.
 */
class CallMachine(context: CallContext, private val sealer: CallSignalSealer, private val clock: Clock) {
    companion object {
        /** Caps for what a peer can make us buffer before a call is answered. */
        const val MAX_EARLY_DEVICES = 8
        const val MAX_EARLY_CANDIDATES_PER_DEVICE = 64
        const val MAX_PENDING_LOCAL_CANDIDATES = 64

        /** Early video: one preview connection per ringing callee device, at most this many. */
        const val MAX_PREVIEW_DEVICES = 4

        /** Restarts are coalesced: one in flight at a time, and a peer's requests are honoured at most once per window. */
        private const val RESTART_WINDOW_MS = ReconnectPolicy.RETRY_EVERY_MS
        private const val STALE_ANSWER_AFTER_MS = 10_000L

        /** The server ends an unanswered ring as `missed` after 45 s; a caller waits that long plus a grace period. */
        const val SERVER_RING_LIMIT_MS = 45_000L
        const val RING_GRACE_MS = 5_000L
        const val RING_DEADLINE_MS = SERVER_RING_LIMIT_MS + RING_GRACE_MS

        /** From `call.answered` (caller) or the user's answer (callee) until the call is Active. */
        const val SETUP_DEADLINE_MS = 30_000L

        private const val MAX_REMEMBERED_ENDED_CALLS = 32

        /** `offer` travels only in `call.answer` (so it arrives with `call.answered`); the rest only in `call.signal`. */
        private val answeredKinds = setOf(Kind.offer)
        private val signalKinds = setOf(
            Kind.answer, Kind.candidate, Kind.renegotiate, Kind.renegotiateAnswer, Kind.modeChange,
            Kind.previewOffer, Kind.previewAnswer, Kind.previewStop,
        )

        private fun reason(server: String): CallEndReason = when (server) {
            "declined" -> CallEndReason.Declined
            "missed" -> CallEndReason.Missed
            "hangup" -> CallEndReason.HungUp
            "answered_elsewhere" -> CallEndReason.AnsweredElsewhere
            else -> CallEndReason.Failed
        }
    }

    var state: CallState? = null
        private set

    private var context = context
    private var callID = ""
    private var contactID = ""
    private var outgoing = true
    private var adaptor = QualityAdaptor(DataMode.UltraLow, videoWanted = false)
    private var reconnect = ReconnectPolicy(isCaller = true)
    private var escalation = RelayEscalation()
    private var peerCeiling: DataMode? = null

    private var answeringDevice: String? = null
    private var remoteDescriptionSet = false
    /** Normalised (see [Fingerprint.normalise]). */
    private var pinnedFingerprint: String? = null
    private var renegotiateOutstanding = false
    private var answerSent = false
    private var answerRequested = false          // callee: the user answered
    private var localOfferSDP: String? = null     // callee: our prewarmed offer
    private var pendingRenegotiateSince: Long? = null   // accepted a renegotiate offer, owe the answer
    private var outstandingSince: Long? = null          // our renegotiate offer is out, answer not yet accepted
    private var lastHonouredRequest: Long? = null       // caller: last restart request we acted on
    private var videoStartsOff = false
    /** The send profile the current remote description was set with; a change of ptime, FEC or DTX needs a renegotiation. */
    private var negotiatedSend: AudioProfile? = null
    private val pendingLocalCandidates = mutableListOf<IceCandidate>()
    /** Remote candidates received before we can use them, by sending device. */
    private val earlyRemoteCandidates = LinkedHashMap<String, MutableList<IceCandidate>>()
    private var activeSince: Long? = null
    private var ringingSince: Long? = null     // when the ring went out (caller) or came in (callee)
    private var setupSince: Long? = null       // caller: call.answered; callee: the user answered
    /** Calls that ended on this device, so a replayed ring for one of them does nothing. */
    private val endedCalls = LinkedHashSet<String>()
    private var everActive = false
    private var lastSentMode: DataMode? = null
    private var lastSentTier: VideoTier? = null
    /** The ceiling the media layer last got with a [CallEffect.SetVideo]. */
    private var lastSentCeiling: DataMode? = null

    // Early video (docs/protocol/calls.md). Caller and callee share `ringPreview`: the ring said a preview may stream.
    private class Preview(val fingerprint: String?, var send: AudioProfile? = null, var answered: Boolean = false, var iceUp: Boolean = false, var stopped: Boolean = false)
    private var ringPreview = false
    /** Callee: `previewOffer` went out; it stays out after a stop (a device's second offer would be ignored). */
    private var previewSent = false
    private var previewStopped = false
    /** Callee: the connection prepared while ringing is up. */
    private var iceUp = false
    /** Caller: one entry per callee device with a preview connection, in the order their offers came. */
    private val previews = LinkedHashMap<String, Preview>()
    private val previewDevicesSeen = HashSet<String>()
    /** Caller: the answering device's preview connection is the call's media; its `offer` still has to be checked. */
    private var promoted = false
    private var promotedOfferChecked = false
    private var promotedIceUp = false

    fun handle(event: CallEvent): List<CallEffect> = when (event) {
        is CallEvent.Start -> start(event.contact, event.video, event.callID)
        is CallEvent.Incoming -> incoming(event.callID, event.contact, event.fromDeviceID, event.ring)
        is CallEvent.Answer -> answer(event.video)
        CallEvent.Decline -> decline()
        CallEvent.Hangup -> hangup()
        is CallEvent.SetPreference -> setPreference(event)
        is CallEvent.SetVideo -> setVideo(event.on)
        is CallEvent.SetMuted -> live { it.copy(isMuted = event.on) }?.let { it + CallEffect.SetMuted(event.on) } ?: emptyList()
        is CallEvent.SetSpeaker -> live { it.copy(isSpeakerOn = event.on) } ?: emptyList()
        is CallEvent.Server -> server(event.event)
        is CallEvent.Status -> status(event.callID, event.status)
        is RemoteSignal -> remote(event.payload, event.fromDeviceID)
        is RemoteSignalRejected -> {
            val answering = answeringDevice
            if (answering != null && event.fromDeviceID == answering) end(CallEndReason.Failed, notifyServer = true) else emptyList()
        }
        is CallEvent.Media -> media(event.event)
        is CallEvent.LocalOffer -> localOffer(event.sdp)
        is CallEvent.LocalAnswer -> localAnswer(event.sdp)
        is CallEvent.LocalPreviewAnswer -> localPreviewAnswer(event.device, event.sdp)
        is CallEvent.Stats -> stats(event)
        is CallEvent.RelayAvailable -> { escalation.setRelayAvailable(event.on); emptyList() }
        CallEvent.PathChanged -> reconnectActions(reconnect.pathChanged(clock.nowMs()))
        CallEvent.LocalFailure -> localFailure()
        CallEvent.Tick -> tick()
        is CallEvent.ContextChanged -> contextChanged(event.context)
    }

    /**
     * A server frame for this call. Payloads are opened as sent by the call's contact before [handle] sees them;
     * one that fails to open becomes [RemoteSignalRejected]. Rings are the engine's business and are ignored.
     */
    suspend fun ingest(event: CallServerEvent): List<CallEffect> {
        if (event is CallServerEvent.Ring || event.callID != callID || !isLive) return emptyList()
        return when (event) {
            is CallServerEvent.Ended -> handle(CallEvent.Server(event))
            is CallServerEvent.Answered -> {
                val fx = handle(CallEvent.Server(event))
                if (outgoing && isLive && answeringDevice == event.deviceID) {
                    fx + open(event.callID, event.deviceID, event.payload, answeredKinds)
                } else {
                    fx
                }
            }
            is CallServerEvent.Signal -> open(event.callID, event.fromDeviceID, event.payload, signalKinds)
            is CallServerEvent.Ringing -> handle(CallEvent.Server(event))
            is CallServerEvent.Ring -> emptyList()
        }
    }

    private suspend fun open(frameCallID: String, device: String, data: ByteArray, allowed: Set<Kind>): List<CallEffect> {
        val opened = try {
            sealer.open(data, contactID)
        } catch (e: CancellationException) {
            throw e
        } catch (e: CallSealException) {
            return handle(RemoteSignalRejected(e, device))
        } catch (e: Exception) {
            return handle(RemoteSignalRejected(CallSealException.Undecryptable, device))
        }
        // docs/protocol/calls.md check 2: the device in the MLS credential must be the frame's device.
        val credentialDevice = opened.senderDeviceID
        if (credentialDevice != null && credentialDevice != device) return emptyList()
        val p = opened.payload
        if (p.callID != frameCallID || p.kind !in allowed) return emptyList()
        return handle(RemoteSignal(p, device))
    }

    // Inputs

    private val ownCeiling: DataMode
        get() = DataModePolicy.ceiling(context.server, context.settings.call, context.network, state?.inCallPreference).wire()

    /** The call's ceiling: the lower of ours and the peer's. Before the peer's arrives, ours. */
    private val effectiveCeiling: DataMode get() = minOf(ownCeiling, peerCeiling ?: DataMode.High)

    private fun start(contact: Contact, video: Boolean, id: String): List<CallEffect> {
        if (isLive) return emptyList()
        resetCall(id, contact.id, isOutgoing = true)
        ringingSince = clock.nowMs()

        val ceiling = ownCeiling
        val videoOn = video && !startsOff(ceiling)
        // Early video: only to a saved contact, with the setting on, and only when video does not start off.
        ringPreview = videoOn && context.isContact && context.settings.showVideoBeforeAnswering
        adaptor = QualityAdaptor(ceiling, videoOn)
        lastSentMode = adaptor.currentMode
        lastSentTier = adaptor.currentTier
        state = CallState(
            contactId = contact.id, phase = CallPhase.Ringing, isVideoCall = video, isVideoOn = videoOn,
            effectiveMode = ceiling.core(), network = context.network, isSpeakerOn = video,
            videoOffForData = video && VideoLadder.dataModeKeepsVideoOff(ceiling),
        )
        // Ring first: the invite goes out as soon as the call id exists. The engine sends it beside the media setup
        // (TURN fetch, peer connection, camera), not behind it; ICE candidates still wait for the peer connection.
        val fx = mutableListOf<CallEffect>(
            CallEffect.SendFrame(CallFrame.INVITE, CallSignalPayload(Kind.ring, id, video = video, ceiling = ceiling, preview = if (ringPreview) true else null)),
        )
        // The camera starts at once, before the peer connection exists (the engine opens the media session first and
        // fetches the TURN servers beside it), so the caller sees their own picture at the tap. Nothing is sent before an offer.
        adaptor.currentTier?.let { fx += CallEffect.SetVideo(it, effectiveCeiling) } // lastSentCeiling stays null: the first sync re-sends
        fx += CallEffect.ConfigureMedia(relayPolicy(), video)
        fx += CallEffect.SetNoiseSuppression(context.settings.noiseSuppression)
        fx += CallEffect.Publish(state)
        return fx
    }

    private fun resetCall(id: String, contact: String, isOutgoing: Boolean) {
        state = null   // the last call's in-call preference must not set this call's ceiling
        callID = id
        contactID = contact
        outgoing = isOutgoing
        peerCeiling = null
        answeringDevice = null; remoteDescriptionSet = false; answerSent = false
        answerRequested = false; localOfferSDP = null; pendingRenegotiateSince = null
        outstandingSince = null; lastHonouredRequest = null; negotiatedSend = null
        pinnedFingerprint = null; renegotiateOutstanding = false
        pendingLocalCandidates.clear(); earlyRemoteCandidates.clear()
        activeSince = null; ringingSince = null; setupSince = null
        everActive = false; lastSentMode = null; lastSentTier = null; lastSentCeiling = null
        videoStartsOff = false
        ringPreview = false; previewSent = false; previewStopped = false; iceUp = false
        previews.clear(); previewDevicesSeen.clear()
        promoted = false; promotedOfferChecked = false; promotedIceUp = false
        reconnect = ReconnectPolicy(isCaller = isOutgoing)
        escalation = RelayEscalation()
    }

    private fun incoming(id: String, contact: Contact, device: String, ring: CallSignalPayload): List<CallEffect> {
        if (isLive || id in endedCalls) return emptyList()
        if (ring.kind != Kind.ring || ring.callID != id) return emptyList()
        resetCall(id, contact.id, isOutgoing = false)
        ringingSince = clock.nowMs()
        answeringDevice = device              // bound to the caller's device from the ring; empty after a push
        peerCeiling = ring.ceiling
        val video = ring.video ?: false
        ringPreview = ring.preview == true && video
        val ceiling = ownCeiling
        videoStartsOff = startsOff(ceiling)   // own limit only: the peer's ceiling clamps the tier, it does not decide the camera
        adaptor = QualityAdaptor(effectiveCeiling, videoWanted = false)
        lastSentMode = adaptor.currentMode
        lastSentTier = null
        state = CallState(
            contactId = contact.id, phase = CallPhase.Incoming, isVideoCall = video, isVideoOn = false,
            effectiveMode = adaptor.currentMode.core(), network = context.network,
        )
        return listOf(
            CallEffect.ConfigureMedia(relayPolicy(), video && !videoStartsOff),
            CallEffect.SetNoiseSuppression(context.settings.noiseSuppression),
            CallEffect.CreateOffer(AudioProfile.forMode(ceiling)),
            CallEffect.Publish(state),
        )
    }

    private fun answer(video: Boolean): List<CallEffect> {
        if (!isLive || outgoing || state?.phase != CallPhase.Incoming || answerRequested) return emptyList()
        answerRequested = true
        setupSince = clock.nowMs()
        val on = video && state?.isVideoCall == true && !videoStartsOff
        adaptor = QualityAdaptor(effectiveCeiling, on)   // fresh start with the answer's video choice
        val tier = adaptor.currentTier
        lastSentTier = tier
        update {
            it.copy(
                phase = CallPhase.Connecting, isVideoOn = tier != null, isSpeakerOn = on, isPreviewing = false,
                videoOffForData = video && it.isVideoCall && VideoLadder.dataModeKeepsVideoOff(ownCeiling),
            )
        }
        val fx = mutableListOf<CallEffect>()
        localOfferSDP?.let { fx += sendAnswer(it) }
        if (!isLive) return fx
        fx += CallEffect.OpenAudio   // the microphone and the incoming audio open only now
        if (remoteDescriptionSet) fx += syncMedia()   // a preview connection is already negotiated: no answer follows
        fx += CallEffect.Publish(state)
        if (remoteDescriptionSet && iceUp) {
            markActive()
            update { it.copy(phase = CallPhase.Active) }
            fx += CallEffect.Publish(state)
        }
        return fx
    }

    private fun decline(): List<CallEffect> {
        if (!isLive || outgoing || state?.phase != CallPhase.Incoming) return emptyList()
        return listOf(CallEffect.SendFrame(CallFrame.DECLINE)) + end(CallEndReason.Declined, notifyServer = false)
    }

    /** Callee: sends our prewarmed offer, then the candidates gathered while ringing. */
    private fun sendAnswer(sdp: String): List<CallEffect> {
        val fingerprint = Fingerprint.local(sdp) ?: return end(CallEndReason.Failed, notifyServer = true)
        answerSent = true
        val fx = mutableListOf<CallEffect>(
            CallEffect.SendFrame(
                CallFrame.ANSWER,
                CallSignalPayload(Kind.offer, callID, sdp = sdp, dtlsFingerprint = fingerprint, ceiling = ownCeiling),
            ),
        )
        fx += flushLocalCandidates()
        return fx
    }

    private fun flushLocalCandidates(): List<CallEffect> {
        val fx = pendingLocalCandidates.map { candidateFrame(it) }
        pendingLocalCandidates.clear()
        return fx
    }

    private fun candidateFrame(c: IceCandidate) =
        CallEffect.SendFrame(CallFrame.SIGNAL, CallSignalPayload(Kind.candidate, callID, candidate = c))

    private fun bufferEarly(c: IceCandidate, device: String) {
        if (device !in earlyRemoteCandidates && earlyRemoteCandidates.size >= MAX_EARLY_DEVICES) return
        val list = earlyRemoteCandidates.getOrPut(device) { mutableListOf() }
        if (list.size >= MAX_EARLY_CANDIDATES_PER_DEVICE) return
        list += c
    }

    private fun takeEarly(device: String): List<CallEffect> =
        (earlyRemoteCandidates.remove(device) ?: emptyList<IceCandidate>()).map { CallEffect.AddCandidate(it) }

    /**
     * Caller, `call.answered` from `device`: every other preview connection closes at once. The answering device's
     * connection, if it has one, becomes the call's media (its `offer` is then only checked); otherwise it closes too
     * and the call takes the normal path.
     */
    private fun answeredPreviews(device: String): List<CallEffect> {
        if (previews.isEmpty()) return emptyList()
        val fx = mutableListOf<CallEffect>()
        for (d in previews.keys) if (d != device) fx += CallEffect.PreviewClose(d)
        val mine = previews[device]
        if (mine != null && mine.answered) {
            fx += CallEffect.PreviewPromote(device)
            promoted = true
            promotedIceUp = mine.iceUp
            remoteDescriptionSet = true
            answerSent = true
            pinnedFingerprint = mine.fingerprint
            negotiatedSend = mine.send
            pendingLocalCandidates.clear()   // gathered by the connection that was not used
            lastSentTier = null; lastSentCeiling = null   // the swapped-in connection gets the call's real video again
        } else if (mine != null) {
            fx += CallEffect.PreviewClose(device)
        }
        previews.clear()
        return fx
    }

    private fun server(e: CallServerEvent): List<CallEffect> = when (e) {
        is CallServerEvent.Answered -> {
            if (outgoing && e.callID == callID && isLive && answeringDevice == null) {
                answeringDevice = e.deviceID
                setupSince = clock.nowMs()
                // Keep only the answering device's buffered candidates.
                earlyRemoteCandidates.keys.retainAll(setOf(e.deviceID))
                answeredPreviews(e.deviceID)
            } else {
                emptyList()
            }
        }
        is CallServerEvent.Ended ->
            if (e.callID == callID && isLive) end(reason(e.reason), notifyServer = false) else emptyList()
        is CallServerEvent.Ringing -> {
            // Label only: no timer, effect or transition depends on it.
            val s = state
            if (outgoing && e.callID == callID && isLive && s != null && s.phase == CallPhase.Ringing &&
                answeringDevice == null && setupSince == null && !s.calleeRinging
            ) live { it.copy(calleeRinging = true) } ?: emptyList() else emptyList()
        }
        is CallServerEvent.Ring, is CallServerEvent.Signal -> emptyList()   // payloads arrive as Remote after opening
    }

    /** A push-woken device asks the server where the call stands; a call that is over ends here, silently. */
    private fun status(id: String, s: CallStatus): List<CallEffect> {
        if (id != callID || !isLive) return emptyList()
        return when (s) {
            is CallStatus.Ended -> end(reason(s.reason), notifyServer = false)
            CallStatus.Answered ->
                if (!outgoing && state?.phase == CallPhase.Incoming) end(CallEndReason.AnsweredElsewhere, notifyServer = false) else emptyList()
            CallStatus.Ringing, CallStatus.Unknown -> emptyList()
        }
    }

    private fun remote(p: CallSignalPayload, device: String): List<CallEffect> {
        if (p.callID != callID || !isLive) return emptyList()
        return when (p.kind) {
            Kind.candidate -> remoteCandidate(p, device)
            Kind.offer -> remoteOffer(p, device)
            Kind.answer -> remoteAnswer(p, device)
            Kind.renegotiate -> remoteRenegotiate(p, device)
            Kind.renegotiateAnswer -> remoteRenegotiateAnswer(p, device)
            Kind.modeChange -> {
                if (device != answeringDevice) return emptyList()
                p.ceiling?.let { setPeerCeiling(it) }
                syncMedia() + CallEffect.Publish(state) + renegotiationIfNeeded()
            }
            Kind.previewOffer -> remotePreviewOffer(p, device)
            Kind.previewAnswer -> remotePreviewAnswer(p, device)
            Kind.previewStop -> remotePreviewStop(device)
            Kind.ring -> emptyList()
        }
    }

    /** Caller: a ringing callee device offers a preview connection (its ringing acknowledgement). */
    private fun remotePreviewOffer(p: CallSignalPayload, device: String): List<CallEffect> {
        if (!outgoing || !ringPreview || answeringDevice != null || state?.phase != CallPhase.Ringing) return emptyList()
        if (device.isEmpty() || device in previews || !previewDevicesSeen.add(device)) return emptyList()   // a second offer is ignored
        if (previews.size >= MAX_PREVIEW_DEVICES) return emptyList()
        val sdp = p.sdp
        if (sdp == null || !Fingerprint.isValid(sdp, p.dtlsFingerprint)) return end(CallEndReason.Failed, notifyServer = true)
        val send = AudioProfile.forMode(currentMode())
        previews[device] = Preview(Fingerprint.normalise(p.dtlsFingerprint), send)
        return listOf(CallEffect.PreviewAccept(device, sdp, send, AudioProfile.forMode(ownCeiling)))
    }

    /** Caller: the engine made the answer for [device]'s preview offer. Sends it, then the device's early candidates, then video. */
    private fun localPreviewAnswer(device: String, sdp: String): List<CallEffect> {
        val preview = previews[device] ?: return emptyList()
        if (!isLive || answeringDevice != null || preview.answered) return emptyList()
        val fingerprint = Fingerprint.local(sdp)
        if (fingerprint == null) {   // a preview that cannot be answered is dropped; the call goes on
            previews.remove(device)
            return listOf(CallEffect.PreviewClose(device))
        }
        preview.answered = true
        val fx = mutableListOf<CallEffect>(
            CallEffect.SendFrame(
                CallFrame.SIGNAL,
                CallSignalPayload(Kind.previewAnswer, callID, sdp = sdp, dtlsFingerprint = fingerprint, ceiling = ownCeiling, toDeviceID = device),
            ),
        )
        (earlyRemoteCandidates.remove(device) ?: emptyList<IceCandidate>()).forEach { fx += CallEffect.PreviewAddCandidate(device, it) }
        // Never turns the camera on by itself: only while the caller's video is on and the device did not stop.
        if (state?.isVideoOn == true && !preview.stopped) fx += CallEffect.PreviewVideo(device, true)
        return fx
    }

    /**
     * Callee: the caller's answer to our `previewOffer`. Only one addressed to this device counts. It is applied
     * like an `answer` and remote audio stays closed until the user answers. Also valid when the user already answered.
     */
    private fun remotePreviewAnswer(p: CallSignalPayload, device: String): List<CallEffect> {
        val bound = answeringDevice
        if (outgoing || !previewSent || remoteDescriptionSet || bound == null || (device != bound && bound.isNotEmpty())) return emptyList()
        if (context.deviceID.isEmpty() || p.toDeviceID != context.deviceID) return emptyList()
        val sdp = p.sdp
        if (sdp == null || !Fingerprint.isValid(sdp, p.dtlsFingerprint)) return end(CallEndReason.Failed, notifyServer = true)
        answeringDevice = device
        p.ceiling?.let { setPeerCeiling(it) }
        remoteDescriptionSet = true
        pinnedFingerprint = Fingerprint.normalise(p.dtlsFingerprint)
        val send = AudioProfile.forMode(currentMode())
        negotiatedSend = send
        val fx = mutableListOf<CallEffect>(CallEffect.AcceptAnswer(sdp, send))
        fx += takeEarly(device)
        if (answerRequested) fx += syncMedia()
        if (!previewStopped && !answerRequested) update { it.copy(isPreviewing = true) }
        fx += CallEffect.Publish(state)
        return fx
    }

    /** Caller: the callee device can no longer show the preview; its video stops. */
    private fun remotePreviewStop(device: String): List<CallEffect> {
        val preview = previews[device]
        if (!outgoing || answeringDevice != null || preview == null) return emptyList()
        preview.stopped = true   // remembered even if the answer is not out yet
        return if (preview.answered) listOf(CallEffect.PreviewVideo(device, false)) else emptyList()
    }

    private fun remoteCandidate(p: CallSignalPayload, device: String): List<CallEffect> {
        val c = p.candidate ?: return emptyList()
        // Early video: a caller candidate for another callee device is not ours.
        if (!outgoing && p.toDeviceID != null && p.toDeviceID != context.deviceID) return emptyList()
        val answering = answeringDevice
        if (answering == null) {
            val preview = previews[device]
            if (preview?.answered == true) return listOf(CallEffect.PreviewAddCandidate(device, c))   // its own connection, at once
            bufferEarly(c, device)   // before call.answered: per device, capped
            return emptyList()
        }
        if (device != answering) return emptyList()
        if (remoteDescriptionSet) return listOf(CallEffect.AddCandidate(c))
        bufferEarly(c, answering)
        return emptyList()
    }

    /** Caller: the answering callee device's offer. */
    private fun remoteOffer(p: CallSignalPayload, device: String): List<CallEffect> {
        val answering = answeringDevice
        if (outgoing && answering != null && device == answering && promoted) return promotedOffer(p)
        if (!outgoing || answering == null || remoteDescriptionSet || device != answering) return emptyList()
        val sdp = p.sdp
        if (sdp == null || !Fingerprint.isValid(sdp, p.dtlsFingerprint)) return end(CallEndReason.Failed, notifyServer = true)
        p.ceiling?.let { setPeerCeiling(it) }
        remoteDescriptionSet = true
        pinnedFingerprint = Fingerprint.normalise(p.dtlsFingerprint)
        val send = AudioProfile.forMode(currentMode())
        negotiatedSend = send
        val fx = mutableListOf<CallEffect>(CallEffect.AcceptOffer(sdp, send, AudioProfile.forMode(ownCeiling)), CallEffect.OpenAudio)
        fx += takeEarly(answering)
        update { it.copy(phase = CallPhase.Connecting) }
        fx += syncMedia()   // the peer's ceiling may be lower than ours: clamp video now
        fx += CallEffect.Publish(state)
        return fx
    }

    /**
     * Caller: the answering device's `offer` when its preview connection was promoted. The SDP must carry the
     * fingerprint pinned at its `previewOffer`; nothing is applied, because the connection already is negotiated.
     */
    private fun promotedOffer(p: CallSignalPayload): List<CallEffect> {
        if (promotedOfferChecked) return emptyList()
        val sdp = p.sdp
        if (sdp == null || !Fingerprint.isValid(sdp, p.dtlsFingerprint, pinnedFingerprint, requirePin = true)) {
            return end(CallEndReason.Failed, notifyServer = true)
        }
        promotedOfferChecked = true
        p.ceiling?.let { setPeerCeiling(it) }
        val fx = mutableListOf<CallEffect>(CallEffect.OpenAudio)
        update { it.copy(phase = CallPhase.Connecting) }
        fx += syncMedia()
        fx += CallEffect.Publish(state)
        if (promotedIceUp) {   // the preview already connected: no new ICE event will say so
            markActive()
            update { it.copy(phase = CallPhase.Active) }
            fx += CallEffect.Publish(state)
        }
        return fx
    }

    /**
     * Callee: the caller's answer. A push-woken callee never saw the WebSocket ring, so it has no caller device
     * yet (empty): it binds to the device whose answer arrives. The payload was opened as sent by the caller's account.
     */
    private fun remoteAnswer(p: CallSignalPayload, device: String): List<CallEffect> {
        val bound = answeringDevice
        if (outgoing || !answerSent || remoteDescriptionSet || bound == null || (device != bound && bound.isNotEmpty())) return emptyList()
        val sdp = p.sdp
        if (sdp == null || !Fingerprint.isValid(sdp, p.dtlsFingerprint)) return end(CallEndReason.Failed, notifyServer = true)
        answeringDevice = device
        p.ceiling?.let { setPeerCeiling(it) }
        remoteDescriptionSet = true
        pinnedFingerprint = Fingerprint.normalise(p.dtlsFingerprint)
        val send = AudioProfile.forMode(currentMode())
        negotiatedSend = send
        val fx = mutableListOf<CallEffect>(CallEffect.AcceptAnswer(sdp, send))
        fx += takeEarly(device)
        fx += syncMedia()   // the peer's ceiling may be lower than ours: clamp video now
        fx += CallEffect.Publish(state)
        return fx
    }

    /**
     * `renegotiate` without an SDP is a restart REQUEST from the callee: only the caller acts on it, with its own
     * ICE-restart offer. `renegotiate` with an SDP is an OFFER (mode change or restart).
     */
    private fun remoteRenegotiate(p: CallSignalPayload, device: String): List<CallEffect> {
        if (device != answeringDevice || !remoteDescriptionSet || !answerSent) return emptyList()
        val now = clock.nowMs()
        val sdp = p.sdp
        if (sdp == null) {
            if (!outgoing) return emptyList()
            // Never start our own offer while we still owe an answer (have-remote-offer).
            if (owesAnswer(now) || offerOutstanding(now)) return emptyList()
            lastHonouredRequest?.let { if (now - it < RESTART_WINDOW_MS) return emptyList() }
            lastHonouredRequest = now
            renegotiateOutstanding = true
            outstandingSince = now
            return listOf(CallEffect.RestartIce(AudioProfile.forMode(ownCeiling)))
        }
        // One offer to answer at a time: a second one before we answered the first is not accepted.
        if (owesAnswer(now)) return emptyList()
        if (!Fingerprint.isValid(sdp, p.dtlsFingerprint, pinnedFingerprint, requirePin = true)) {
            return end(CallEndReason.Failed, notifyServer = true)
        }
        val fx = mutableListOf<CallEffect>()
        if (renegotiateOutstanding) {
            // Glare: the caller's offer wins. The caller ignores the callee's offer while its own is fresh;
            // the callee (or a caller whose offer went stale) rolls its own offer back first.
            // As on iPhone (owner to confirm there): a caller rolls back too when its own offer is stale
            // (>= the restart window with no answer), so a lost answer cannot block the peer's offer forever.
            val fresh = outstandingSince?.let { now - it < RESTART_WINDOW_MS } ?: false
            if (outgoing && fresh) return emptyList()
            fx += CallEffect.Rollback
            renegotiateOutstanding = false
            outstandingSince = null
        }
        p.ceiling?.let { setPeerCeiling(it) }
        pendingRenegotiateSince = now
        val send = AudioProfile.forMode(currentMode())
        negotiatedSend = send
        fx += CallEffect.AcceptOffer(sdp, send, AudioProfile.forMode(ownCeiling))
        return fx + syncMedia()
    }

    private fun remoteRenegotiateAnswer(p: CallSignalPayload, device: String): List<CallEffect> {
        val sdp = p.sdp
        if (device != answeringDevice || !remoteDescriptionSet || !renegotiateOutstanding || sdp == null) return emptyList()
        // The fingerprint must match the SDP and the one pinned from the original offer or answer.
        if (!Fingerprint.isValid(sdp, p.dtlsFingerprint, pinnedFingerprint, requirePin = true)) {
            return end(CallEndReason.Failed, notifyServer = true)
        }
        renegotiateOutstanding = false
        outstandingSince = null
        val send = AudioProfile.forMode(currentMode())
        negotiatedSend = send
        return listOf(CallEffect.AcceptAnswer(sdp, send))
    }

    private fun localAnswer(sdp: String): List<CallEffect> {
        if (pendingRenegotiateSince != null) {
            if (!isLive) return emptyList()
            pendingRenegotiateSince = null
            val fingerprint = Fingerprint.local(sdp) ?: return end(CallEndReason.Failed, notifyServer = true)
            return listOf(
                CallEffect.SendFrame(
                    CallFrame.SIGNAL,
                    CallSignalPayload(Kind.renegotiateAnswer, callID, sdp = sdp, dtlsFingerprint = fingerprint, ceiling = ownCeiling),
                ),
            )
        }
        if (!outgoing || !isLive || !remoteDescriptionSet || answerSent) return emptyList()
        // Stricter than the iPhone, which sends an answer without a fingerprint: the callee would drop it anyway.
        val fingerprint = Fingerprint.local(sdp) ?: return end(CallEndReason.Failed, notifyServer = true)
        answerSent = true
        val fx = mutableListOf<CallEffect>(
            CallEffect.SendFrame(
                CallFrame.SIGNAL,
                CallSignalPayload(Kind.answer, callID, sdp = sdp, dtlsFingerprint = fingerprint, ceiling = ownCeiling),
            ),
        )
        fx += flushLocalCandidates()
        return fx
    }

    private fun localOffer(sdp: String): List<CallEffect> {
        if (!outgoing && !answerSent) {
            // Callee: our prewarmed offer. It goes out only once the user answers.
            if (!isLive || localOfferSDP != null) return emptyList()
            localOfferSDP = sdp
            return if (answerRequested) sendAnswer(sdp) + CallEffect.Publish(state) else previewOffer()
        }
        // After the answer, either side: an offer we asked for (ICE restart or mode change).
        if (!isLive || !answerSent || !renegotiateOutstanding) return emptyList()
        val fingerprint = Fingerprint.local(sdp) ?: return end(CallEndReason.Failed, notifyServer = true)
        return listOf(
            CallEffect.SendFrame(
                CallFrame.SIGNAL,
                CallSignalPayload(Kind.renegotiate, callID, sdp = sdp, dtlsFingerprint = fingerprint, ceiling = ownCeiling),
            ),
        )
    }

    private fun media(e: MediaEvent): List<CallEffect> {
        if (!isLive) return emptyList()
        return when (e) {
            is MediaEvent.PreviewCandidate -> previewCandidate(e)
            is MediaEvent.PreviewIce -> previewIce(e)
            is MediaEvent.LocalCandidate -> {
                if (answerSent || previewSent) return listOf(candidateFrame(e.candidate))
                if (pendingLocalCandidates.size < MAX_PENDING_LOCAL_CANDIDATES) pendingLocalCandidates += e.candidate
                emptyList()
            }
            is MediaEvent.RemoteVideo -> emptyList()
            is MediaEvent.IceStateChanged -> {
                val phase = state?.phase
                val up = e.state == IceState.Connected || e.state == IceState.Completed
                if (!outgoing) iceUp = up
                // A ringing callee's prewarmed connection (early video) must not drive reconnecting, answering or giving up.
                if (!outgoing && phase == CallPhase.Incoming) return emptyList()
                val fx = reconnectActions(reconnect.ice(e.state, clock.nowMs())).toMutableList()
                if (isLive && up && (phase == CallPhase.Connecting || phase == CallPhase.Ringing)) {
                    markActive()
                    update { it.copy(phase = CallPhase.Active) }
                    fx += CallEffect.Publish(state)
                }
                fx
            }
        }
    }

    /** A candidate of a caller's preview connection goes to its device only, until `call.answered`. */
    private fun previewCandidate(e: MediaEvent.PreviewCandidate): List<CallEffect> {
        if (promoted && e.device == answeringDevice) return media(MediaEvent.LocalCandidate(e.candidate))   // events queued before the swap
        if (previews[e.device]?.answered != true || answeringDevice != null) return emptyList()
        return listOf(
            CallEffect.SendFrame(CallFrame.SIGNAL, CallSignalPayload(Kind.candidate, callID, candidate = e.candidate, toDeviceID = e.device)),
        )
    }

    private fun previewIce(e: MediaEvent.PreviewIce): List<CallEffect> {
        if (promoted && e.device == answeringDevice) return media(MediaEvent.IceStateChanged(e.state))
        val preview = previews[e.device] ?: return emptyList()
        preview.iceUp = e.state == IceState.Connected || e.state == IceState.Completed
        return emptyList()
    }

    /** A restart during a reconnect counts as an attempt; a path change while connected does not. */
    private fun relayOnlyBeforeRestart(): List<CallEffect> {
        if (state?.phase != CallPhase.Reconnecting) return emptyList()
        val n = escalation.restartStarted() ?: return emptyList()
        return listOf(CallEffect.SetRelayOnly(n))
    }

    private fun reconnectActions(actions: List<ReconnectAction>): List<CallEffect> {
        if (!isLive) return emptyList()
        val fx = mutableListOf<CallEffect>()
        for (a in actions) {
            when (a) {
                ReconnectAction.ShowReconnecting -> {
                    update { it.copy(phase = CallPhase.Reconnecting, banner = CallBanner.Reconnecting) }
                    fx += CallEffect.Publish(state)
                }
                ReconnectAction.RestartIce -> {
                    val now = clock.nowMs()
                    // Nothing to restart before the first offer and answer; never offer while we owe an answer.
                    if (!negotiated() || owesAnswer(now) || offerOutstanding(now)) continue
                    fx += relayOnlyBeforeRestart()
                    renegotiateOutstanding = true
                    outstandingSince = now
                    fx += CallEffect.RestartIce(AudioProfile.forMode(ownCeiling))
                }
                ReconnectAction.RequestRestart -> {
                    if (!negotiated() || owesAnswer(clock.nowMs())) continue
                    fx += relayOnlyBeforeRestart()
                    fx += CallEffect.SendFrame(CallFrame.SIGNAL, CallSignalPayload(Kind.renegotiate, callID))   // callee asks; no SDP
                }
                ReconnectAction.Recovered -> {
                    escalation.recovered()
                    markActive()
                    update { it.copy(phase = CallPhase.Active, banner = null) }
                    fx += CallEffect.Publish(state)
                }
                ReconnectAction.GiveUp -> {
                    update { it.copy(banner = CallBanner.ConnectionLost) }
                    fx += end(CallEndReason.ConnectionLost, notifyServer = true)
                }
            }
        }
        return fx
    }

    private fun tick(): List<CallEffect> {
        if (!isLive) return emptyList()
        val fx = mutableListOf<CallEffect>()
        val since = activeSince
        val phase = state?.phase
        if (since != null && (phase == CallPhase.Active || phase == CallPhase.Reconnecting)) {
            val e = (clock.nowMs() - since) / 1000.0
            if (e != state?.elapsed) {
                update { it.copy(elapsed = e) }
                fx += CallEffect.Publish(state)
            }
        }
        val expired = deadline()
        if (expired != null) return fx + expired
        fx += reconnectActions(reconnect.tick(clock.nowMs()))
        return fx
    }

    /** An unanswered ring (either side), or any call that is answered but never connects, ends here. */
    private fun deadline(): List<CallEffect>? {
        val now = clock.nowMs()
        val phase = state?.phase
        val setup = setupSince
        if (setup != null && (phase == CallPhase.Ringing || phase == CallPhase.Connecting) && now - setup >= SETUP_DEADLINE_MS) {
            return end(CallEndReason.Failed, notifyServer = true)
        }
        val rang = ringingSince
        if (outgoing && setup == null && phase == CallPhase.Ringing && rang != null && now - rang >= RING_DEADLINE_MS) {
            return end(CallEndReason.Missed, notifyServer = true)   // cancels the ring
        }
        // A callee whose "call.ended missed" was lost: give up locally. The server owns the missed state, so send nothing.
        if (!outgoing && phase == CallPhase.Incoming && rang != null && now - rang >= RING_DEADLINE_MS) {
            return end(CallEndReason.Missed, notifyServer = false)
        }
        return null
    }

    /** The log text of the last video tier change the quality adaptor made (any reason), once. */
    fun takeTierChange(): String? = adaptor.takeTierChange()

    private fun stats(event: CallEvent.Stats): List<CallEffect> {
        val phase = state?.phase
        if (!isLive || !(phase == CallPhase.Active || phase == CallPhase.Reconnecting)) return emptyList()
        val s = event.stats
        val out = adaptor.step(s)
        update {
            it.copy(
                effectiveMode = out.mode.core(),
                quality = out.quality.core(),
                isVideoOn = out.video != null,
                banner = if (it.phase != CallPhase.Reconnecting) out.banner?.core() else it.banner,
                bytesUsed = s.bytesSent + s.bytesReceived + 28 * (s.packetsSent + s.packetsReceived),
            )
        }
        return syncMedia() + CallEffect.Publish(state) + renegotiationIfNeeded()
    }

    /** Instant media changes: bitrate and video tier follow the adaptor without renegotiation. */
    private fun syncMedia(): List<CallEffect> {
        val fx = mutableListOf<CallEffect>()
        val mode = adaptor.currentMode
        val tier = adaptor.currentTier
        if (mode != lastSentMode) {
            lastSentMode = mode
            fx += CallEffect.SetAudioMaxBitrate(AudioProfile.forMode(mode).maxAverageBitrate)
        }
        // The media layer clamps the tier to the ceiling it is given, so a ceiling change re-sends a running tier.
        val ceiling = effectiveCeiling
        if (tier != lastSentTier || (tier != null && ceiling != lastSentCeiling)) {
            lastSentTier = tier
            lastSentCeiling = ceiling
            fx += CallEffect.SetVideo(tier, ceiling)
        }
        return fx
    }

    /** A change of my send ptime, FEC or DTX needs a new offer; bitrate-only changes do not. */
    private fun renegotiationIfNeeded(): List<CallEffect> {
        val negotiated = negotiatedSend
        if (!isLive || state?.phase != CallPhase.Active || !negotiated() || negotiated == null) return emptyList()
        val want = AudioProfile.forMode(currentMode())
        if (want.ptime == negotiated.ptime && want.inbandFEC == negotiated.inbandFEC && want.dtx == negotiated.dtx) return emptyList()
        val now = clock.nowMs()
        if (offerOutstanding(now) || owesAnswer(now)) return emptyList()
        renegotiateOutstanding = true
        outstandingSince = now
        return listOf(CallEffect.CreateOffer(AudioProfile.forMode(ownCeiling)))
    }

    private fun modeChangeSignal(): List<CallEffect> {
        if (!answerSent) return emptyList()   // before that, the ring/offer/answer ceiling already carries it
        return listOf(CallEffect.SendFrame(CallFrame.SIGNAL, CallSignalPayload(Kind.modeChange, callID, ceiling = ownCeiling)))
    }

    private fun setPreference(event: CallEvent.SetPreference): List<CallEffect> {
        if (!isLive) return emptyList()
        val before = ownCeiling
        update { it.copy(inCallPreference = event.preference) }
        return ceilingChanged(before)
    }

    private fun setVideo(on: Boolean): List<CallEffect> {
        if (!isLive) return emptyList()
        adaptor.setVideoWanted(on)
        val tier = adaptor.currentTier
        val ceiling = effectiveCeiling
        lastSentTier = tier
        lastSentCeiling = ceiling
        update { it.copy(isVideoOn = tier != null, videoOffForData = false) }   // the person decided: the hint is done
        val fx = mutableListOf<CallEffect>(CallEffect.SetVideo(tier, ceiling), CallEffect.Publish(state))
        if (outgoing && answeringDevice == null) {   // ringing: every preview follows the camera, except a device that stopped
            for ((d, p) in previews) if (p.answered && !p.stopped) fx += CallEffect.PreviewVideo(d, on)
        }
        return fx
    }

    private fun contextChanged(c: CallContext): List<CallEffect> {
        val before = ownCeiling
        context = c
        if (!isLive) return emptyList()
        update { it.copy(network = c.network) }
        return ceilingChanged(before) + previewTransitions()
    }

    /** Callee: the ring said a preview may stream, and this device may show it right now. */
    private fun previewAllowed() =
        !outgoing && ringPreview && state?.isVideoCall == true && context.settings.showVideoBeforeAnswering &&
            context.isContact && context.canShowPreview

    /** The ringing acknowledgement: our prewarmed offer as `previewOffer`, then the candidates gathered so far. */
    private fun previewOffer(): List<CallEffect> {
        val sdp = localOfferSDP ?: return emptyList()
        if (previewSent || previewStopped || answerRequested || state?.phase != CallPhase.Incoming || !previewAllowed()) return emptyList()
        val fingerprint = Fingerprint.local(sdp) ?: return emptyList()
        previewSent = true
        return listOf<CallEffect>(
            CallEffect.SendFrame(
                CallFrame.SIGNAL,
                CallSignalPayload(Kind.previewOffer, callID, sdp = sdp, dtlsFingerprint = fingerprint, ceiling = ownCeiling),
            ),
        ) + flushLocalCandidates()
    }

    /** Callee, still ringing: send `previewOffer` when the device becomes able to show video, `previewStop` when it no longer is. */
    private fun previewTransitions(): List<CallEffect> {
        if (outgoing || answerRequested || state?.phase != CallPhase.Incoming) return emptyList()
        if (previewSent && !previewStopped && !previewAllowed()) {
            previewStopped = true
            update { it.copy(isPreviewing = false) }
            return listOf(CallEffect.SendFrame(CallFrame.SIGNAL, CallSignalPayload(Kind.previewStop, callID)), CallEffect.Publish(state))
        }
        return previewOffer()
    }

    /** Own setting may have moved: re-clamp the adaptor, tell the media layer, tell the peer, renegotiate if needed. */
    private fun ceilingChanged(before: DataMode): List<CallEffect> {
        adaptor.setCeiling(effectiveCeiling)
        val mode = adaptor.currentMode
        update { it.copy(effectiveMode = mode.core(), videoOffForData = it.videoOffForData && VideoLadder.dataModeKeepsVideoOff(ownCeiling)) }
        val fx = syncMedia().toMutableList()
        if (ownCeiling != before) fx += modeChangeSignal()
        fx += CallEffect.Publish(state)
        return fx + renegotiationIfNeeded()
    }

    private fun hangup(): List<CallEffect> {
        if (!isLive) return emptyList()
        if (!outgoing && state?.phase == CallPhase.Incoming) return decline()
        return end(CallEndReason.HungUp, notifyServer = true)
    }

    /**
     * A ringing callee failing on its own must not decline: that would end the call on the caller and every
     * other device. Once answered, or when calling, the peer is told.
     */
    private fun localFailure(): List<CallEffect> {
        if (!isLive) return emptyList()
        val ringingCallee = !outgoing && state?.phase == CallPhase.Incoming
        return end(CallEndReason.Failed, notifyServer = !ringingCallee)
    }

    // Helpers

    internal val hasBufferedState: Boolean
        get() = pendingLocalCandidates.isNotEmpty() || earlyRemoteCandidates.isNotEmpty() || answeringDevice != null

    private val isLive: Boolean get() = state?.isEnded == false

    /** The first offer and answer are done on both sides. */
    private fun negotiated() = remoteDescriptionSet && answerSent

    private fun owesAnswer(now: Long) = pendingRenegotiateSince?.let { now - it < STALE_ANSWER_AFTER_MS } ?: false

    private fun offerOutstanding(now: Long) =
        renegotiateOutstanding && (outstandingSince?.let { now - it < RESTART_WINDOW_MS } ?: false)

    private fun currentMode(): DataMode = state?.effectiveMode?.wire() ?: ownCeiling

    private fun startsOff(ceiling: DataMode) =
        VideoLadder.startsOff(ceiling, context.network == NetworkType.Mobile, context.settings.call.videoOffOnMobile)

    private fun relayPolicy() =
        RelayDecision.policy(PolicyIPHiding.valueOf(context.settings.ipHiding.name), context.isContact)

    private fun setPeerCeiling(c: DataMode) {
        peerCeiling = c
        adaptor.setCeiling(effectiveCeiling)
        val mode = adaptor.currentMode
        update { it.copy(effectiveMode = mode.core()) }
    }

    private fun markActive() {
        if (!everActive) {
            everActive = true
            activeSince = clock.nowMs()
        }
    }

    private inline fun update(change: (CallState) -> CallState) {
        state = state?.let(change)
    }

    private inline fun live(change: (CallState) -> CallState): List<CallEffect>? {
        if (!isLive) return null
        update(change)
        return listOf(CallEffect.Publish(state))
    }

    private fun end(reason: CallEndReason, notifyServer: Boolean): List<CallEffect> {
        val s = state
        if (!isLive || s == null) return emptyList()
        endedCalls += callID
        if (endedCalls.size > MAX_REMEMBERED_ENDED_CALLS) endedCalls.remove(endedCalls.first())
        val duration = activeSince?.let { (clock.nowMs() - it) / 1000.0 } ?: 0.0
        val wasActive = everActive
        update {
            it.copy(
                phase = CallPhase.Ended(reason),
                banner = if (reason != CallEndReason.ConnectionLost) null else it.banner,
                isPreviewing = false,
                elapsed = if (wasActive) duration else it.elapsed,
            )
        }
        val summary: CallSummary = when {
            wasActive -> if (s.isVideoCall) CallSummary.Video(duration) else CallSummary.Audio(duration)
            outgoing -> if (s.isVideoCall) CallSummary.Video(0.0) else CallSummary.Audio(0.0)
            else -> if (s.isVideoCall) CallSummary.MissedVideo else CallSummary.MissedAudio
        }
        pendingLocalCandidates.clear()
        earlyRemoteCandidates.clear()
        localOfferSDP = null
        pendingRenegotiateSince = null
        outstandingSince = null
        lastHonouredRequest = null
        answeringDevice = null
        pinnedFingerprint = null
        renegotiateOutstanding = false
        val fx = mutableListOf<CallEffect>()
        if (notifyServer) fx += CallEffect.SendFrame(CallFrame.HANGUP)
        previews.keys.forEach { fx += CallEffect.PreviewClose(it) }   // every preview connection closes with the call
        previews.clear()
        fx += CallEffect.End(reason)
        if (reason != CallEndReason.AnsweredElsewhere) fx += CallEffect.RecordHistory(summary, outgoing)
        fx += CallEffect.Publish(state)
        return fx
    }
}

// :core and :contracts each have their own DataMode (same cases, same order); the banner and quality enums too.
private fun CoreMode.wire(): DataMode = DataMode.valueOf(name)
private fun DataMode.core(): CoreMode = CoreMode.valueOf(name)
private fun PolicyBanner.core(): CallBanner = CallBanner.valueOf(name)
private fun PolicyQuality.core(): CallQuality = CallQuality.valueOf(name)
