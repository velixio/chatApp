package org.example.app.calls.quality

import org.example.app.calls.policy.IceState
import org.example.app.calls.policy.MediaStats
import org.example.app.calls.policy.VideoTier
import org.example.app.calls.session.CallEffect
import org.example.app.calls.session.CallEvent
import org.example.app.calls.session.CallServerEvent
import org.example.app.calls.session.Clock
import org.example.app.calls.session.MediaEvent
import org.example.app.contracts.DataMode as WireMode
import org.example.app.core.calls.CallEndReason
import org.example.app.core.calls.CallPhase
import org.example.app.core.calls.CallState
import org.example.app.core.calls.DataMode
import org.example.app.core.calls.NetworkType
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

class CallQualityTrackerTest {
    private class Fake : Clock {
        var now = 10_000L
        override fun nowMs() = now
    }

    private val clock = Fake()
    private val records = mutableListOf<CallQualityRecord>()

    private fun tracker(role: CallRole = CallRole.Caller) =
        CallQualityTracker(role, "c", clock, wallNowMs = 1_700_000_000_000L, setupStartMs = clock.nowMs()) { records += it }

    private fun state(
        phase: CallPhase = CallPhase.Ringing, videoCall: Boolean = false, videoOn: Boolean = false,
        network: NetworkType = NetworkType.Wifi, mode: DataMode = DataMode.Balanced,
    ) = CallState("x", phase, videoCall, videoOn, mode, network)

    private fun CallQualityTracker.publish(s: CallState) = effect(CallEffect.Publish(s))
    private fun CallQualityTracker.ice(s: IceState) = event(CallEvent.Media(MediaEvent.IceStateChanged(s)))
    private fun CallQualityTracker.end(r: CallEndReason) = effect(CallEffect.End(r))

    @Test
    fun connectedCallEndedByUs() {
        val t = tracker()
        t.publish(state(videoCall = true))
        clock.now += 2_500
        t.ice(IceState.Connected)
        clock.now += 30_000
        t.event(CallEvent.Hangup)
        t.end(CallEndReason.HungUp)
        val r = records.single()
        assertEquals(CallOutcome.Connected, r.outcome)
        assertEquals(CallEndWhy.Hangup, r.endReason)
        assertEquals(2_500, r.setupMs)
        assertEquals(30, r.durationS)
        assertTrue(r.video)
        assertEquals(CallRole.Caller, r.role)
    }

    @Test
    fun remoteHangup() {
        val t = tracker()
        t.ice(IceState.Connected)
        t.end(CallEndReason.HungUp)
        assertEquals(CallEndWhy.RemoteHangup, records.single().endReason)
    }

    @Test
    fun cancelledBeforeAnswer() {
        val t = tracker()
        t.publish(state())
        t.event(CallEvent.Hangup)
        t.end(CallEndReason.HungUp)
        val r = records.single()
        assertEquals(CallOutcome.Cancelled, r.outcome)
        assertEquals(CallEndWhy.Hangup, r.endReason)
        assertNull(r.setupMs)
    }

    @Test
    fun declinedByUsAndByThem() {
        val us = tracker(CallRole.Callee)
        us.event(CallEvent.Decline)
        us.end(CallEndReason.Declined)
        assertEquals(CallOutcome.Declined, records[0].outcome)
        assertEquals(CallEndWhy.Hangup, records[0].endReason)
        val them = tracker()
        them.end(CallEndReason.Declined)
        assertEquals(CallOutcome.Declined, records[1].outcome)
        assertEquals(CallEndWhy.RemoteHangup, records[1].endReason)
    }

    @Test
    fun missed() {
        tracker(CallRole.Callee).end(CallEndReason.Missed)
        assertEquals(CallOutcome.Missed, records.single().outcome)
        assertEquals(CallEndWhy.Timeout, records.single().endReason)
    }

    @Test
    fun busyFromServerReason() {
        val t = tracker()
        t.event(CallEvent.Server(CallServerEvent.Ended("c", "busy")))
        t.end(CallEndReason.Failed)
        assertEquals(CallOutcome.Busy, records.single().outcome)
    }

    @Test
    fun aBusyEndForAnotherCallIsIgnored() {
        val t = tracker()
        t.event(CallEvent.Server(CallServerEvent.Ended("other-call", "busy")))
        t.end(CallEndReason.Failed)
        assertEquals(CallOutcome.Failed, records.single().outcome)
    }

    @Test
    fun failedAfterIceFailed() {
        val t = tracker()
        t.ice(IceState.Checking)
        t.ice(IceState.Failed)
        t.end(CallEndReason.Failed)
        assertEquals(CallOutcome.Failed, records.single().outcome)
        assertEquals(CallEndWhy.IceFailed, records.single().endReason)
    }

