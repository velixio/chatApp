package org.example.app.calls.session

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class CallPhaseTimerTest {
    @Test fun marksEachNameOnceWithMillisecondsSinceTheFirst() {
        var now = 1_000L
        val t = CallPhaseTimer("0123456789", caller = false) { now }
        assertEquals("call.phase ring.received call=01234567 role=callee t=0", t.mark("ring.received"))
        now += 250
        assertEquals("call.phase answer.tapped call=01234567 role=callee t=250", t.mark("answer.tapped"))
        assertNull(t.mark("answer.tapped"))
    }

    @Test fun theTapTimeIsTheOrigin() {
        val t = CallPhaseTimer("0123456789", caller = true) { 5_000L }
        assertEquals("call.phase call.tap call=01234567 role=caller t=0", t.mark("call.tap", atMs = 4_600L))
        assertEquals("call.phase invite.sent call=01234567 role=caller t=400", t.mark("invite.sent"))
    }

    @Test fun callerGathersEarlyCalleeDoesNot() {
        assertEquals(2, CallPhaseTimer.candidatePoolSize(caller = true))
        assertEquals(0, CallPhaseTimer.candidatePoolSize(caller = false))
    }
}
