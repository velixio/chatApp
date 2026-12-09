package org.example.app.calls.android

import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import org.example.app.calls.policy.AudioProfile
import org.example.app.calls.policy.IceTransportPolicy
import org.example.app.calls.policy.MediaStats
import org.example.app.calls.policy.VideoTier
import org.example.app.calls.session.CallContext
import org.example.app.calls.session.CallFrame
import org.example.app.calls.session.HangupDelivery
import org.example.app.calls.session.CallServerEvent
import org.example.app.calls.session.CallSignaling
import org.example.app.calls.session.CallStatus
import org.example.app.calls.session.Clock
import org.example.app.calls.session.IceServer
import org.example.app.calls.policy.IceState
import org.example.app.calls.session.MediaEvent
import org.example.app.calls.session.MediaSession
import org.example.app.calls.session.MediaSessionFactory
import org.example.app.contracts.CallSealException
import org.example.app.contracts.CallSignalPayload
import org.example.app.contracts.CallSignalSealer
import org.example.app.contracts.DataMode
import org.example.app.contracts.IceCandidate
import org.example.app.contracts.OpenedCallSignal
import org.example.app.contracts.RingOutcome
import org.example.app.core.calls.CallEndReason
import org.example.app.core.calls.CallPhase
import org.example.app.core.calls.ModePreference
import org.example.app.core.calls.NetworkType
import org.example.app.core.chats.CallSummary
import org.example.app.core.chats.Contact
import org.example.app.core.settings.CallSettings
import org.example.app.core.settings.IPHiding
import org.example.app.core.settings.NoiseSuppression
import org.example.app.core.settings.ServerPolicy
import org.example.app.core.settings.UserSettings
import org.example.app.push.MissedCallRecorder
import org.junit.Test
import org.example.app.core.calls.DataMode as CoreMode

@OptIn(ExperimentalCoroutinesApi::class)
class LiveCallEngineTest {
    private val bob = Contact("bob", "Bob", "bob")
    private val json = Json { explicitNulls = false }

    /** "<account>/<device>|<json>", opened as the real sealer would: the sender account must match. */
    private inner class PlainSealer : CallSignalSealer {
        override suspend fun seal(payload: CallSignalPayload, to: String): ByteArray =
            "me/d0|${json.encodeToString(CallSignalPayload.serializer(), payload)}".encodeToByteArray()

        override suspend fun open(data: ByteArray, from: String): OpenedCallSignal {
            val text = data.decodeToString()
            val credential = text.substringBefore('|')
            val p = runCatching { json.decodeFromString(CallSignalPayload.serializer(), text.substringAfter('|')) }
                .getOrElse { throw CallSealException.Undecryptable }
            if (credential.substringBefore('/') != from) throw CallSealException.WrongSender
            return OpenedCallSignal(p, credential.substringAfter('/'))
        }

        fun from(account: String, device: String, p: CallSignalPayload) =
            "$account/$device|${json.encodeToString(CallSignalPayload.serializer(), p)}".encodeToByteArray()
    }

    private class FakeSignaling : CallSignaling {
        override val events = MutableSharedFlow<CallServerEvent>()
        val frames = mutableListOf<String>()
        var status: suspend () -> CallStatus = { CallStatus.Ringing }
        override suspend fun invite(callID: String, to: String, video: Boolean, payload: ByteArray) { frames += CallFrame.INVITE }
        override suspend fun answer(callID: String, payload: ByteArray) { frames += CallFrame.ANSWER }
        @Volatile var signalGate: CompletableDeferred<Unit>? = null
        override suspend fun signal(callID: String, payload: ByteArray) { signalGate?.await(); frames += CallFrame.SIGNAL }
        @Volatile var servers: List<IceServer>? = null
        val connectedFlow = kotlinx.coroutines.flow.MutableStateFlow(true)
        override val connected: kotlinx.coroutines.flow.Flow<Boolean> get() = connectedFlow
        /** The socket is down for this many hang-up tries: each fails like a send on a closed socket. */
        @Volatile var hangupFailures = 0
        var hangupTries = 0
        @Volatile var declineFailures = 0
        override suspend fun decline(callID: String) {
            if (declineFailures > 0) { declineFailures--; connectedFlow.value = false; throw org.example.app.contracts.ServerException(0, "network", null, null) }
            frames += CallFrame.DECLINE
        }
        var hangupBlocks = false
        @Volatile var hangupGate: CompletableDeferred<Unit>? = null
        override suspend fun hangup(callID: String) {
            hangupTries++
            if (hangupFailures > 0) { hangupFailures--; connectedFlow.value = false; throw org.example.app.contracts.ServerException(0, "network", null, null) }
            if (hangupBlocks) kotlinx.coroutines.awaitCancellation()
            hangupGate?.await()
            frames += CallFrame.HANGUP
        }
        val ringingSent = mutableListOf<String>()
        var ringingError: Exception? = null
        override suspend fun ringing(callID: String) { ringingError?.let { throw it }; ringingSent += callID }
        override suspend fun status(callID: String): CallStatus = status()
        var iceError: Exception? = null
        val iceFetches = java.util.concurrent.atomic.AtomicInteger()
        @Volatile var iceGate: CompletableDeferred<Unit>? = null
        override suspend fun iceServers(): List<IceServer> {
            val n = iceFetches.incrementAndGet(); iceGate?.await(); iceError?.let { throw it }
            return servers ?: listOf(IceServer(listOf("turn:fetch$n"), "u", "c"))
        }
    }

    private class FakeMedia : MediaSession {
        override val events = MutableSharedFlow<MediaEvent>()
        var closed = 0
        val closeCalls = java.util.concurrent.atomic.AtomicInteger()
        @Volatile var closeDelayMs = 0L
        @Volatile var configured = false
        @Volatile var lastIce: List<IceServer> = emptyList()
        @Volatile var lastCaller: Boolean? = null
        @Volatile var videoBeforeConfigure: Boolean? = null
        override suspend fun setVideo(tier: VideoTier?, ceiling: DataMode) { if (tier != null && videoBeforeConfigure == null) videoBeforeConfigure = !configured }
        override suspend fun configure(iceServers: List<IceServer>, policy: IceTransportPolicy, video: Boolean, caller: Boolean) { lastIce = iceServers; lastCaller = caller; configured = true }
        val offers = mutableListOf<Boolean>()
        val offerProfiles = mutableListOf<AudioProfile>()
        /** Media calls in order: "relayOnly", "restart", "offer". */
        val order = java.util.concurrent.CopyOnWriteArrayList<String>()
        @Volatile var relayOnlyResult = true
        override suspend fun setRelayOnly(): Boolean { order += "relayOnly"; return relayOnlyResult }
        override suspend fun makeOffer(receive: AudioProfile, iceRestart: Boolean): String { order += if (iceRestart) "restart" else "offer"; offers += iceRestart; offerProfiles += receive; return SDP }
        override suspend fun acceptOffer(sdp: String, send: AudioProfile, receive: AudioProfile) = SDP
        override suspend fun acceptAnswer(sdp: String, send: AudioProfile) = Unit
        override suspend fun rollback() = Unit
        override suspend fun add(candidate: IceCandidate) = Unit
        override suspend fun setAudioMaxBitrate(bps: Int) = Unit
        override suspend fun setMuted(on: Boolean) = Unit
        override suspend fun setNoiseSuppression(mode: NoiseSuppression) = Unit
        override suspend fun stats() = MediaStats()
        override suspend fun close() {
            closeCalls.incrementAndGet()
            if (closeDelayMs > 0) Thread.sleep(closeDelayMs)
            closed++
        }
    }

