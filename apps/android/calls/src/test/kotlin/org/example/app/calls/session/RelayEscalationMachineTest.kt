package org.example.app.calls.session

import org.example.app.calls.policy.IceState
import org.example.app.contracts.CallSignalPayload
import org.example.app.contracts.CallSignalPayload.Kind
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

private const val CALLEE_FP = "sha-256 11:22:33"
private const val CALLER_FP = "sha-256 AB:CD:EF"

private fun List<CallEffect>.relayOnly() = filterIsInstance<CallEffect.SetRelayOnly>()
private fun List<CallEffect>.restartIdx() = indexOfFirst { it is CallEffect.RestartIce }

private fun caller(relay: Boolean?, clock: ManualClock): CallMachine {
    val m = CallMachine(ctx(), PlainSealer(), clock)
    m.handle(CallEvent.Start(bob, false, "c1"))
    if (relay != null) m.handle(CallEvent.RelayAvailable(relay))
    m.handle(CallEvent.Server(CallServerEvent.Answered("c1", "d1")))
    m.handle(RemoteSignal(CallSignalPayload(Kind.offer, "c1", sdp = sdp(CALLEE_FP), dtlsFingerprint = CALLEE_FP), "d1"))
    m.handle(CallEvent.LocalAnswer(sdp(CALLER_FP)))
    m.handle(CallEvent.Media(MediaEvent.IceStateChanged(IceState.Connected)))
    return m
}

private fun callee(relay: Boolean, clock: ManualClock): CallMachine {
    val m = CallMachine(ctx(), PlainSealer(), clock)
    m.handle(CallEvent.Incoming("c1", bob, "dA", CallSignalPayload(Kind.ring, "c1", video = false)))
    m.handle(CallEvent.RelayAvailable(relay))
    m.handle(CallEvent.LocalOffer(sdp(CALLEE_FP)))
    m.handle(CallEvent.Answer(false))
    m.handle(RemoteSignal(CallSignalPayload(Kind.answer, "c1", sdp = sdp(CALLER_FP), dtlsFingerprint = CALLER_FP), "dA"))
    m.handle(CallEvent.Media(MediaEvent.IceStateChanged(IceState.Connected)))
    return m
}

class RelayEscalationMachineTest {
    @Test fun callerSwitchesAtThirdRestartBeforeTheOffer() {
        val clock = ManualClock()
        val m = caller(true, clock)
        m.handle(CallEvent.Media(MediaEvent.IceStateChanged(IceState.Disconnected)))
        val seen = listOf(2.5, 5.0, 5.0, 5.0).map { clock.advance(it); m.handle(CallEvent.Tick) }
        seen.forEachIndexed { i, fx -> assertTrue(fx.hasRestartIce(), "restart ${i + 1}") }
        assertTrue(seen[0].relayOnly().isEmpty())
        assertTrue(seen[1].relayOnly().isEmpty())
        assertEquals(listOf(CallEffect.SetRelayOnly(3)), seen[2].relayOnly())
        assertTrue(seen[2].indexOf(CallEffect.SetRelayOnly(3)) < seen[2].restartIdx())
        assertTrue(seen[3].relayOnly().isEmpty())   // once
    }

    @Test fun noRelayOfferedNothingChanges() {
        for (relay in listOf(false, null)) {
            val clock = ManualClock()
            val m = caller(relay, clock)
            m.handle(CallEvent.Media(MediaEvent.IceStateChanged(IceState.Disconnected)))
            for (t in listOf(2.5, 5.0, 5.0, 5.0)) {
                clock.advance(t)
                assertTrue(m.handle(CallEvent.Tick).relayOnly().isEmpty())
            }
        }
    }

    @Test fun calleeSwitchesAtThirdRequest() {
        val clock = ManualClock()
        val m = callee(true, clock)
        m.handle(CallEvent.Media(MediaEvent.IceStateChanged(IceState.Disconnected)))
        val all = listOf(2.5, 5.0, 5.0).map { clock.advance(it); m.handle(CallEvent.Tick) }
        assertTrue(all[0].relayOnly().isEmpty() && all[1].relayOnly().isEmpty())
        assertEquals(listOf(CallEffect.SetRelayOnly(3)), all[2].relayOnly())
    }

    @Test fun pathChangeWhileConnectedIsNotAnAttempt() {
        val m = caller(true, ManualClock())
        repeat(4) { assertTrue(m.handle(CallEvent.PathChanged).relayOnly().isEmpty()) }
    }