    @Test
    fun failedByLocalError() {
        val t = tracker()
        t.event(CallEvent.LocalFailure)
        t.end(CallEndReason.Failed)
        assertEquals(CallEndWhy.LocalError, records.single().endReason)
    }

    @Test
    fun failedByTimeout() {
        val t = tracker()
        clock.now += 30_000
        t.end(CallEndReason.Failed)
        assertEquals(CallEndWhy.Timeout, records.single().endReason)
    }

    @Test
    fun failedForAnyOtherReason() {
        val t = tracker()
        clock.now += 1_000
        t.end(CallEndReason.Failed)
        assertEquals(CallEndWhy.Other, records.single().endReason)
    }

    @Test
    fun connectionLostAfterConnecting() {
        val t = tracker()
        t.ice(IceState.Connected)
        t.ice(IceState.Disconnected)
        t.end(CallEndReason.ConnectionLost)
        val r = records.single()
        assertEquals(CallOutcome.Connected, r.outcome)
        assertEquals(CallEndWhy.IceFailed, r.endReason)
        assertEquals(1, r.iceDisconnects)
    }

    @Test
    fun answeredElsewhereCountsAsMissed() {
        tracker(CallRole.Callee).end(CallEndReason.AnsweredElsewhere)
        assertEquals(CallOutcome.Missed, records.single().outcome)
        assertEquals(CallEndWhy.Other, records.single().endReason)
    }

    @Test
    fun callsThatNeverStartedAreNotRecorded() {
        tracker().end(CallEndReason.Unavailable)
        tracker().end(CallEndReason.AccountSuspended)
        assertTrue(records.isEmpty())
    }

    @Test
    fun oneRecordPerCall() {
        val t = tracker()
        t.end(CallEndReason.Missed)
        t.end(CallEndReason.Missed)
        assertEquals(1, records.size)
    }

    @Test
    fun calleeSetupStartsAtAnswer() {
        val t = CallQualityTracker(CallRole.Callee, "c", clock, 1_700_000_000_000L, setupStartMs = null) { records += it }
        clock.now += 5_000 // ringing
        t.event(CallEvent.Answer(video = false))
        clock.now += 1_200
        t.ice(IceState.Connected)
        t.end(CallEndReason.HungUp)
        assertEquals(1_200, records.single().setupMs)
    }

    @Test
    fun contextComesFromTheFirstPublishedState() {
        val t = tracker()
        t.publish(state(network = NetworkType.Mobile, mode = DataMode.UltraLow))
        t.publish(state(network = NetworkType.Wifi, mode = DataMode.High, videoOn = true))
        t.end(CallEndReason.Missed)
        val r = records.single()
        assertEquals(NetKind.Cellular, r.network)
        assertEquals(DataModeWord.DataSaver, r.dataMode) // ultra low is the smallest data-saving mode
        assertTrue(r.video) // video went on later
    }

    @Test
    fun noPublishedStateGivesDefaults() {
        tracker().end(CallEndReason.Missed)
        assertEquals(NetKind.Other, records.single().network)
        assertEquals(DataModeWord.Balanced, records.single().dataMode)
    }

    @Test
    fun statsAndTiersFlowIn() {
        val t = tracker()
        t.ice(IceState.Connected)
        t.event(CallEvent.Stats(MediaStats(roundTripTime = 0.042, inboundLossFraction = 0.05, pathLocal = "host", pathRemote = "srflx", videoLimit = "bandwidth", videoFreezeCount = 2, videoFreezeSeconds = 1.5, captureStarts = 2)))
        t.effect(CallEffect.SetVideo(VideoTier.P360, WireMode.High))
        t.effect(CallEffect.SetVideo(VideoTier.P1080, WireMode.Balanced)) // clamped to the ceiling: p360 again, no change
        t.effect(CallEffect.SetVideo(null, WireMode.Balanced)) // video off: not a tier
        t.end(CallEndReason.HungUp)
        val r = records.single()
        assertEquals(42, r.rttMs)
        assertEquals(5.0, r.lossPct!!, 0.0001)
        assertEquals(PathType.Host, r.pathLocal)
        assertEquals(PathType.Srflx, r.pathRemote)
        assertEquals(SendLimit.Bandwidth, r.limit)
        assertEquals(2, r.freezeCount)
        assertEquals(1_500L, r.freezeMs)
        assertEquals(1, r.captureRestarts)
        assertEquals(QualityTier.P360, r.topTier)
        assertEquals(0, r.tierChanges)
    }

    @Test
    fun instantRecordForACallThatNeverRang() {
        val r = CallQualityTracker.neverRang(CallRole.Callee, 1_700_000_000_000L, video = true, CallOutcome.Busy, NetKind.Wifi, DataModeWord.High)
        assertEquals(CallOutcome.Busy, r.outcome)
        assertEquals(CallEndWhy.Other, r.endReason)
        assertEquals(0, r.durationS)
        assertTrue(r.video)
    }
}