    /** Records what the engine asks of the audio router; [report] is the router telling the call what it did. */
    private class FakeRouter : AudioRouter {
        val log: MutableList<String> = java.util.concurrent.CopyOnWriteArrayList()
        private var onSpeaker: ((Boolean) -> Unit)? = null
        override fun start(video: Boolean, onSpeaker: (Boolean) -> Unit) { log += "start:$video"; this.onSpeaker = onSpeaker }
        override fun setSpeaker(on: Boolean) { log += "speaker:$on" }
        override fun setVideo(on: Boolean) { log += "video:$on" }
        override fun release() { log += "release" }
        fun report(on: Boolean) = onSpeaker!!(on)
    }

    private class FakeController : CallController {
        val router = FakeRouter()
        override fun audioRouter(callId: String): AudioRouter = router
        val log: MutableList<String> = java.util.concurrent.CopyOnWriteArrayList()
        /** Stands in for `ForegroundServiceStartNotAllowedException` from the call service. */
        var serviceRefused = false
        override fun reportIncoming(call: CallInfo) { log += "incoming:${call.callId}" }
        override fun reportOutgoing(call: CallInfo) {
            if (serviceRefused) throw IllegalStateException("foreground service not allowed")
            log += "outgoing:${call.callId}"
        }
        override fun reportAnswered(callId: String, video: Boolean) {
            if (serviceRefused) throw IllegalStateException("foreground service not allowed")
            log += "answered:$callId"
        }
        override fun reportActive(callId: String) { log += "active:$callId" }
        override fun reportEnded(callId: String, reason: CallEndReason) { log += "ended:$callId:$reason" }
        override fun reportRingEnded(callId: String, reason: CallEndReason) { log += "ringended:$callId:$reason" }
        override fun reportMissed(call: CallInfo) { log += "missed:${call.callId}" }
    }

    private class Harness(
        scope: CoroutineScope,
        peer: CallPeer?,
        media: MediaSessionFactory?,
        sealer: CallSignalSealer,
        mobileLimit: CoreMode = CoreMode.DataSaver,
        beforePlace: suspend (String) -> Unit = {},
    ) {
        val signaling = FakeSignaling()
        val controller = FakeController()
        val history = mutableListOf<Pair<CallSummary, Boolean>>()
        val strangerMissed = mutableListOf<Pair<String, String>>()
        val session = FakeMedia()
        val records = java.util.concurrent.CopyOnWriteArrayList<org.example.app.calls.quality.CallQualityRecord>()
        @Volatile var nowMs = 0L
        val engine = LiveCallEngine(
            scope = scope,
            signaling = signaling,
            sealer = sealer,
            media = media ?: MediaSessionFactory { session },
            peers = CallPeers { if (it == peer?.contact?.id) peer else null },
            context = { isContact -> context(isContact, mobileLimit) },
            controller = controller,
            history = CallHistory { summary, _, outgoing -> history += summary to outgoing },
            strangers = object : MissedCallRecorder {
                override suspend fun recordMissedCall(callId: String, fromAccountId: String) {
                    strangerMissed += callId to fromAccountId
                }
            },
            clock = Clock { nowMs },
            newCallId = { "c1" },
            beforePlace = beforePlace,
            wallClock = { 1_700_000_000_000L },
            onQualityRecord = { records += it },
        )
    }

    private fun TestScope.harness(peer: CallPeer? = CallPeer(bob, isContact = true, isBlocked = false), media: MediaSessionFactory? = null, mobileLimit: CoreMode = CoreMode.DataSaver, beforePlace: suspend (String) -> Unit = {}): Harness {
        return Harness(backgroundScope, peer, media, PlainSealer(), mobileLimit, beforePlace).also { it.engine.attach(); runCurrent() }
    }

    private fun ring(video: Boolean = false) = RingOutcome.Ring("c1", "bob", "Bob", video)
    private val ringPayload = CallSignalPayload(CallSignalPayload.Kind.ring, "c1", video = false)