    @Test fun pathChangesWhileConnectedDoNotMoveTheSwitch() {
        val clock = ManualClock()
        val m = caller(true, clock)
        repeat(4) { m.handle(CallEvent.PathChanged) }
        clock.advance(10.0)   // the path-change offers are long settled
        m.handle(CallEvent.Media(MediaEvent.IceStateChanged(IceState.Disconnected)))
        val seen = listOf(2.5, 5.0, 5.0).map { clock.advance(it); m.handle(CallEvent.Tick) }
        assertTrue(seen[0].relayOnly().isEmpty() && seen[1].relayOnly().isEmpty())
        assertEquals(listOf(CallEffect.SetRelayOnly(3)), seen[2].relayOnly())
    }

    @Test fun recoveringOnRestartTwoStartsANewEpisode() {
        val clock = ManualClock()
        val m = caller(true, clock)
        m.handle(CallEvent.Media(MediaEvent.IceStateChanged(IceState.Disconnected)))
        for (t in listOf(2.5, 5.0)) {
            clock.advance(t)
            val fx = m.handle(CallEvent.Tick)
            assertTrue(fx.hasRestartIce() && fx.relayOnly().isEmpty())
        }
        m.handle(CallEvent.Media(MediaEvent.IceStateChanged(IceState.Connected)))
        clock.advance(10.0)
        m.handle(CallEvent.Media(MediaEvent.IceStateChanged(IceState.Disconnected)))
        val seen = listOf(2.5, 5.0, 5.0).map { clock.advance(it); m.handle(CallEvent.Tick) }
        assertTrue(seen[0].relayOnly().isEmpty() && seen[1].relayOnly().isEmpty())
        assertEquals(listOf(CallEffect.SetRelayOnly(3)), seen[2].relayOnly())
    }

    @Test fun escalationStateResetsBetweenCalls() {
        val clock = ManualClock()
        val m = caller(true, clock)
        m.handle(CallEvent.Media(MediaEvent.IceStateChanged(IceState.Disconnected)))
        val first = listOf(2.5, 5.0, 5.0).map { clock.advance(it); m.handle(CallEvent.Tick) }
        assertEquals(listOf(CallEffect.SetRelayOnly(3)), first[2].relayOnly())
        m.handle(CallEvent.Hangup)
        // A second call on the same machine: no relay known yet, then a relay; counts from zero and switches again.
        m.handle(CallEvent.Start(bob, false, "c2"))
        m.handle(CallEvent.Server(CallServerEvent.Answered("c2", "d1")))
        m.handle(RemoteSignal(CallSignalPayload(Kind.offer, "c2", sdp = sdp(CALLEE_FP), dtlsFingerprint = CALLEE_FP), "d1"))
        m.handle(CallEvent.LocalAnswer(sdp(CALLER_FP)))
        m.handle(CallEvent.Media(MediaEvent.IceStateChanged(IceState.Connected)))
        clock.advance(10.0)
        m.handle(CallEvent.Media(MediaEvent.IceStateChanged(IceState.Disconnected)))
        val noRelay = listOf(2.5, 5.0, 5.0).map { clock.advance(it); m.handle(CallEvent.Tick) }
        assertTrue(noRelay.all { it.relayOnly().isEmpty() }, "no relay known for the new call: availability did not carry over")
        m.handle(CallEvent.RelayAvailable(true))
        assertEquals(listOf(CallEffect.SetRelayOnly(4)), clock.advance(5.0).let { m.handle(CallEvent.Tick) }.relayOnly())
    }

    @Test fun switchIsAnnouncedOnceAcrossRecovery() {
        val clock = ManualClock()
        val m = caller(true, clock)
        m.handle(CallEvent.Media(MediaEvent.IceStateChanged(IceState.Disconnected)))
        for (t in listOf(2.5, 5.0, 5.0)) { clock.advance(t); m.handle(CallEvent.Tick) }
        m.handle(CallEvent.Media(MediaEvent.IceStateChanged(IceState.Connected)))
        clock.advance(10.0)
        m.handle(CallEvent.Media(MediaEvent.IceStateChanged(IceState.Disconnected)))
        clock.advance(2.5)
        assertFalse(m.handle(CallEvent.Tick).any { it is CallEffect.SetRelayOnly })
    }
}
