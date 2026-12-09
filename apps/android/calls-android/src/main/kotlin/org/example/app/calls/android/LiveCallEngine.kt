package org.example.app.calls.android

import java.util.UUID
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import org.example.app.calls.session.CallContext
import org.example.app.calls.quality.CallEndWhy
import org.example.app.calls.quality.CallOutcome
import org.example.app.calls.quality.CallQualityRecord
import org.example.app.calls.quality.CallQualityTracker
import org.example.app.calls.quality.CallRole
import org.example.app.core.calls.DataModePolicy
import org.example.app.calls.session.CallEffect
import org.example.app.calls.session.CallEvent
import org.example.app.calls.session.CallFrame
import org.example.app.calls.session.CallMachine
import org.example.app.calls.session.CallPhaseTimer
import org.example.app.calls.session.MediaEvent
import org.example.app.calls.policy.StatsTiming
import org.example.app.calls.policy.IceState
import org.example.app.calls.session.CallServerEvent
import org.example.app.calls.session.CallSignaling
import org.example.app.calls.session.CallStatus
import org.example.app.calls.session.Clock
import org.example.app.calls.session.EndedBy
import org.example.app.calls.session.HangupDelivery
import org.example.app.calls.session.OutFrame
import org.example.app.calls.session.OutboundQueue
import org.example.app.calls.session.endedBy
import org.example.app.calls.session.isClosing
import org.example.app.calls.session.MediaSession
import org.example.app.calls.session.MediaSessionFactory
import org.example.app.contracts.CallSignalPayload
import org.example.app.contracts.CallSignalSealer
import org.example.app.contracts.RingOutcome
import org.example.app.core.calls.CallEndReason
import org.example.app.core.calls.CallEngine
import org.example.app.core.calls.DataMode
import org.example.app.core.calls.CallPhase
import org.example.app.core.calls.CallState
import org.example.app.core.calls.ModePreference
import org.example.app.core.calls.NetworkType
import org.example.app.core.chats.CallSummary
import org.example.app.core.chats.Contact
import org.example.app.core.log.AppLog
import org.example.app.core.log.LogBy
import org.example.app.core.log.LogField
import org.example.app.core.log.LogKind
import org.example.app.core.log.LogOp
import org.example.app.push.IncomingCallSink
import org.example.app.push.MissedCallRecorder

/**
 * The real [CallEngine]: runs [CallMachine] against the server ([signaling]), the peer connection ([media]) and
 * the phone ([controller]). Every machine input goes through one queue, so the machine sees one event at a time
 * in order; the network checks before a ring (opening the payload, `call.status`) run outside it.
 *
 * Rings come two ways. Over the WebSocket ([attach]): the payload is opened with [sealer] (D7's sealer accepts a
 * ring only from the 1:1 chat with its sender), its device must be the frame's, and only a contact that is not
 * blocked rings; a stranger's ring is a quiet missed call. By push ([ring], after D7's `NotificationProcessor`
 * checked the sender): the server is asked `call.status` first, so a ring whose call is already over never rings. The ring (50 s) and setup (30 s)
 * deadlines and the answering-device binding are the machine's.
 *
 * Call [attach] once before use.
 */
