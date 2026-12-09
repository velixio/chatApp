package org.example.app.calls.quality

import org.example.app.calls.policy.MediaStats
import org.example.app.calls.policy.VideoLadder
import org.example.app.calls.session.CallEffect
import org.example.app.calls.session.CallEvent
import org.example.app.calls.session.CallMachine
import org.example.app.calls.session.CallServerEvent
import org.example.app.calls.session.Clock
import org.example.app.calls.session.MediaEvent
import org.example.app.core.calls.CallEndReason
import org.example.app.core.calls.DataMode
import org.example.app.core.calls.NetworkType
import kotlin.math.roundToInt
import kotlin.math.roundToLong

/**
 * Follows one call through the machine's inputs ([event]) and outputs ([effect]) and hands one [CallQualityRecord] to
 * [onRecord] when the call ends. It reads only enums, counters and times from what it sees: it never keeps the contact,
 * the call ID, or anything from the signalling or the candidates.
 */
class CallQualityTracker(
    private val role: CallRole,
    /** Only to tell this call's server frames from another call's; never put in the record. */
    private val callId: String,
    private val clock: Clock,
    wallNowMs: Long,
    /** Monotonic time of the tap (caller) or null (callee: the answer sets it). */
    setupStartMs: Long?,
    private val onRecord: (CallQualityRecord) -> Unit,
) {
    private val recorder = CallQualityRecorder(
        role,
        startedAtMs = wallNowMs - (setupStartMs?.let { clock.nowMs() - it } ?: 0L),
        setupStartMs = setupStartMs,
    )
    private var setupMono = setupStartMs ?: clock.nowMs()
    private var contextSeen = false
    private var localHangup = false
    private var localDecline = false
    private var localFailure = false
    private var iceFailed = false
    private var connected = false
    private var remoteReason: String? = null
    private var done = false

    fun event(e: CallEvent) {
        if (done) return
        val now = clock.nowMs()
        when (e) {
            is CallEvent.Answer -> { recorder.setupStart(now); setupMono = now }
            CallEvent.Hangup -> localHangup = true
            CallEvent.Decline -> localDecline = true
            CallEvent.LocalFailure -> localFailure = true
            is CallEvent.Server -> (e.event as? CallServerEvent.Ended)?.takeIf { it.callID == callId }?.let { remoteReason = it.reason }
            is CallEvent.Media -> (e.event as? MediaEvent.IceStateChanged)?.let {
                recorder.iceState(now, it.state)
                if (it.state == org.example.app.calls.policy.IceState.Failed) iceFailed = true
                if (it.state == org.example.app.calls.policy.IceState.Connected || it.state == org.example.app.calls.policy.IceState.Completed) connected = true
            }
            is CallEvent.Stats -> recorder.stats(now, sample(e.stats))
            else -> {}
        }
    }

    fun effect(f: CallEffect) {
        if (done) return
        when (f) {
            is CallEffect.SetVideo -> f.tier?.let { recorder.tierSent(VideoLadder.clampTier(it, f.ceiling)) }
            is CallEffect.Publish -> f.state?.let { s ->
                if (!contextSeen) {
                    contextSeen = true
                    recorder.setContext(netKind(s.network), dataModeWord(s.effectiveMode))
                }
                if (s.isVideoCall || s.isVideoOn) recorder.videoOn()
            }
            is CallEffect.End -> finish(f.reason)
            else -> {}
        }
    }

    private fun finish(reason: CallEndReason) {
        done = true
        val now = clock.nowMs()
        val pair = classify(reason, now) ?: return
        try {
            onRecord(recorder.finish(now, pair.first, pair.second))
        } catch (_: Exception) {
            // A record that cannot be delivered never changes the call.
        }
    }

    /** Null for a call that never started (calls off, account suspended): nothing was placed, nothing is recorded. */
    private fun classify(reason: CallEndReason, now: Long): Pair<CallOutcome, CallEndWhy>? {
        val byUs = if (localHangup || localDecline) CallEndWhy.Hangup else CallEndWhy.RemoteHangup
        return when (reason) {
            CallEndReason.Unavailable, CallEndReason.AccountSuspended -> null
            CallEndReason.HungUp ->
                (if (connected) CallOutcome.Connected else CallOutcome.Cancelled) to byUs
            CallEndReason.Declined -> CallOutcome.Declined to byUs
            CallEndReason.Missed -> CallOutcome.Missed to CallEndWhy.Timeout
            CallEndReason.AnsweredElsewhere -> CallOutcome.Missed to CallEndWhy.Other
            CallEndReason.ConnectionLost ->
                (if (connected) CallOutcome.Connected else CallOutcome.Failed) to CallEndWhy.IceFailed
            CallEndReason.Failed -> {
                val outcome = when {
                    remoteReason == "busy" -> CallOutcome.Busy
                    connected -> CallOutcome.Connected
                    else -> CallOutcome.Failed
                }
                val why = when {
                    outcome == CallOutcome.Busy -> CallEndWhy.RemoteHangup
                    iceFailed -> CallEndWhy.IceFailed
                    localFailure -> CallEndWhy.LocalError
                    !connected && now - setupMono >= CallMachine.SETUP_DEADLINE_MS -> CallEndWhy.Timeout
                    else -> CallEndWhy.Other
                }
                outcome to why
            }
        }
    }

    private fun sample(m: MediaStats) = QualitySample(
        rttMs = m.roundTripTime?.let { (it * 1000).roundToInt().coerceIn(0, 60_000) },
        lossPct = (m.inboundLossFraction * 100).coerceIn(0.0, 100.0),
        pathLocal = PathType.fromStat(m.pathLocal),
        pathRemote = PathType.fromStat(m.pathRemote),
        relayProto = RelayProto.fromStat(m.relayProto),
        pairChanges = m.selectedPairChanges,
        freezeCount = m.videoFreezeCount,
        freezeMs = (m.videoFreezeSeconds * 1000).roundToLong().coerceAtLeast(0),
        limit = SendLimit.fromStat(m.videoLimit),
        captureStarts = m.captureStarts,
    )

    companion object {
        fun netKind(n: NetworkType): NetKind = when (n) {
            NetworkType.Wifi -> NetKind.Wifi
            NetworkType.Mobile -> NetKind.Cellular
            NetworkType.Offline -> NetKind.Other
        }

        /** The app's smallest mode (ultra low) is reported as data saver: the server has no word for it. */
        fun dataModeWord(m: DataMode): DataModeWord = when (m) {
            DataMode.High -> DataModeWord.High
            DataMode.Balanced -> DataModeWord.Balanced
            DataMode.DataSaver, DataMode.UltraLow -> DataModeWord.DataSaver
        }

        /** A ring that never reached the machine (busy with another call, or already over when this device woke). */
        fun neverRang(
            role: CallRole, startedAtMs: Long, video: Boolean, outcome: CallOutcome, network: NetKind, dataMode: DataModeWord,
            why: CallEndWhy = CallEndWhy.Other,
        ): CallQualityRecord {
            val r = CallQualityRecorder(role, startedAtMs, setupStartMs = null)
            r.setContext(network, dataMode)
            if (video) r.videoOn()
            return r.finish(0L, outcome, why)
        }
    }
}
