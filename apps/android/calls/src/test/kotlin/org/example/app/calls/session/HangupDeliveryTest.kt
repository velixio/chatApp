package org.example.app.calls.session

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.example.app.contracts.ServerException
import org.example.app.core.calls.CallEndReason

@OptIn(ExperimentalCoroutinesApi::class)
class HangupDeliveryTest {
    private fun f(id: String, type: String) = OutFrame(id, CallEffect.SendFrame(type))
    private fun OutboundQueue.drain(): List<String> = generateSequence { poll() }.map { it.frame.type }.toList()
    private val network = ServerException(0, "network", null, null)

    @Test
    fun hangupGoesAheadOfQueuedSignalsOfItsCall() {
        val q = OutboundQueue()
        assertTrue(q.offer(f("a", CallFrame.SIGNAL)))
        assertFalse(q.offer(f("a", CallFrame.SIGNAL)))
        q.offer(f("b", CallFrame.SIGNAL))
        q.offer(f("a", CallFrame.HANGUP))
        val out = generateSequence { q.poll() }.toList()
        assertEquals(listOf("a" to CallFrame.HANGUP, "b" to CallFrame.SIGNAL), out.map { it.callID to it.frame.type })
    }

    @Test
    fun nothingFollowsAHangupOfItsCallAndASecondHangupIsDropped() {
        val q = OutboundQueue()
        q.offer(f("a", CallFrame.HANGUP))
        q.offer(f("a", CallFrame.SIGNAL))
        q.offer(f("a", CallFrame.HANGUP))
        assertEquals(listOf(CallFrame.HANGUP), q.drain())
    }

    @Test
    fun pumpRestartsOnlyAfterItWasDrained() {
        val q = OutboundQueue()
        assertTrue(q.offer(f("a", CallFrame.SIGNAL)))
        assertEquals(CallFrame.SIGNAL, q.poll()?.frame?.type)
        assertNull(q.poll())
        assertTrue(q.offer(f("a", CallFrame.SIGNAL)), "a drained pump is started again")
    }

    @Test
    fun sentAtOnce() = runTest {
        var sent = 0
        val r = HangupDelivery.deliver({ currentTime }, { sent++ }, { error("not needed") })
        assertEquals(HangupDelivery.Result.Done(1, 0), r)
        assertEquals(1, sent)
    }

    @Test
    fun retriesWhenTheSocketIsBackAndStopsAfterTheBudget() = runTest {
        val back = CompletableDeferred<Unit>()
        var sent = 0
        var retries = 0
        var result: HangupDelivery.Result? = null
        launch {
            result = HangupDelivery.deliver({ currentTime }, { sent++; if (sent == 1) throw network }, { back.await() }, { _, _ -> retries++ })
        }
        runCurrent()
        assertEquals(1, sent)
        advanceTimeBy(3_000)
        back.complete(Unit)
        runCurrent()
        advanceTimeBy(HangupDelivery.PAUSE_MS + 1)
        runCurrent()
        assertEquals(2, sent)
        assertEquals(1, retries)
        assertIs<HangupDelivery.Result.Done>(result)
    }

    @Test
    fun givesUpAfterTenSecondsInTotalWhenTheSocketNeverReturns() = runTest {
        var sent = 0
        var result: HangupDelivery.Result? = null
        launch { result = HangupDelivery.deliver({ currentTime }, { sent++; throw network }, { kotlinx.coroutines.awaitCancellation() }) }
        advanceTimeBy(HangupDelivery.BUDGET_MS - 1)
        runCurrent()
        assertNull(result)
        advanceTimeBy(2)
        runCurrent()
        val gave = assertIs<HangupDelivery.Result.GaveUp>(result)
        assertEquals(1, gave.attempts)
        assertEquals(1, sent)
    }

    @Test
    fun aSlowSendCountsAgainstTheSameBudget() = runTest {
        var result: HangupDelivery.Result? = null
        launch { result = HangupDelivery.deliver({ currentTime }, { kotlinx.coroutines.awaitCancellation() }, { }) }
        advanceTimeBy(HangupDelivery.BUDGET_MS + 1)
        runCurrent()
        assertIs<HangupDelivery.Result.GaveUp>(result)
    }

    @Test
    fun anAnswerOfTheServerEndsTheTryingAndIsNotARetry() = runTest {
        var sent = 0
        val r = HangupDelivery.deliver({ currentTime }, { sent++; throw ServerException(0, "bad_request", null, null) }, { error("no retry") })
        assertIs<HangupDelivery.Result.Done>(r)
        assertEquals(1, sent)
    }

    @Test
    fun endedByFollowsTheReasonAndWhetherTheServerWasTold() {
        assertEquals(EndedBy.Timeout, endedBy(CallEndReason.ConnectionLost, true))
        assertEquals(EndedBy.Local, endedBy(CallEndReason.HungUp, true))
        assertEquals(EndedBy.Remote, endedBy(CallEndReason.HungUp, false))
        assertEquals(EndedBy.Local, endedBy(CallEndReason.Declined, true))
        assertEquals(EndedBy.Remote, endedBy(CallEndReason.Declined, false))
        assertEquals(EndedBy.Timeout, endedBy(CallEndReason.Missed, true))
        assertEquals(EndedBy.Remote, endedBy(CallEndReason.Missed, false))
        assertEquals(EndedBy.Remote, endedBy(CallEndReason.AnsweredElsewhere, false))
        assertEquals(EndedBy.Local, endedBy(CallEndReason.Failed, true))
    }

    @Test
    fun declineIsAClosingFrameLikeHangup() {
        val q = OutboundQueue()
        q.offer(f("a", CallFrame.SIGNAL))
        q.offer(f("a", CallFrame.DECLINE))
        q.offer(f("a", CallFrame.SIGNAL))
        assertEquals(listOf(CallFrame.DECLINE), q.drain())
    }

    @Test
    fun aSilentlyDeadSocketGetsSeveralTriesInsideTheBudget() = runTest {
        var sent = 0
        var result: HangupDelivery.Result? = null
        launch { result = HangupDelivery.deliver({ currentTime }, { sent++; kotlinx.coroutines.awaitCancellation() }, { }) }
        advanceTimeBy(HangupDelivery.BUDGET_MS + 1)
        runCurrent()
        assertTrue(sent >= 3, "tries: $sent")
        assertIs<HangupDelivery.Result.GaveUp>(result)
    }
}