    @Test
    fun anOutgoingCallShowsItsScreenAtOnceAndFetchesTheIceServersOnce() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        val gate = CompletableDeferred<Unit>()
        h.signaling.iceGate = gate
        h.engine.start("bob", video = false)
        runCurrent()
        val shown = h.engine.state.value
        assertNotNull(shown, "the calling screen is up while the server is still being asked")
        assertEquals("bob", shown.contactId)
        assertEquals(emptyList(), h.controller.log, "nothing is placed before the answer")
        gate.complete(Unit)
        runCurrent()
        assertTrue(h.controller.log.any { it.startsWith("outgoing:") })
        assertEquals(1, h.signaling.iceFetches.get(), "the pre-flight result is the one the media session is configured with")
    }

    @Test
    fun aSecondTapWhileTheServerIsBeingAskedStartsNoSecondCall() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        val gate = CompletableDeferred<Unit>()
        h.signaling.iceGate = gate
        h.engine.start("bob", video = false)
        h.engine.start("bob", video = false)
        runCurrent()
        gate.complete(Unit)
        runCurrent()
        assertEquals(1, h.controller.log.count { it.startsWith("outgoing:") }, "one call, however many taps")
        assertEquals(1, h.signaling.frames.count { it == CallFrame.INVITE }, "one invite")
    }

    @Test
    fun theServerCheckBeforeACallWaitsOneSecondAtMostThenTheCallGoesOnAsBefore() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.signaling.iceGate = CompletableDeferred() // the server never answers
        h.engine.start("bob", video = false)
        runCurrent()
        assertEquals(emptyList(), h.controller.log)
        advanceTimeBy(900)
        assertEquals(emptyList(), h.controller.log, "still asking")
        advanceTimeBy(200)
        runCurrent()
        assertTrue(h.controller.log.any { it.startsWith("outgoing:") }, "the call went on")
    }

    @Test
    fun theRingGoesOutWhileTheMediaSetupIsStillWaitingForTheServersAndTheCallerGathersEarly() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.signaling.iceGate = CompletableDeferred() // never answers: the pre-flight gives way after a second, then configure waits too
        h.engine.start("bob", video = true)
        advanceTimeBy(1_100)
        runCurrent()
        assertEquals(listOf(CallFrame.INVITE), h.signaling.frames, "the ring did not wait for the media setup")
        assertEquals(false, h.session.configured)
    }

    @Test
    fun aVideoCallStartsTheCameraBeforeThePeerConnectionIsBuilt() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.engine.start("bob", video = true)
        runCurrent()
        assertEquals(true, h.session.videoBeforeConfigure)
    }

    @Test
    fun aTurnFetchThatFailsDoesNotEndTheCallItGoesOnWithoutServers() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.signaling.iceError = java.io.IOException("down")
        h.engine.start("bob", video = false)
        runCurrent()
        assertTrue(h.session.configured)
        assertEquals(emptyList(), h.session.lastIce)
        assertEquals(CallPhase.Ringing, h.engine.state.value?.phase)
        assertEquals(listOf(CallFrame.INVITE), h.signaling.frames)
    }

    @Test
    fun aRelayOnlyCallWithNoTurnServerFailsBeforeTheRing() = runTest(UnconfinedTestDispatcher()) {
        val h = harness(CallPeer(bob, isContact = false, isBlocked = false))
        h.signaling.iceError = java.io.IOException("down")
        h.engine.start("bob", video = false)
        runCurrent()
        assertEquals(emptyList(), h.signaling.frames.filter { it == CallFrame.INVITE }, "nobody was rung")
        assertEquals(CallPhase.Ended(CallEndReason.Failed), h.engine.state.value?.phase)
    }

    @Test
    fun aHangupDuringTheDeviceReconcileDoesNotRingTheCalleeButTheCallStartsAtOnce() = runTest(UnconfinedTestDispatcher()) {
        val gate = CompletableDeferred<Unit>()
        val h = harness(beforePlace = { gate.await() })
        h.engine.start("bob", video = false)
        runCurrent()
        assertTrue(h.session.configured, "the media setup did not wait for the reconcile")
        assertEquals(emptyList(), h.signaling.frames, "the invite is waiting for it")
        h.engine.hangUp()
        runCurrent()
        gate.complete(Unit)
        runCurrent()
        advanceTimeBy(2_000)
        runCurrent()
        assertTrue(CallFrame.INVITE !in h.signaling.frames, "hung up before the ring: the callee is not rung")
    }

    @Test
    fun theMediaSessionKnowsItIsTheCaller() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.engine.start("bob", video = false)
        runCurrent()
        assertEquals(true, h.session.lastCaller)
    }

    @Test
    fun aCallThatFailsToStartLeavesNoIceServersForTheNextCall() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.controller.serviceRefused = true
        h.engine.start("bob", video = false)
        runCurrent()
        assertEquals(CallPhase.Ended(CallEndReason.Failed), h.engine.state.value?.phase)
        h.controller.serviceRefused = false
        h.engine.ring(ring())
        runCurrent()
        h.engine.answer(video = false)
        runCurrent()
        assertEquals(listOf("turn:fetch2"), h.session.lastIce.flatMap { it.urls }, "fetched fresh for this call, not the earlier call's")
    }

    @Test
    fun startingACallWhileSuspendedShowsTheSuspendedSentenceAtOnceAndPlacesNothing() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.signaling.iceError = org.example.app.contracts.ServerException(0, "network", null, null, suspended = true)
        h.engine.start("bob", video = false)
        runCurrent()
        assertEquals(CallPhase.Ended(CallEndReason.AccountSuspended), h.engine.state.value?.phase)
        assertEquals(emptyList(), h.history)
        assertEquals(emptyList(), h.controller.log)
        assertEquals(emptyList(), h.signaling.frames)
    }

    @Test
    fun aServerWithCallsOffEndsTheCallBeforeAnythingIsPlacedAndWritesNoCallLine() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.signaling.iceError = org.example.app.contracts.ServerException(403, "calls_disabled", null, null)
        h.engine.start("bob", video = false)
        runCurrent()
        assertEquals(CallPhase.Ended(CallEndReason.Unavailable), h.engine.state.value?.phase)
        assertEquals(emptyList(), h.history)
        assertEquals(emptyList(), h.controller.log)
        assertEquals(emptyList(), h.signaling.frames)
        // Another failure of the fetch is not that: the call goes on to the ordinary path.
        val g = harness()
        g.signaling.iceError = org.example.app.contracts.ServerException(0, "network", null, null)
        g.engine.start("bob", video = false)
        runCurrent()
        assertTrue(g.controller.log.any { it.startsWith("outgoing:") })
    }

    @Test
    fun recordsHistoryOnce() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.engine.start("bob", video = false)
        runCurrent()
        h.engine.hangUp()
        h.engine.hangUp()
        h.signaling.events.emit(CallServerEvent.Ended("c1", "hangup"))
        runCurrent()
        assertEquals(1, h.history.size)
        assertEquals(1, h.controller.log.count { it.startsWith("ended:c1") })
        assertEquals(1, h.session.closed)

        // A call already written as missed (push, then call.status) is not written again when its socket ring comes late.
        val g = harness()
        g.signaling.status = { CallStatus.Ended("missed") }
        g.engine.ring(ring())
        g.engine.ring(ring())
        runCurrent()
        g.signaling.events.emit(CallServerEvent.Ring("c1", "bob", "d1", false, PlainSealer().from("bob", "d1", ringPayload)))
        runCurrent()
        assertEquals(listOf<Pair<CallSummary, Boolean>>(CallSummary.MissedAudio to false), g.history)
        assertEquals(listOf("missed:c1"), g.controller.log)

        // A call that rang and ended here as missed is not written again when its late push says "missed".
        val m = harness()
        m.engine.ring(ring())
        runCurrent()
        m.signaling.events.emit(CallServerEvent.Ended("c1", "missed"))
        runCurrent()
        m.signaling.status = { CallStatus.Ended("missed") }
        m.engine.ring(ring())
        runCurrent()
        assertEquals(listOf<Pair<CallSummary, Boolean>>(CallSummary.MissedAudio to false), m.history)
        assertEquals(0, m.controller.log.count { it.startsWith("missed:") })
    }

    @Test
    fun statusTimeoutStillRings() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.signaling.status = { kotlinx.coroutines.awaitCancellation() }
        h.engine.ring(ring())
        advanceTimeBy(LiveCallEngine.STATUS_TIMEOUT_MS - 100)
        assertTrue(h.controller.log.isEmpty())
        advanceTimeBy(200)
        runCurrent()
        assertEquals(listOf("incoming:c1"), h.controller.log)
    }

    @Test
    fun shutdownEndsTheCallOnThePhone() = runTest(UnconfinedTestDispatcher()) {
        // Ringing: ended here only (no decline for the account's other devices).
        val h = harness()
        h.engine.ring(ring())
        runCurrent()
        h.engine.shutdown()
        assertEquals("ended:c1:Failed", h.controller.log.last())
        assertTrue(CallFrame.DECLINE !in h.signaling.frames)
        assertEquals(1, h.session.closed)
        // In a call: hung up, and the peer is told.
        val g = harness()
        g.engine.ring(ring())
        runCurrent()
        g.engine.answer(video = false)
        runCurrent()
        g.engine.shutdown()
        assertEquals("ended:c1:HungUp", g.controller.log.last())
        assertEquals(CallFrame.HANGUP, g.signaling.frames.last())
        assertEquals(1, g.session.closed)
        // No call: nothing to do.
        val n = harness()
        n.engine.shutdown()
        assertTrue(n.controller.log.isEmpty())
    }

    @Test
    fun hangupGoesAheadOfASignalThatIsStuckOnTheSocket() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.engine.ring(ring())
        runCurrent()
        h.engine.answer(video = false)
        runCurrent()
        h.signaling.signalGate = CompletableDeferred()
        h.engine.setMuted(true)
        h.engine.hangUp()
        runCurrent()
        assertEquals(CallFrame.HANGUP, h.signaling.frames.last(), "the hang-up did not wait for the signal")
        assertEquals("ended:c1:HungUp", h.controller.log.last())
        h.signaling.signalGate?.complete(Unit)
    }

    @Test
    fun hangupIsSentAgainWhenTheSocketIsBackAndTheEndIsReportedAfterIt() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.engine.ring(ring())
        runCurrent()
        h.engine.answer(video = false)
        runCurrent()
        h.signaling.hangupFailures = 1
        h.engine.hangUp()
        runCurrent()
        assertEquals(1, h.signaling.hangupTries)
        assertTrue(h.engine.hangupPending.value, "the process is kept up while the hang-up is on its way")
        assertEquals(CallPhase.Ended(CallEndReason.HungUp), h.engine.state.value?.phase, "the screen ends at once")
        assertEquals("answered:c1", h.controller.log.last(), "the phone's call and its service stay until the hang-up went")
        h.signaling.connectedFlow.value = true
        advanceTimeBy(HangupDelivery.PAUSE_MS + 1)
        runCurrent()
        assertEquals(2, h.signaling.hangupTries)
        assertEquals(CallFrame.HANGUP, h.signaling.frames.last())
        assertEquals("ended:c1:HungUp", h.controller.log.last())
        assertTrue(!h.engine.hangupPending.value)
    }

    @Test
    fun hangupIsGivenUpAfterTenSecondsAndTheEndIsReported() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.engine.ring(ring())
        runCurrent()
        h.engine.answer(video = false)
        runCurrent()
        h.signaling.hangupFailures = 1000
        h.engine.hangUp()
        runCurrent()
        advanceTimeBy(HangupDelivery.BUDGET_MS + 100)
        runCurrent()
        assertEquals("ended:c1:HungUp", h.controller.log.last())
        assertTrue(!h.engine.hangupPending.value)
    }

    @Test
    fun logsTheEndOnceAndTheHangupWithoutIdsOrPeers() = runTest(UnconfinedTestDispatcher()) {
        val lines = java.util.concurrent.CopyOnWriteArrayList<String>()
        val before = org.example.app.core.log.AppLog.sink
        org.example.app.core.log.AppLog.sink = org.example.app.core.log.LogSink { _, _, line -> lines += line }
        try {
            val h = harness()
            h.engine.ring(ring())
            runCurrent()
            h.engine.answer(video = false)
            runCurrent()
            h.signaling.hangupFailures = 1
            h.engine.hangUp()
            runCurrent()
            h.signaling.connectedFlow.value = true
            advanceTimeBy(HangupDelivery.PAUSE_MS + 1)
            runCurrent()
        } finally {
            org.example.app.core.log.AppLog.sink = before
        }
        assertEquals(listOf("calls.end ok reason=HungUp by=local"), lines.filter { it.startsWith("calls.end") })
        assertEquals(listOf("calls.hangup retry attempt=1 err=ServerException"), lines.filter { it.startsWith("calls.hangup retry") })
        assertTrue(lines.any { Regex("calls\\.hangup ok ms=\\d+ attempt=2").matches(it) }, lines.toString())
        assertTrue(lines.none { it.contains("c1") || it.contains("bob") })
    }

    @Test
    fun twoOverlappingCallsEachReportTheirOwnEndWhenTheirOwnHangupSettles() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.engine.ring(ring())
        runCurrent()
        h.engine.answer(video = false)
        runCurrent()
        h.signaling.hangupFailures = 1000
        h.engine.hangUp()
        runCurrent()
        // Call B rings and is hung up while A's hang-up is still being tried.
        h.engine.ring(RingOutcome.Ring("c2", "bob", "Bob", false))
        runCurrent()
        h.engine.answer(video = false)
        runCurrent()
        h.engine.hangUp()
        runCurrent()
        assertTrue(h.engine.hangupPending.value)
        advanceTimeBy(HangupDelivery.BUDGET_MS + 100)
        runCurrent()
        assertTrue("ended:c1:HungUp" in h.controller.log, h.controller.log.toString())
        assertTrue("ended:c2:HungUp" in h.controller.log, h.controller.log.toString())
        assertTrue(!h.engine.hangupPending.value)
    }

    @Test
    fun declineIsTriedAgainLikeAHangup() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.engine.ring(ring())
        runCurrent()
        h.signaling.declineFailures = 1
        h.engine.decline()
        runCurrent()
        assertTrue(h.engine.hangupPending.value)
        h.signaling.connectedFlow.value = true
        advanceTimeBy(HangupDelivery.PAUSE_MS + 1)
        runCurrent()
        assertEquals(CallFrame.DECLINE, h.signaling.frames.last())
        assertTrue(!h.engine.hangupPending.value)
        assertEquals("ended:c1:Declined", h.controller.log.last())
    }

    @Test
    fun declineEndsTheRingingAtOnceEvenWhenTheDeclineCannotBeSent() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.engine.ring(ring())
        runCurrent()
        h.signaling.declineFailures = 1000
        h.engine.decline()
        runCurrent()
        assertTrue(h.engine.hangupPending.value, "the socket is kept for the retry")
        assertEquals("ringended:c1:Declined", h.controller.log.last(), "ringtone, notification and Telecom end now")
        advanceTimeBy(HangupDelivery.BUDGET_MS + 100)
        runCurrent()
        assertEquals("ended:c1:Declined", h.controller.log.last(), "the rest is released when the decline settles")
        assertTrue(!h.engine.hangupPending.value)
    }

    @Test
    fun shutdownEndsThePhonesCallWhenTheServerHangs() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.engine.ring(ring())
        runCurrent()
        h.engine.answer(video = false)
        runCurrent()
        h.signaling.hangupBlocks = true
        val job = launch { h.engine.shutdown() }
        advanceTimeBy(LiveCallEngine.SHUTDOWN_MS + 100)
        runCurrent()
        assertTrue(job.isCompleted)
        assertEquals("ended:c1:HungUp", h.controller.log.last())
    }

    @Test
    fun timeoutAndQueueCloseTheMediaOnceWhenTheyRace() = kotlinx.coroutines.runBlocking {
        // Real threads: the hang-up goes out just before the timeout, so the queue's closeMedia (slow close) and the
        // timeout branch's closeMedia run at the same time. The media closes once and the jobs are cancelled once.
        val scope = CoroutineScope(kotlinx.coroutines.SupervisorJob() + kotlinx.coroutines.Dispatchers.Default)
        try {
            val h = Harness(scope, CallPeer(bob, isContact = true, isBlocked = false), null, PlainSealer())
            h.engine.attach()
            suspend fun waitFor(cond: () -> Boolean) {
                val end = System.currentTimeMillis() + 5_000
                while (!cond() && System.currentTimeMillis() < end) kotlinx.coroutines.delay(10)
                assertTrue(cond())
            }
            h.engine.ring(ring())
            waitFor { h.controller.log.any { it.startsWith("incoming:") } }
            h.engine.answer(video = false)
            waitFor { h.session.configured }
            val release = CompletableDeferred<Unit>()
            h.signaling.hangupGate = release
            h.session.closeDelayMs = 200
            val shutdown = launch(kotlinx.coroutines.Dispatchers.Default) { h.engine.shutdown() }
            kotlinx.coroutines.delay(LiveCallEngine.SHUTDOWN_MS - 50)
            release.complete(Unit)
            shutdown.join()
            kotlinx.coroutines.delay(500)
            assertEquals(1, h.session.closeCalls.get())
        } finally {
            scope.cancel()
        }
    }

    @Test
    fun shutdownClosesTheMediaWhenTheServerHangs() = runTest(UnconfinedTestDispatcher()) {
        // The peer connection and the microphone must not stay open behind a hang-up that never goes out.
        val h = harness()
        h.engine.ring(ring())
        runCurrent()
        h.engine.answer(video = false)
        runCurrent()
        h.signaling.hangupBlocks = true
        val job = launch { h.engine.shutdown() }
        advanceTimeBy(LiveCallEngine.SHUTDOWN_MS + 100)
        runCurrent()
        assertTrue(job.isCompleted)
        assertEquals(1, h.session.closed)
    }

    @Test
    fun endedCallDoesNotRing() = runTest(UnconfinedTestDispatcher()) {
        // Only `missed` is a missed call (as on iPhone): `hangup` cannot tell whether another device answered first.
        val h = harness()
        h.signaling.status = { CallStatus.Ended("missed") }
        h.engine.ring(ring())
        runCurrent()
        assertEquals(listOf("missed:c1"), h.controller.log)
        assertNull(h.engine.state.value)
        assertEquals(listOf<Pair<CallSummary, Boolean>>(CallSummary.MissedAudio to false), h.history)

        val g = harness()
        g.signaling.status = { CallStatus.Ended("hangup") }
        g.engine.ring(ring())
        runCurrent()
        assertTrue(g.controller.log.isEmpty())
        assertTrue(g.history.isEmpty())
        assertNull(g.engine.state.value)
    }

    @Test
    fun forgottenCallStillRings() = runTest(UnconfinedTestDispatcher()) {
        // The server no longer knows the call: unknown, so it rings and the ring deadline ends it (as on iPhone).
        val h = harness()
        h.signaling.status = { CallStatus.Unknown }
        h.engine.ring(ring())
        runCurrent()
        assertEquals(listOf("incoming:c1"), h.controller.log)
    }

    @Test
    fun pushRingRacingSocketRingRingsOnce() = runTest(UnconfinedTestDispatcher()) {
        val sealer = PlainSealer()
        val socket = CallServerEvent.Ring("c1", "bob", "d1", false, sealer.from("bob", "d1", ringPayload))
        // The socket ring lands while the push ring waits for call.status.
        val h = harness()
        val answer = CompletableDeferred<CallStatus>()
        h.signaling.status = { answer.await() }
        h.engine.ring(ring())
        runCurrent()
        h.signaling.events.emit(socket)
        runCurrent()
        answer.complete(CallStatus.Ringing)
        runCurrent()
        assertEquals(listOf("incoming:c1"), h.controller.log)
        // The push ring wins: the socket ring for the same call does nothing more.
        val g = harness()
        g.engine.ring(ring())
        runCurrent()
        g.signaling.events.emit(socket)
        runCurrent()
        assertEquals(listOf("incoming:c1"), g.controller.log)
    }

    @Test
    fun serviceRefusalFailsTheCallCleanly() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.engine.ring(ring())
        runCurrent()
        h.controller.serviceRefused = true
        h.engine.answer(video = false)
        runCurrent()
        assertEquals(CallPhase.Ended(CallEndReason.Failed), h.engine.state.value?.phase)
        assertEquals("ended:c1:Failed", h.controller.log.last())
        assertEquals(1, h.session.closed)

        val g = harness()
        g.controller.serviceRefused = true
        g.engine.start("bob", video = false)
        runCurrent()
        assertEquals(CallPhase.Ended(CallEndReason.Failed), g.engine.state.value?.phase)
        assertTrue(CallFrame.INVITE !in g.signaling.frames)
    }

    @Test
    fun strangerSocketRingIsAQuietMissedCall() = runTest(UnconfinedTestDispatcher()) {
        val sealer = PlainSealer()
        val h = harness(CallPeer(bob, isContact = false, isBlocked = false))
        h.signaling.events.emit(CallServerEvent.Ring("c1", "bob", "d1", false, sealer.from("bob", "d1", ringPayload)))
        // A forged one (sealed by someone else) records nothing.
        h.signaling.events.emit(CallServerEvent.Ring("c2", "bob", "d1", false, sealer.from("eve", "d1", ringPayload.copy(callID = "c2"))))
        runCurrent()
        assertEquals(listOf("c1" to "bob"), h.strangerMissed)
        assertTrue(h.controller.log.isEmpty())
        // Unknown accounts are strangers too; a blocked one gets nothing.
        val g = harness(null)
        g.signaling.events.emit(CallServerEvent.Ring("c1", "bob", "d1", false, sealer.from("bob", "d1", ringPayload)))
        val b = harness(CallPeer(bob, isContact = true, isBlocked = true))
        b.signaling.events.emit(CallServerEvent.Ring("c1", "bob", "d1", false, sealer.from("bob", "d1", ringPayload)))
        runCurrent()
        assertEquals(listOf("c1" to "bob"), g.strangerMissed)
        assertTrue(b.strangerMissed.isEmpty())
    }

    @Test
    fun answeredOrDeclinedCallDoesNotRing() = runTest(UnconfinedTestDispatcher()) {
        for (status in listOf(CallStatus.Answered, CallStatus.Ended("answered_elsewhere"), CallStatus.Ended("declined"))) {
            val h = harness()
            h.signaling.status = { status }
            h.engine.ring(ring())
            runCurrent()
            assertTrue(h.controller.log.isEmpty(), "$status")
            assertTrue(h.history.isEmpty(), "$status")
        }
    }

    @Test
    fun ringingCallRings() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.engine.ring(ring())
        runCurrent()
        assertEquals(listOf("incoming:c1"), h.controller.log)
        assertEquals(CallPhase.Incoming, h.engine.state.value?.phase)
        h.engine.answer(video = false)
        runCurrent()
        assertEquals("answered:c1", h.controller.log.last())
        assertTrue(CallFrame.ANSWER in h.signaling.frames)
    }

    @Test
    fun aShownRingTellsTheCallerOnceFromTheSocketPath() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        val e = CallServerEvent.Ring("c1", "bob", "d1", false, PlainSealer().from("bob", "d1", ringPayload))
        h.signaling.events.emit(e)
        runCurrent()
        h.signaling.events.emit(e) // a duplicate ring is not shown again
        runCurrent()
        assertEquals(listOf("c1"), h.signaling.ringingSent)
    }

    @Test
    fun aPushRingTellsTheCallerOnceTheSocketIsUp() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.signaling.connectedFlow.value = false
        h.engine.ring(ring())
        runCurrent()
        assertEquals(listOf("incoming:c1"), h.controller.log)
        assertTrue(h.signaling.ringingSent.isEmpty())
        h.signaling.connectedFlow.value = true
        runCurrent()
        assertEquals(listOf("c1"), h.signaling.ringingSent)
    }

    @Test
    fun declineWhileTheRingingSendWaitsForTheSocketSendsNothing() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.signaling.connectedFlow.value = false
        h.engine.ring(ring())
        runCurrent()
        h.engine.decline()
        runCurrent()
        h.signaling.connectedFlow.value = true
        runCurrent()
        assertTrue(h.signaling.ringingSent.isEmpty())
    }

    @Test
    fun anIgnoredRingIsNeverAnnounced() = runTest(UnconfinedTestDispatcher()) {
        val sealer = PlainSealer()
        val s = harness(CallPeer(bob, isContact = false, isBlocked = false))
        s.signaling.events.emit(CallServerEvent.Ring("c1", "bob", "d1", false, sealer.from("bob", "d1", ringPayload)))
        val b = harness(CallPeer(bob, isContact = true, isBlocked = true))
        b.signaling.events.emit(CallServerEvent.Ring("c1", "bob", "d1", false, sealer.from("bob", "d1", ringPayload)))
        val busy = harness()
        busy.engine.start("bob", video = false)
        runCurrent()
        busy.signaling.events.emit(CallServerEvent.Ring("c9", "bob", "d1", false, sealer.from("bob", "d1", ringPayload.copy(callID = "c9"))))
        runCurrent()
        assertTrue(s.signaling.ringingSent.isEmpty() && b.signaling.ringingSent.isEmpty() && busy.signaling.ringingSent.isEmpty())
    }

    @Test
    fun aRefusedRingingFrameChangesNothingAndIsNotRetried() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.signaling.ringingError = org.example.app.contracts.ServerException(0, "bad_request", null, null)
        h.engine.ring(ring())
        runCurrent()
        assertEquals(CallPhase.Incoming, h.engine.state.value?.phase)
        h.signaling.ringingError = null
        runCurrent()
        assertTrue(h.signaling.ringingSent.isEmpty())
        h.engine.answer(video = false)
        runCurrent()
        assertTrue(CallFrame.ANSWER in h.signaling.frames)
    }

    @Test
    fun aRingingNoticeReachesTheCallersState() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.engine.start("bob", video = false)
        runCurrent()
        assertEquals(false, h.engine.state.value?.calleeRinging)
        val id = h.controller.log.first { it.startsWith("outgoing:") }.substringAfter(":")
        h.signaling.events.emit(CallServerEvent.Ringing(id))
        runCurrent()
        assertEquals(true, h.engine.state.value?.calleeRinging)
    }

    @Test
    fun statusFailureStillRings() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.signaling.status = { throw IllegalStateException("offline") }
        h.engine.ring(ring())
        runCurrent()
        assertEquals(listOf("incoming:c1"), h.controller.log)
    }

    @Test
    fun strangerSocketRingDoesNotRing() = runTest(UnconfinedTestDispatcher()) {
        val sealer = PlainSealer()
        for (peer in listOf(CallPeer(bob, isContact = false, isBlocked = false), CallPeer(bob, isContact = true, isBlocked = true), null)) {
            val h = harness(peer)
            val p = CallSignalPayload(CallSignalPayload.Kind.ring, "c1", video = false)
            h.signaling.events.emit(CallServerEvent.Ring("c1", "bob", "d1", false, sealer.from("bob", "d1", p)))
            runCurrent()
            assertTrue(h.controller.log.isEmpty())
        }
    }

    @Test
    fun socketRingChecksSenderAndDevice() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        val sealer = PlainSealer()
        val p = CallSignalPayload(CallSignalPayload.Kind.ring, "c1", video = false)
        // Sealed by someone else, by another of Bob's devices, or for another call: dropped.
        h.signaling.events.emit(CallServerEvent.Ring("c1", "bob", "d1", false, sealer.from("eve", "d1", p)))
        h.signaling.events.emit(CallServerEvent.Ring("c1", "bob", "d1", false, sealer.from("bob", "d9", p)))
        h.signaling.events.emit(CallServerEvent.Ring("c2", "bob", "d1", false, sealer.from("bob", "d1", p)))
        runCurrent()
        assertTrue(h.controller.log.isEmpty())
        h.signaling.events.emit(CallServerEvent.Ring("c1", "bob", "d1", false, sealer.from("bob", "d1", p)))
        runCurrent()
        assertEquals(listOf("incoming:c1"), h.controller.log)
    }

    /** An outgoing call to Bob that is negotiated and connected, so an ICE restart can happen. */
    private suspend fun TestScope.activeCall(mobileLimit: CoreMode = CoreMode.High): Harness {
        val h = harness(mobileLimit = mobileLimit)
        h.engine.start("bob", video = false)
        runCurrent()
        val sealer = PlainSealer()
        // The callee's offer travels with `call.answered`.
        val offer = CallSignalPayload(CallSignalPayload.Kind.offer, "c1", sdp = SDP, dtlsFingerprint = "sha-256 AA:BB")
        h.signaling.events.emit(CallServerEvent.Answered("c1", "d1", sealer.from("bob", "d1", offer)))
        runCurrent()
        h.session.events.emit(MediaEvent.IceStateChanged(IceState.Connected))
        runCurrent()
        h.nowMs = 10_000 // the connection set-up is over: nothing is outstanding
        return h
    }

    private fun Harness.restarts() = session.offers.count { it }

    @Test
    fun aBurstOfTheSameNetworkDoesNotRestartButARealChangeRestartsExactlyOnce() = runTest(UnconfinedTestDispatcher()) {
        val h = activeCall()
        assertEquals(0, h.restarts())
        // The call began on Wi-Fi (the context): twenty Wi-Fi reports are not a change.
        repeat(20) { h.engine.setNetwork(NetworkType.Wifi) }
        runCurrent()
        assertEquals(0, h.restarts())
        // A real change restarts once, however often it is repeated.
        repeat(20) { h.engine.setNetwork(NetworkType.Mobile) }
        runCurrent()
        assertEquals(1, h.restarts())
    }

    @Test
    fun offlineDoesNotRestartAndTheNetworkThatReturnsDoes() = runTest(UnconfinedTestDispatcher()) {
        val h = activeCall()
        h.engine.setNetwork(NetworkType.Wifi)
        h.engine.setNetwork(NetworkType.Offline)
        runCurrent()
        assertEquals(0, h.restarts())
        h.engine.setNetwork(NetworkType.Mobile)
        runCurrent()
        assertEquals(1, h.restarts())
    }

    @Test
    fun wifiToMobileWithDataSaverRestartsAtOnceInTheNewProfile() = runTest(UnconfinedTestDispatcher()) {
        val h = activeCall(mobileLimit = CoreMode.DataSaver)
        h.engine.setNetwork(NetworkType.Mobile)
        runCurrent()
        // One offer, at once (the clock has not moved), and it is the restart, in the Data saver profile.
        assertEquals(listOf(true), h.session.offers)
        assertEquals(AudioProfile.forMode(DataMode.DataSaver), h.session.offerProfiles.single())
    }

    @Test
    fun wifiOfflineMobileWithDataSaverSendsNothingOfflineAndOneRestartOnMobile() = runTest(UnconfinedTestDispatcher()) {
        val h = activeCall(mobileLimit = CoreMode.DataSaver)
        h.engine.setNetwork(NetworkType.Offline)
        runCurrent()
        assertTrue(h.session.offers.isEmpty())
        h.engine.setNetwork(NetworkType.Mobile)
        runCurrent()
        assertEquals(listOf(true), h.session.offers)
        assertEquals(AudioProfile.forMode(DataMode.DataSaver), h.session.offerProfiles.single())
    }

    @Test
    fun aModeChangeWithoutAPathChangeStillRenegotiates() = runTest(UnconfinedTestDispatcher()) {
        val h = activeCall()
        h.engine.setMode(ModePreference.Fixed(CoreMode.DataSaver))
        runCurrent()
        assertEquals(listOf(false), h.session.offers) // a plain offer, no ICE restart
    }

    @Test
    fun aCallStartsOnTheCurrentNetworkNotTheLastCallsOne() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.engine.start("bob", video = false)
        runCurrent()
        h.engine.setNetwork(NetworkType.Mobile)
        runCurrent()
        assertEquals(NetworkType.Mobile, h.engine.state.value?.network)
        h.engine.hangUp()
        runCurrent()
        h.engine.reset()
        runCurrent()
        // The next call: the device is on Wi-Fi (the context), whatever the last call ended on.
        h.engine.start("bob", video = false)
        runCurrent()
        assertEquals(NetworkType.Wifi, h.engine.state.value?.network)
    }

    @Test
    fun mediaFailureEndsTheCall() = runTest(UnconfinedTestDispatcher()) {
        val h = harness(media = MediaSessionFactory { throw UnsupportedOperationException() })
        h.engine.start("bob", video = false)
        runCurrent()
        assertEquals(CallPhase.Ended(CallEndReason.Failed), h.engine.state.value?.phase)
        assertEquals(CallFrame.HANGUP, h.signaling.frames.last())
        h.engine.reset()
        assertNull(h.engine.state.value)
    }

    private companion object {
        const val SDP = "v=0\r\na=fingerprint:sha-256 AA:BB\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n"

        val server = ServerPolicy(
            defaultPreference = ModePreference.Auto, maximum = CoreMode.High,
            defaultIPHiding = IPHiding.NonContacts, requiresInvite = true, host = "h",
        )

        fun context(isContact: Boolean, mobileLimit: CoreMode = CoreMode.DataSaver) =
            CallContext(server, UserSettings(call = CallSettings(mobileDataLimit = mobileLimit), ipHiding = IPHiding.NonContacts), NetworkType.Wifi, isContact)
    }

    @Test
    fun anOutgoingCallStartsTheAudioRouteAtOnceAndReleasesItWhenItEnds() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.engine.start("bob", video = false)
        runCurrent()
        assertEquals(listOf("start:false"), h.controller.router.log)
        h.engine.hangUp()
        runCurrent()
        assertEquals(listOf("start:false", "release"), h.controller.router.log)
        // The server ending the call afterwards releases nothing twice.
        h.signaling.events.emit(CallServerEvent.Ended("c1", "hangup"))
        runCurrent()
        assertEquals(1, h.controller.router.log.count { it == "release" })
    }

    @Test
    fun aVideoCallRoutesWithVideoOn() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.engine.start("bob", video = true)
        runCurrent()
        assertEquals("start:true", h.controller.router.log.first())
    }

    @Test
    fun theSpeakerButtonAsksTheRouterAndTheRoutersReportIsWhatTheScreenShows() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.engine.start("bob", video = false)
        runCurrent()
        h.engine.setSpeaker(true)
        runCurrent()
        assertTrue("speaker:true" in h.controller.router.log)
        assertEquals(false, h.engine.state.value?.isSpeakerOn, "the tap alone changes nothing on the screen")
        h.controller.router.report(true)
        runCurrent()
        assertEquals(true, h.engine.state.value?.isSpeakerOn)
        // A headset connected: the router moves the sound and says so.
        h.controller.router.report(false)
        runCurrent()
        assertEquals(false, h.engine.state.value?.isSpeakerOn)
    }

    @Test
    fun anIncomingCallStartsItsAudioRouteWhenAnsweredNotWhileRinging() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.engine.ring(ring())
        runCurrent()
        assertEquals(emptyList(), h.controller.router.log)
        h.engine.answer(video = false)
        runCurrent()
        assertEquals(listOf("start:false"), h.controller.router.log)
        h.engine.hangUp()
        runCurrent()
        assertEquals("release", h.controller.router.log.last())
    }

    @Test
    fun aDeclinedOrFailedRingNeverStartsTheRouteAndShutdownReleasesIt() = runTest(UnconfinedTestDispatcher()) {
        val d = harness()
        d.engine.ring(ring())
        runCurrent()
        d.engine.decline()
        runCurrent()
        assertEquals(emptyList(), d.controller.router.log)
        val h = harness()
        h.engine.ring(ring())
        runCurrent()
        h.engine.answer(video = false)
        runCurrent()
        h.engine.shutdown()
        assertEquals("release", h.controller.router.log.last())
        assertEquals(1, h.controller.router.log.count { it == "release" })
    }

    @Test
    fun aCallCancelledWhileRingingMakesOneCallerRecord() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.engine.start("bob", video = true)
        runCurrent()
        h.engine.hangUp()
        runCurrent()
        val r = h.records.single()
        assertEquals(org.example.app.calls.quality.CallRole.Caller, r.role)
        assertEquals(org.example.app.calls.quality.CallOutcome.Cancelled, r.outcome)
        assertEquals(org.example.app.calls.quality.CallEndWhy.Hangup, r.endReason)
        assertTrue(r.video)
        assertNull(r.setupMs)
        assertEquals(0, r.durationS)
    }

    @Test
    fun aDeclinedRingMakesOneCalleeRecord() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.engine.ring(ring())
        runCurrent()
        h.engine.decline()
        runCurrent()
        val r = h.records.single()
        assertEquals(org.example.app.calls.quality.CallRole.Callee, r.role)
        assertEquals(org.example.app.calls.quality.CallOutcome.Declined, r.outcome)
    }

    @Test
    fun aDeclineWithADeadSocketStillMakesExactlyOneRecord() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.engine.ring(ring())
        runCurrent()
        h.signaling.declineFailures = 1000
        h.engine.decline()
        runCurrent()
        assertEquals(1, h.records.size, "at the ring's end, before the decline settles")
        advanceTimeBy(HangupDelivery.BUDGET_MS + 100)
        runCurrent()
        assertEquals("ended:c1:Declined", h.controller.log.last())
        assertEquals(listOf(org.example.app.calls.quality.CallOutcome.Declined), h.records.map { it.outcome })
    }

    @Test
    fun aCallThatConnectsAndEndsMakesOneRecordWithSetupAndDuration() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.engine.ring(ring())
        runCurrent()
        h.nowMs = 1_000
        h.engine.answer(video = false)
        runCurrent()
        h.nowMs = 3_000
        h.session.events.emit(MediaEvent.IceStateChanged(IceState.Connected))
        runCurrent()
        h.nowMs = 13_000
        h.engine.hangUp()
        runCurrent()
        val r = h.records.single()
        assertEquals(org.example.app.calls.quality.CallOutcome.Connected, r.outcome)
        assertEquals(2_000, r.setupMs)
        assertEquals(10, r.durationS)
    }

    @Test
    fun aMissedCallThatNeverRangStillMakesARecord() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.signaling.status = { CallStatus.Ended("missed") }
        h.engine.ring(ring())
        runCurrent()
        val r = h.records.single()
        assertEquals(org.example.app.calls.quality.CallOutcome.Missed, r.outcome)
        assertEquals(org.example.app.calls.quality.CallRole.Callee, r.role)
    }

    @Test
    fun aRingDuringACallIsABusyRecordOnce() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.engine.start("bob", video = false)
        runCurrent()
        h.engine.ring(RingOutcome.Ring("c2", "bob", "Bob", false))
        runCurrent()
        h.engine.ring(RingOutcome.Ring("c2", "bob", "Bob", false))
        runCurrent()
        assertEquals(listOf(org.example.app.calls.quality.CallOutcome.Busy), h.records.map { it.outcome })
    }

    @Test
    fun aCallThatNeverStartedMakesNoRecord() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.signaling.iceError = org.example.app.contracts.ServerException(403, "calls_disabled", null, null)
        h.engine.start("bob", video = false)
        runCurrent()
        assertTrue(h.records.isEmpty())
    }

    private suspend fun TestScope.reconnectRestart(h: Harness, afterMs: Long) {
        h.nowMs += afterMs
        advanceTimeBy(LiveCallEngine.TICK_MS + 1)
        runCurrent()
    }

    @Test
    fun theRelayOnlySwitchReachesTheMediaSessionBeforeTheThirdRestartOffer() = runTest(UnconfinedTestDispatcher()) {
        val h = activeCall()
        h.session.events.emit(MediaEvent.IceStateChanged(IceState.Disconnected))
        runCurrent()
        reconnectRestart(h, 2_500)
        reconnectRestart(h, 5_000)
        assertEquals(listOf("restart", "restart"), h.session.order.toList())
        reconnectRestart(h, 5_000)
        assertEquals(listOf("restart", "restart", "relayOnly", "restart"), h.session.order.toList())
        reconnectRestart(h, 5_000)
        assertEquals(1, h.session.order.count { it == "relayOnly" }, "once")
    }

    @Test
    fun aRefusedRelayConfigurationDoesNotStopTheRestartAndIsLoggedAsAFailure() = runTest(UnconfinedTestDispatcher()) {
        val lines = java.util.concurrent.CopyOnWriteArrayList<String>()
        val before = org.example.app.core.log.AppLog.sink
        org.example.app.core.log.AppLog.sink = org.example.app.core.log.LogSink { _, _, line -> lines += line }
        try {
            val h = activeCall()
            h.session.relayOnlyResult = false
            h.session.events.emit(MediaEvent.IceStateChanged(IceState.Disconnected))
            runCurrent()
            reconnectRestart(h, 2_500)
            reconnectRestart(h, 5_000)
            reconnectRestart(h, 5_000)
            assertEquals(listOf("restart", "restart", "relayOnly", "restart"), h.session.order.toList())
            assertEquals(listOf("calls.reconnect fail kind=relayOnly attempt=3"), lines.filter { it.startsWith("calls.reconnect") })
        } finally {
            org.example.app.core.log.AppLog.sink = before
        }
    }

    @Test
    fun theSwitchIsLoggedOkOnSuccess() = runTest(UnconfinedTestDispatcher()) {
        val lines = java.util.concurrent.CopyOnWriteArrayList<String>()
        val before = org.example.app.core.log.AppLog.sink
        org.example.app.core.log.AppLog.sink = org.example.app.core.log.LogSink { _, _, line -> lines += line }
        try {
            val h = activeCall()
            h.session.events.emit(MediaEvent.IceStateChanged(IceState.Disconnected))
            runCurrent()
            reconnectRestart(h, 2_500)
            reconnectRestart(h, 5_000)
            reconnectRestart(h, 5_000)
            assertEquals(listOf("calls.reconnect ok kind=relayOnly attempt=3"), lines.filter { it.startsWith("calls.reconnect") })
        } finally {
            org.example.app.core.log.AppLog.sink = before
        }
    }

    @Test
    fun noRelayServerMeansItNeverSwitches() = runTest(UnconfinedTestDispatcher()) {
        val h = harness()
        h.signaling.servers = listOf(IceServer(listOf("stun:s"), "", ""))
        h.engine.start("bob", video = false)
        runCurrent()
        val offer = CallSignalPayload(CallSignalPayload.Kind.offer, "c1", sdp = SDP, dtlsFingerprint = "sha-256 AA:BB")
        h.signaling.events.emit(CallServerEvent.Answered("c1", "d1", PlainSealer().from("bob", "d1", offer)))
        runCurrent()
        h.session.events.emit(MediaEvent.IceStateChanged(IceState.Connected))
        runCurrent()
        h.nowMs = 10_000
        h.session.events.emit(MediaEvent.IceStateChanged(IceState.Disconnected))
        runCurrent()
        reconnectRestart(h, 2_500)
        reconnectRestart(h, 5_000)
        reconnectRestart(h, 5_000)
        reconnectRestart(h, 5_000)
        assertTrue(h.session.order.none { it == "relayOnly" })
        assertTrue(h.restarts() >= 3)
    }
}