class LiveCallEngine(
    private val scope: CoroutineScope,
    private val signaling: CallSignaling,
    private val sealer: CallSignalSealer,
    private val media: MediaSessionFactory,
    private val peers: CallPeers,
    private val context: (isContact: Boolean) -> CallContext,
    private val controller: CallController,
    private val history: CallHistory,
    /** A stranger's ring writes the same quiet missed call as a stranger's push ring. */
    private val strangers: MissedCallRecorder,
    private val clock: Clock,
    private val newCallId: () -> String = { UUID.randomUUID().toString().lowercase() },
    /** Early video: the phone is unlocked and its screen is on, so a caller's video may be shown now. Never true on the lock screen. */
    private val unlockedAndOn: () -> Boolean = { false },
    /** Before an outgoing call goes out: the callee's new devices are added to the chat so they can open the ring. Started as a job beside the ICE check and waited for at most [RECONCILE_WAIT_MS]; it keeps running after. Failures are ignored. */
    private val beforePlace: suspend (contactId: String) -> Unit = {},
    /** Phase-timing lines (`call.phase <name> call=<id> role=<role> t=<ms>`); the app routes them to its log, which is uploaded. */
    private val log: (String) -> Unit = {},
    /** Wall-clock milliseconds, for the start time of the call quality record. */
    private val wallClock: () -> Long = System::currentTimeMillis,
    /** Receives the one call quality record of each call, when it ends. */
    private val onQualityRecord: (CallQualityRecord) -> Unit = {},
) : CallEngine, IncomingCallSink {
    companion object {
        const val TICK_MS = 1_000L
        /** The server check before an outgoing call (calls switched off, account suspended) is waited for this long at most. */
        const val PREFLIGHT_MS = 1_000L
        /** The contact-device reconcile before a call is waited for this long at most; it keeps running after. */
        const val RECONCILE_WAIT_MS = 1_500L
        /** The quality adaptor takes a stats sample every 2 s. */
        const val STATS_EVERY_TICKS = StatsTiming.SAMPLE_PERIOD_SECONDS * 1_000 / TICK_MS.toInt()
        /** How long a push-woken ring waits for `call.status` before it rings anyway (the ring deadline still applies). */
        const val STATUS_TIMEOUT_MS = 5_000L
        /** How long [shutdown] waits for the hang-up to go out before it ends the phone's call anyway. */
        const val SHUTDOWN_MS = 3_000L
        private const val MAX_REMEMBERED_CALLS = 64

        /**
         * Only a call the server ended as `missed` is a missed call, as on iPhone (VoIPPushDecision): `hangup` cannot
         * tell whether another device answered first.
         */
        private const val MISSED = "missed"
    }

    private val machine = CallMachine(context(false), sealer, clock)
    private val queue = Channel<suspend () -> Unit>(Channel.UNLIMITED)
    private val _state = MutableStateFlow<CallState?>(null)
    override val state: StateFlow<CallState?> = _state.asStateFlow()

    /**
     * Call frames wait here, not in [queue]: a signal that waits for the socket (up to 10 s) must not hold the hang-up
     * back, and a hang-up goes ahead of the call's other waiting frames. One pump coroutine sends them in order.
     */
    private val outbox = OutboundQueue()
    private val hangupLock = Any()
    /** The call whose hang-up is on its way, and the phone's "ended" report that waits for it. Under [hangupLock]. */
    private val closingInFlight = HashSet<String>()
    private val endReportWaiting = HashMap<String, CallEndReason>()
    private val _hangupPending = MutableStateFlow(false)
    /** The signal the pump is sending now, and its call: a hang-up of that call cancels it. Under [hangupLock]. */
    private var signalInFlight: Pair<String, Job>? = null
    override val hangupPending: StateFlow<Boolean> = _hangupPending.asStateFlow()

    // Only touched from the queue.
    private var callId: String? = null
    private var contact = Contact("", "", "")
    private var outgoing = false
    private var isContact = false
    private var network: NetworkType? = null
    /** The incoming-call screen is on screen (set by the UI). Only touched from the queue. */
    private var previewVisible = false
    private var shownPhase: CallPhase? = null
    /** The call the phone shows (Telecom, ringtone, notification, service) until it is reported ended. Any thread. */
    @Volatile private var shownCall: String? = null
    /**
     * Set from the queue; also taken by [shutdown]'s timeout branch while the queue may be closing them too, so
     * [session], [mediaJob] and [ticker] are set, and taken and cleared together, under [sessionLock].
     */
    @Volatile private var session: MediaSession? = null
    private val sessionLock = Any()
    @Volatile private var mediaJob: Job? = null
    @Volatile private var ticker: Job? = null
    /** This call's audio route, from the call's audio starting until it ends. Taken and cleared by [stopAudio]. */
    private val audioLock = Any()
    private var audio: AudioRouter? = null
    private var routedVideo = false
    /** The ICE servers fetched before an outgoing call was placed; the next media setup uses them once instead of asking again. */
    @Volatile private var preflightIce: Pair<String, List<org.example.app.calls.session.IceServer>>? = null
    /** Calls whose history (or missed notice) is written: each is written once. */
    private val recorded = LinkedHashSet<String>()

    private val live: Boolean get() = machine.state?.isEnded == false

    /** Starts the queue and listens for server call frames. */
    fun attach(): Job = scope.launch {
        launch { for (job in queue) job() }
        signaling.events.collect { e ->
            when (e) {
                is CallServerEvent.Ring -> socketRing(e)
                else -> enqueue { run(ingest(e)) }
            }
        }
    }

    // CallEngine

    override fun start(contactId: String, video: Boolean) {
        pendingTapMs = clock.nowMs()   // the button press: the phase-timing lines measure from here
        startQueued(contactId, video)
    }

    private fun startQueued(contactId: String, video: Boolean) = enqueue {
        if (live) return@enqueue
        if (org.example.app.core.groups.ChatID.isGroup(contactId)) return@enqueue // a group chat ID is no one to call
        val peer = peers.peer(contactId)
        // The calling screen is up at once; the server is asked for the ICE servers once and that answer is kept for the media setup.
        preflightIce = null
        // The callee's new devices are added to the chat while the ICE check runs; the wait below does not cancel it.
        val reconcile = scope.launch {
            try { beforePlace(contactId) } catch (e: CancellationException) { throw e } catch (_: Exception) { }
        }
        val id = newCallId()
        val net0 = callContext(peer?.isContact == true).network
        _state.value = CallState(contactId, CallPhase.Connecting, video, false, DataMode.entries.first(), net0)
        // A server with calls off says so on the ICE-server fetch: stop before anything is placed or written. A server that
        // does not answer within three seconds is not waited for: the call goes on as it did before this check existed.
        // The ring is sealed with the conversation's keys, so the invite (not the call) waits for the device reconcile, at most
        // RECONCILE_WAIT_MS; the call, its camera and its picture start as soon as the server check has answered.
        pendingBeforeInvite = { withTimeoutOrNull(RECONCILE_WAIT_MS) { reconcile.join() }; Unit }
        try {
            preflightIce = withTimeoutOrNull(PREFLIGHT_MS) { signaling.iceServers() }?.let { lastIceServers = it; id to it }
        } catch (e: CancellationException) {
            throw e
        } catch (e: org.example.app.contracts.ServerException) {
            val ended = when {
                e.suspended -> CallEndReason.AccountSuspended
                e.code == "calls_disabled" -> CallEndReason.Unavailable
                else -> null
            }
            if (ended != null) {
                _state.value = CallState(contactId, CallPhase.Ended(ended), video, false, DataMode.entries.first(), net0)
                return@enqueue
            }
        } catch (_: Exception) {
        }
        begin(id, peer?.contact ?: Contact(contactId, "", ""), isOutgoing = true, contact = peer?.isContact == true)
        // The call service starts before anything goes out: a phone that refuses it fails the call before it rings anyone.
        try {
            controller.reportOutgoing(CallInfo(id, contact, video))
        } catch (_: Exception) {
            preflightIce = null // the call never started: its servers must not be used by another call
            val net = callContext(isContact).network
            _state.value = CallState(contactId, CallPhase.Ended(CallEndReason.Failed), video, false, DataMode.entries.first(), net)
            onQualityRecord(neverRang(CallOutcome.Failed, video, CallRole.Caller, CallEndWhy.LocalError))
            return@enqueue
        }
        startAudio(id, video)
        beforeInvite = pendingBeforeInvite
        pendingBeforeInvite = null
        run(handle(CallEvent.Start(contact, video, id)))
    }

    override fun answer(video: Boolean) = submit(CallEvent.Answer(video))
    override fun decline() = submit(CallEvent.Decline)
    override fun hangUp() = submit(CallEvent.Hangup)
    override fun setMode(preference: ModePreference) = submit(CallEvent.SetPreference(preference))
    override fun setMuted(on: Boolean) = submit(CallEvent.SetMuted(on))
    /** The router moves the sound and reports back what it did (see [startAudio]); with no router running the machine just records the choice. */
    override fun setSpeaker(on: Boolean) = enqueue {
        val router = audio
        if (router != null) router.setSpeaker(on) else run(handle(CallEvent.SetSpeaker(on)))
    }
    override fun setVideo(on: Boolean) = submit(CallEvent.SetVideo(on))

    override fun setNetwork(type: NetworkType) = enqueue {
        // The network the call already runs on (from its context until the first report): a repeat changes nothing,
        // and must not restart the media path again.
        if (type == (network ?: callContext(isContact).network)) {
            network = type
            return@enqueue
        }
        network = type
        // No network: record it only. Nothing can be offered over it, and a mode-change offer made now would block the
        // restart that the network's return needs.
        if (type == NetworkType.Offline) return@enqueue
        // The new network may change the data-mode ceiling, which asks for a mode-change offer. On a path change that
        // offer must be the ICE restart itself (same new profile, sent at once), not a plain offer that makes the
        // restart wait for its answer.
        val fx = restartOnHandover(handle(CallEvent.ContextChanged(callContext(isContact))))
        val restarted = fx.any { it is CallEffect.RestartIce }
        run(fx)
        if (live) {
            val path = handle(CallEvent.PathChanged)
            run(if (restarted) withoutRestartRequest(path) else path)
        }
    }

    override fun reset() = enqueue {
        if (_state.value?.isEnded == true) _state.value = null
    }

    /** Early video: the machine learns whether this device can show the caller's video now (it sends `previewOffer` or `previewStop`). */
    override fun setPreviewVisible(visible: Boolean) = enqueue {
        previewVisible = visible
        if (live) run(handle(CallEvent.ContextChanged(callContext(isContact))))
    }

    /**
     * Sign-out or wipe: ends any call before the session's scope goes, so Telecom, the ringtone, the notification
     * and the call service do not carry over into the next account. A ringing call ends here only (declining would
     * end it on the account's other devices); a call in progress is hung up. Media closes with the call. If the
     * hang-up cannot go out in [SHUTDOWN_MS], the phone's call ends anyway.
     */
    suspend fun shutdown() {
        val done = kotlinx.coroutines.CompletableDeferred<Unit>()
        enqueue {
            if (live) {
                val ringing = !outgoing && machine.state?.phase == CallPhase.Incoming
                run(handle(if (ringing) CallEvent.LocalFailure else CallEvent.Hangup))
            }
            closeMedia()
            stopAudio()
            done.complete(Unit)
        }
        // The queue's part, then the hang-up itself (it is sent from the outbox, and sign-out must not cut it off).
        if (withTimeoutOrNull(SHUTDOWN_MS) { done.await(); _hangupPending.first { !it } } == null) {
            // The hang-up did not go in time: the phone's call ends now (a report that waited for the hang-up goes here).
            val waiting = synchronized(hangupLock) { endReportWaiting.toMap().also { endReportWaiting.clear() } }
            val shown = shownCall
            shownCall = null
            waiting.forEach { (id, reason) -> safely { controller.reportEnded(id, reason) } }
            if (shown != null && shown !in waiting) safely { controller.reportEnded(shown, CallEndReason.HungUp) }
            // The queue is stuck behind the hang-up: close the peer connection and the microphone from here.
            closeMedia()
            stopAudio()
        }
    }

    // IncomingCallSink: a ring that came by push. D7 already opened it and checked the caller.

    override fun ring(outcome: RingOutcome.Ring) {
        scope.launch { pushRing(outcome) }
    }

    private suspend fun pushRing(o: RingOutcome.Ring) {
        val status = withTimeoutOrNull(STATUS_TIMEOUT_MS) {
            try {
                signaling.status(o.callId)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                CallStatus.Unknown
            }
        } ?: CallStatus.Unknown
        val peer = peers.peer(o.fromAccountId)
        val who = peer?.contact ?: Contact(o.fromAccountId, o.callerName, "")
        when (status) {
            // Over before this device could ring: a missed call if nobody answered, otherwise nothing.
            is CallStatus.Ended -> if (status.reason == MISSED) enqueue { missed(CallInfo(o.callId, who, o.video)) }
            CallStatus.Answered -> Unit
            CallStatus.Ringing, CallStatus.Unknown -> enqueue {
                // No WebSocket ring was seen, so no caller device: the machine binds to the device whose answer comes.
                incoming(o.callId, who, "", CallSignalPayload(CallSignalPayload.Kind.ring, o.callId, video = o.video))
            }
        }
    }

    private suspend fun socketRing(e: CallServerEvent.Ring) {
        val peer = peers.peer(e.fromAccountID)
        // A blocked account gets nothing.
        if (peer?.isBlocked == true) return
        val opened = try {
            sealer.open(e.payload, e.fromAccountID)
        } catch (c: CancellationException) {
            throw c
        } catch (_: Exception) {
            return
        }
        // docs/protocol/calls.md: the device in the MLS credential must be the frame's device.
        if (opened.senderDeviceID != null && opened.senderDeviceID != e.fromDeviceID) return
        val p = opened.payload
        if (p.kind != CallSignalPayload.Kind.ring || p.callID != e.callID) return
        // A stranger never rings: a quiet missed call in the message request, as for a push ring (design §6.10).
        if (peer == null || !peer.isContact) {
            try {
                strangers.recordMissedCall(e.callID, e.fromAccountID)
            } catch (c: CancellationException) {
                throw c
            } catch (_: Exception) {
            }
            return
        }
        enqueue { incoming(e.callID, peer.contact, e.fromDeviceID, p) }
    }

    private suspend fun incoming(id: String, who: Contact, device: String, ring: CallSignalPayload) {
        if (live) {
            // Another call is on: this ring is busy for us. Once per call ID (a push ring and a socket ring can both arrive).
            if (id != callId && remember("busy:$id")) onQualityRecord(neverRang(CallOutcome.Busy, ring.video == true))
            return
        }
        if (id in recorded) return
        begin(id, who, isOutgoing = false, contact = true)
        run(handle(CallEvent.Incoming(id, who, device, ring)))
    }

    private suspend fun begin(id: String, who: Contact, isOutgoing: Boolean, contact: Boolean) {
        callId = id
        this.contact = who
        outgoing = isOutgoing
        isContact = contact
        shownPhase = null
        network = null // each call starts from the device's current network, not the last call's
        run(handle(CallEvent.ContextChanged(callContext(contact))))
    }

    private fun missed(call: CallInfo) {
        if (!remember(call.callId)) return
        onQualityRecord(neverRang(CallOutcome.Missed, call.video))
        history.record(if (call.video) CallSummary.MissedVideo else CallSummary.MissedAudio, call.contact.id, outgoing = false)
        safely { controller.reportMissed(call) }
    }

    // The queue

    @Volatile private var phases: CallPhaseTimer? = null
    @Volatile private var quality: CallQualityTracker? = null
    @Volatile private var pendingTapMs: Long? = null
    /** Awaited by the invite just before it is sent (the callee's device reconcile); never by the media setup. */
    @Volatile private var pendingBeforeInvite: (suspend () -> Unit)? = null
    @Volatile private var beforeInvite: (suspend () -> Unit)? = null
    /** The last ICE servers fetched, kept past their expiry: a call whose fetch failed tries them before going on without any. */
    @Volatile private var lastIceServers: List<org.example.app.calls.session.IceServer>? = null
    /** The ICE servers of the call being set up, fetched beside the camera; `configure` and a relay-only invite read it. */
    @Volatile private var iceDeferred: kotlinx.coroutines.Deferred<Result<List<org.example.app.calls.session.IceServer>>>? = null
    @Volatile private var relayOnly = false
    /** The invite goes out beside the media setup; later frames to the peer wait for it. */
    @Volatile private var inviteJob: Job? = null

    private suspend fun ingest(e: CallServerEvent): List<CallEffect> {
        if (e is CallServerEvent.Answered) phase("answered.received")
        return machine.ingest(e)
    }

    private fun phase(name: String, atMs: Long? = null) {
        val line = phases?.mark(name, atMs) ?: return
        safely { log(line) }
    }

    /** Every machine input goes through here, so the phase-timing lines see it. */
    private fun handle(event: CallEvent): List<CallEffect> {
        when (event) {
            is CallEvent.Start -> {
                quality = CallQualityTracker(CallRole.Caller, event.callID, clock, wallClock(), pendingTapMs ?: clock.nowMs(), onQualityRecord)
                phases = CallPhaseTimer(event.callID, caller = true, clock)
                phase("call.tap", pendingTapMs)
                pendingTapMs = null
            }
            is CallEvent.Incoming -> {
                quality = CallQualityTracker(CallRole.Callee, event.callID, clock, wallClock(), null, onQualityRecord)
                phases = CallPhaseTimer(event.callID, caller = false, clock)
                phase("ring.received")
            }
            is CallEvent.Answer -> phase("answer.tapped")
            is CallEvent.LocalOffer -> phase("offer.ready")
            is CallEvent.Media -> when (val m = event.event) {
                is MediaEvent.IceStateChanged -> when (m.state) {
                    IceState.Checking -> phase("ice.checking")
                    IceState.Connected, IceState.Completed -> phase("ice.connected")
                    else -> {}
                }
                is MediaEvent.RemoteVideo -> if (m.on) phase("remote.first_frame")
                else -> {}
            }
            else -> {}
        }
        quality?.event(event)
        return machine.handle(event).also { machine.takeTierChange()?.let { line -> safely { log(line) } } }
    }

    private fun enqueue(job: suspend () -> Unit) {
        queue.trySend(job)
    }

    private fun submit(event: CallEvent) = enqueue { run(handle(event)) }

    /** Runs effects in order. An effect may produce the machine's next input; once the call ends, the rest of the batch is stale. */
    private suspend fun run(effects: List<CallEffect>) {
        // The media session exists before the TURN servers do: the camera (the effects after the invite) starts without
        // waiting for them, and the peer connection is built when they arrive.
        effects.filterIsInstance<CallEffect.ConfigureMedia>().firstOrNull()?.let {
            relayOnly = it.policy == org.example.app.calls.policy.IceTransportPolicy.Relay
            openMediaEarly()
        }
        logEnd(effects)
        for (effect in effects) {
            val next = perform(effect) ?: continue
            run(handle(next))
            if (!live) return
        }
    }

    private suspend fun perform(effect: CallEffect): CallEvent? {
        quality?.effect(effect)
        return performEffect(effect)
    }

    private suspend fun performEffect(effect: CallEffect): CallEvent? = when (effect) {
        is CallEffect.SendFrame -> when (effect.type) {
            CallFrame.INVITE -> sendInviteBesideMedia(effect)
            CallFrame.SIGNAL, CallFrame.HANGUP, CallFrame.DECLINE -> { queueFrame(effect); null }
            else -> { inviteJob?.join(); send(effect) }
        }
        is CallEffect.ConfigureMedia -> configure(effect)
        is CallEffect.SetRelayOnly -> setRelayOnly(effect)
        is CallEffect.MakeOffer -> mediaStep { CallEvent.LocalOffer(it.makeOffer(effect.receive, iceRestart = effect is CallEffect.RestartIce)) }
        is CallEffect.AcceptOffer -> mediaStep { CallEvent.LocalAnswer(it.acceptOffer(effect.sdp, effect.send, effect.receive)) }
        is CallEffect.AcceptAnswer -> mediaStep { it.acceptAnswer(effect.sdp, effect.send); null }
        CallEffect.Rollback -> quietly { it.rollback() }
        is CallEffect.AddCandidate -> quietly { it.add(effect.candidate) }
        is CallEffect.SetAudioMaxBitrate -> quietly { it.setAudioMaxBitrate(effect.bps) }
        is CallEffect.SetVideo -> quietly { it.setVideo(effect.tier, effect.ceiling) }
        is CallEffect.SetMuted -> quietly { it.setMuted(effect.on) }
        CallEffect.OpenAudio -> quietly { it.setAudioOpen(true); phase("audio.activated") }
        is CallEffect.PreviewAccept -> previewAccept(effect)
        is CallEffect.PreviewAddCandidate -> quietly { it.previewAdd(effect.device, effect.candidate) }
        is CallEffect.PreviewVideo -> quietly { it.previewVideo(effect.device, effect.on) }
        is CallEffect.PreviewClose -> quietly { it.previewClose(effect.device) }
        is CallEffect.PreviewPromote -> mediaStep { it.previewPromote(effect.device); null }
        is CallEffect.SetNoiseSuppression -> quietly { it.setNoiseSuppression(effect.mode) }
        is CallEffect.End -> {
            closeMedia()
            stopAudio()
            null
        }
        is CallEffect.RecordHistory -> {
            val id = callId
            if (id != null && remember(id)) history.record(effect.summary, contact.id, effect.outgoing)
            null
        }
        is CallEffect.Publish -> publish(effect.state)
    }

    /** Sends the ring on its own coroutine so the media setup that follows does not wait for the network; a failure fails the call. */
    private fun sendInviteBesideMedia(frame: CallEffect.SendFrame): CallEvent? {
        val id = frame.payload?.callID
        inviteJob = scope.launch {
            beforeInvite?.invoke()
            // Hung up (or another call began) while the device reconcile ran: the callee is not rung.
            if (!live || callId != id) return@launch
            if (relayOnly) {
                // A relay-only call with no TURN server cannot connect: fail before the ring.
                val servers = iceDeferred?.await()?.getOrNull()
                if (servers == null || !hasTurn(servers)) { if (callId == id) submit(CallEvent.LocalFailure); return@launch }
            }
            val failed = send(frame)
            if (failed == null) phase("invite.sent") else if (callId == id) submit(failed)
        }
        return null
    }

    /** `calls.end` once per call (the machine ends a call once), and the reconnect give-up when the 30 s ran out. */
    private fun logEnd(effects: List<CallEffect>) {
        val end = effects.filterIsInstance<CallEffect.End>().firstOrNull() ?: return
        val told = effects.any { it is CallEffect.SendFrame && (it.type == CallFrame.HANGUP || it.type == CallFrame.DECLINE) }
        val by = when (endedBy(end.reason, told)) {
            EndedBy.Local -> LogBy.Local
            EndedBy.Remote -> LogBy.Remote
            EndedBy.Timeout -> LogBy.Timeout
        }
        AppLog.ok(LogOp.CallsEnd, LogField.endReason(end.reason), LogField.by(by))
        if (end.reason == CallEndReason.ConnectionLost) AppLog.fail(LogOp.CallsReconnect)
    }

    /** Seals now, in the machine's order, and hands the frame to the pump; a hang-up is sealed with nothing. */
    private suspend fun queueFrame(frame: CallEffect.SendFrame) {
        val id = frame.payload?.callID ?: callId ?: return
        val sealed = try {
            if (frame.payload != null) seal(frame) else null
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            return // a lost signal is left to ICE and the deadlines
        }
        if (isClosing(frame.type)) {
            val stuck = synchronized(hangupLock) {
                closingInFlight += id // from now the pump sends no more signals of this call
                _hangupPending.value = true
                signalInFlight?.takeIf { it.first == id }?.second
            }
            stuck?.cancel() // a signal of the ending call must not hold the hang-up back
        }
        if (outbox.offer(OutFrame(id, frame, sealed))) scope.launch { pump() }
    }

    private suspend fun pump() {
        while (true) {
            val item = outbox.poll() ?: return
            inviteJob?.join()
            if (isClosing(item.frame.type)) scope.launch { deliverClosing(item) } else sendSignal(item) // each hang-up has its own 10 s
        }
    }

    private suspend fun sendSignal(item: OutFrame) {
        // Checked and registered under the lock the hang-up takes: either the call is already closing (skip), or the hang-up cancels this job.
        val job = synchronized(hangupLock) {
            if (item.callID in closingInFlight) return
            scope.launch(start = kotlinx.coroutines.CoroutineStart.LAZY) { sendQueued(item) }.also { signalInFlight = item.callID to it }
        }
        job.start()
        job.join()
        synchronized(hangupLock) { if (signalInFlight?.second === job) signalInFlight = null }
    }

    private suspend fun sendQueued(item: OutFrame) {
        try {
            signaling.signal(item.callID, requireNotNull(item.sealed))
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            // A lost signal is left to ICE and the deadlines.
        }
    }

    /**
     * Sends the hang-up, again when the socket is back, for 10 s at most. The phone's "ended" report (which stops the
     * call service) and the app's socket wait for it, so the process stays alive until it went or was given up.
     */
    private suspend fun deliverClosing(item: OutFrame) {
        val id = item.callID
        val decline = item.frame.type == CallFrame.DECLINE
        try {
            val result = HangupDelivery.deliver(
                nowMs = clock::nowMs,
                send = { if (decline) signaling.decline(id) else signaling.hangup(id) },
                awaitConnected = { signaling.connected.first { it } },
                onRetry = { attempt, e -> AppLog.retry(LogOp.CallsHangup, LogField.attempt(attempt), LogField.err(e)) },
            )
            when (result) {
                is HangupDelivery.Result.Done -> AppLog.ok(LogOp.CallsHangup, LogField.ms(result.ms), LogField.attempt(result.attempts))
                is HangupDelivery.Result.GaveUp ->
                    AppLog.fail(LogOp.CallsHangup, LogField.err(result.error ?: java.util.concurrent.TimeoutException()), LogField.attempt(result.attempts))
            }
        } finally {
            val waiting = synchronized(hangupLock) {
                closingInFlight -= id
                _hangupPending.value = closingInFlight.isNotEmpty()
                endReportWaiting.remove(id)
            }
            waiting?.let { safely { controller.reportEnded(id, it) } }
        }
    }

    private suspend fun send(frame: CallEffect.SendFrame): CallEvent? {
        val id = frame.payload?.callID ?: callId ?: return null
        return try {
            when (frame.type) {
                CallFrame.INVITE -> signaling.invite(id, contact.id, frame.payload?.video ?: false, seal(frame))
                CallFrame.ANSWER -> signaling.answer(id, seal(frame)).also { phase("answer.sent") }
            }
            null
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            // A call that cannot be placed or answered fails; a lost signal is left to ICE and the deadlines.
            if (frame.type == CallFrame.INVITE || frame.type == CallFrame.ANSWER) CallEvent.LocalFailure else null
        }
    }

    private suspend fun seal(frame: CallEffect.SendFrame): ByteArray = sealer.seal(requireNotNull(frame.payload), contact.id)

    /** The servers fetched before this call was placed, once, and only for that call. */
    private fun takePreflight(): List<org.example.app.calls.session.IceServer>? {
        val kept = preflightIce
        preflightIce = null
        return kept?.takeIf { it.first == callId }?.second
    }

    private suspend fun openMediaEarly() {
        closeMedia()
        iceDeferred = null
        try {
            val s = media.create()
            synchronized(sessionLock) {
                session = s
                mediaJob = scope.launch { s.events.collect { submit(CallEvent.Media(it)) } }
            }
            s.setFirstLocalFrameHandler { phase("camera.first_local_frame") }
            val preflight = takePreflight()
            iceDeferred = scope.async { runCatching { preflight ?: fetchServers() } } // a failure is rethrown in `configure`, not into the scope
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            // `configure` fails the call: there is no session.
        }
    }

    /**
     * The ICE servers: one try, one retry on a shorter limit. A server that is down does not end the call (that would ring the
     * callee and then hang up on them): it goes on with no relay servers and ICE decides. "Calls off" and "suspended" are answers
     * and end the call as before.
     */
    private suspend fun fetchServers(): List<org.example.app.calls.session.IceServer> {
        for (limit in longArrayOf(2_000, 1_500)) {
            try {
                withTimeoutOrNull(limit) { signaling.iceServers() }?.let { lastIceServers = it; return it }
            } catch (e: CancellationException) {
                throw e
            } catch (e: org.example.app.contracts.ServerException) {
                if (e.suspended || e.code == "calls_disabled") throw e
            } catch (_: Exception) {
            }
        }
        // Not fetched: the last servers fetched (their TURN relay may still accept the credentials), else none, which reaches only a peer on the same network.
        return lastIceServers.orEmpty()
    }

    private fun hasTurn(servers: List<org.example.app.calls.session.IceServer>) =
        servers.any { s -> s.urls.any { it.startsWith("turn:", ignoreCase = true) || it.startsWith("turns:", ignoreCase = true) } }

    private suspend fun configure(effect: CallEffect.ConfigureMedia): CallEvent? {
        return try {
            val s = session ?: run { openMediaEarly(); session } ?: return CallEvent.LocalFailure
            val servers = (iceDeferred ?: return CallEvent.LocalFailure).await().getOrThrow()
            phase("turn.fetched")
            // A relay-only call (IP hiding, or a stranger) cannot connect without a TURN server.
            if (effect.policy == org.example.app.calls.policy.IceTransportPolicy.Relay && !hasTurn(servers)) return CallEvent.LocalFailure
            s.configure(servers, effect.policy, effect.video, caller = outgoing)
            phase("pc.configured")
            CallEvent.RelayAvailable(effect.policy == org.example.app.calls.policy.IceTransportPolicy.All && hasTurn(servers))
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            CallEvent.LocalFailure
        }
    }

    /** Reconnect through the relay: a refused configuration is logged and the normal restart goes on. */
    private suspend fun setRelayOnly(effect: CallEffect.SetRelayOnly): CallEvent? {
        val s = session ?: return null
        val ok = try {
            s.setRelayOnly()
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            false
        }
        val fields = arrayOf(LogField.kind(LogKind.RelayOnly), LogField.attempt(effect.attempt))
        if (ok) AppLog.ok(LogOp.CallsReconnect, *fields) else AppLog.fail(LogOp.CallsReconnect, *fields)
        return null
    }

    /** A preview that cannot be set up is dropped and the call goes on: it never fails the call. */
    private suspend fun previewAccept(effect: CallEffect.PreviewAccept): CallEvent? {
        val s = session ?: return null
        return try {
            CallEvent.LocalPreviewAnswer(effect.device, s.previewAccept(effect.device, effect.sdp, effect.send, effect.receive))
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            quietly { it.previewClose(effect.device) }
            null
        }
    }

    private suspend fun mediaStep(step: suspend (MediaSession) -> CallEvent?): CallEvent? {
        val s = session ?: return CallEvent.LocalFailure
        return try {
            step(s)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            CallEvent.LocalFailure
        }
    }

    private suspend fun quietly(step: suspend (MediaSession) -> Unit): CallEvent? {
        val s = session ?: return null
        try {
            step(s)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            // Best effort: a failure that matters shows up as an ICE state or in the stats.
        }
        return null
    }

    private suspend fun closeMedia() {
        val (t, m, s) = synchronized(sessionLock) {
            Triple(ticker, mediaJob, session).also {
                ticker = null
                mediaJob = null
                session = null
            }
        }
        t?.cancel()
        m?.cancel()
        s ?: return
        try {
            s.close()
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
        }
    }

    @Volatile private var ringingJob: Job? = null

    /**
     * The ring UI of a verified incoming call is up: tell the caller's device once (`call.ringing`). A low-priority frame
     * on its own coroutine, so it never waits for or delays the answer, decline or hang-up (they go through the outbox).
     * A push-woken device waits, passively, for the socket (no retry, no wake-up); it is cancelled (by `publish`, on the queue) when the call leaves
     * the ringing state. A failed send (an older server may refuse the frame) is only logged.
     */
    private fun announceRinging(id: String) {
        ringingJob = scope.launch {
            try {
                signaling.connected.first { it }
                // No engine state is read here (this is off the queue): publish cancels this job when the call leaves ringing.
                kotlin.coroutines.coroutineContext.ensureActive()
                signaling.ringing(id)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                safely { AppLog.fail(LogOp.CallsRinging, LogField.err(e)) }
            }
        }
    }

    /** Publishes the state and tells the phone about each new phase once. A phone that refuses a ring fails the call. */
    private fun publish(s: CallState?): CallEvent? {
        _state.value = s
        if (s != null && !s.isEnded) videoChanged(s.isVideoOn)
        val id = callId ?: return null
        val phase = s?.phase ?: return null
        val before = shownPhase
        if (phase == before) return null
        shownPhase = phase
        if (phase != CallPhase.Incoming) ringingJob?.cancel()
        shownCall = if (phase is CallPhase.Ended) null else id
        if (phase is CallPhase.Ended) stopAudio()
        if (!phase.isEnded() && ticker == null) startTicker()
        val call = CallInfo(id, contact, s.isVideoCall)
        return when (phase) {
            CallPhase.Incoming ->
                if (before == null) refused { controller.reportIncoming(call) }.also { if (it == null) announceRinging(id) } else null
            // Reported by start(), before the invite.
            CallPhase.Ringing -> null
            // The call service starts here; a phone that refuses it (ForegroundServiceStartNotAllowedException) fails the call.
            CallPhase.Connecting ->
                if (before == CallPhase.Incoming || before == CallPhase.Ringing) {
                    refused { controller.reportAnswered(id, s.isVideoOn) } ?: startAudio(id, s.isVideoOn).let { null }
                } else null
            CallPhase.Active -> {
                if (before != CallPhase.Reconnecting) safely { controller.reportActive(id) }
                null
            }
            CallPhase.Reconnecting -> null
            is CallPhase.Ended -> {
                // A hang-up still on its way keeps the call service (and so the process) up: its delivery reports the end.
                val waits = synchronized(hangupLock) {
                    (id in closingInFlight).also { if (it) endReportWaiting[id] = phase.reason }
                }
                // A call that never connected (declined, ring cancelled) ends its ringing now; only the service waits for the send.
                val neverConnected = before == null || before == CallPhase.Incoming || before == CallPhase.Ringing
                if (!waits) safely { controller.reportEnded(id, phase.reason) }
                else if (neverConnected) safely { controller.reportRingEnded(id, phase.reason) }
                null
            }
        }
    }

    /**
     * The call's audio starts (answered, or placed): the router takes over the sound. What it reports is the truth,
     * so it goes into the machine as [CallEvent.SetSpeaker] and the speaker button shows it. Does nothing if already
     * running.
     */
    private fun startAudio(id: String, video: Boolean) {
        val router = synchronized(audioLock) {
            if (audio != null) return
            routedVideo = video
            // A controller that routes nothing: speaker taps then go straight to the call state.
            controller.audioRouter(id).takeUnless { it === NoAudioRouter }?.also { audio = it } ?: return
        }
        try {
            router.start(video) { on -> submit(CallEvent.SetSpeaker(on)) }
        } catch (_: Exception) {
            // No route is better than no call: the sound stays where the phone puts it.
        }
    }

    /** Gives the sound back, on every way a call can end. Safe to call again. */
    private fun stopAudio() {
        val router = synchronized(audioLock) { audio.also { audio = null } } ?: return
        try {
            router.release()
        } catch (_: Exception) {
        }
    }

    /** Own video went on or off (from the published state): video alone moves the sound to the speaker, unless a headset is connected. */
    private fun videoChanged(on: Boolean) {
        val router = synchronized(audioLock) {
            if (routedVideo == on) return
            routedVideo = on
            audio
        } ?: return
        try {
            router.setVideo(on)
        } catch (_: Exception) {
        }
    }

    private fun startTicker() = synchronized(sessionLock) {
        if (ticker != null) return@synchronized
        ticker = scope.launch {
            var n = 0
            while (true) {
                delay(TICK_MS)
                submit(CallEvent.Tick)
                if (++n % STATS_EVERY_TICKS == 0) enqueue { sampleStats() }
            }
        }
    }

    private suspend fun sampleStats() {
        val phase = machine.state?.phase
        if (phase != CallPhase.Active && phase != CallPhase.Reconnecting) return
        val s = session ?: return
        val stats = try {
            s.stats()
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            return
        }
        if (stats.bytesReceived > 0) phase("audio.first_packet")
        run(handle(CallEvent.Stats(stats)))
    }

    /** The record of a ring that never reached the call machine. */
    private fun neverRang(
        outcome: CallOutcome, video: Boolean, role: CallRole = CallRole.Callee, why: CallEndWhy = CallEndWhy.Other,
    ): CallQualityRecord =
        callContext(false).let { c ->
            CallQualityTracker.neverRang(
                role, wallClock(), video, outcome, CallQualityTracker.netKind(c.network),
                CallQualityTracker.dataModeWord(DataModePolicy.ceiling(c.server, c.settings.call, c.network, null)), why,
            )
        }

    private fun callContext(contact: Boolean): CallContext {
        val c = context(contact).copy(canShowPreview = previewVisible && unlockedAndOn())
        return network?.let { c.copy(network = it) } ?: c
    }

    private fun remember(id: String): Boolean {
        if (!recorded.add(id)) return false
        if (recorded.size > MAX_REMEMBERED_CALLS) recorded.remove(recorded.first())
        return true
    }

    private fun CallPhase.isEnded() = this is CallPhase.Ended

    private inline fun safely(block: () -> Unit) {
        try {
            block()
        } catch (_: Exception) {
            // The phone's view of the call is best effort once it rang.
        }
    }

    private inline fun refused(block: () -> Unit): CallEvent? = try {
        block()
        null
    } catch (_: Exception) {
        CallEvent.LocalFailure
    }
}

/**
 * Effects of a network change: the mode-change offer becomes the ICE restart itself. When it did, the mode-change
 * frame goes too: the restart offer already carries the new ceiling, and a mode-change frame ahead of it makes the
 * peer send its own plain offer, which wins the glare and drops the restart.
 */
internal fun restartOnHandover(effects: List<CallEffect>): List<CallEffect> {
    val fx = effects.map { if (it is CallEffect.CreateOffer) CallEffect.RestartIce(it.receive) else it }
    if (fx.none { it is CallEffect.RestartIce }) return fx
    return fx.filterNot { it is CallEffect.SendFrame && it.payload?.kind == CallSignalPayload.Kind.modeChange }
}

/** After [restartOnHandover] restarted: drop the SDP-less "please restart" request, so the peer starts no competing restart. */
internal fun withoutRestartRequest(effects: List<CallEffect>): List<CallEffect> = effects.filterNot {
    it is CallEffect.SendFrame && it.payload?.kind == CallSignalPayload.Kind.renegotiate && it.payload?.sdp == null
}
