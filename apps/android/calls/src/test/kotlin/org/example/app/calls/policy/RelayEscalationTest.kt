package org.example.app.calls.policy

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class RelayEscalationTest {
    @Test fun pureRule() {
        val e = RelayEscalation(relayAvailable = true)
        assertNull(e.restartStarted())
        assertNull(e.restartStarted())
        assertEquals(3, e.restartStarted())
        assertTrue(e.isRelayOnly)
        assertNull(e.restartStarted())   // announced once
        assertTrue(e.isRelayOnly)
    }

    @Test fun noRelayNeverSwitches() {
        val e = RelayEscalation(relayAvailable = false)
        repeat(10) { assertNull(e.restartStarted()) }
        assertFalse(e.isRelayOnly)
    }

    @Test fun recoveryStartsANewEpisode() {
        val e = RelayEscalation(relayAvailable = true)
        assertNull(e.restartStarted())
        assertNull(e.restartStarted())
        e.recovered()
        assertNull(e.restartStarted())
        assertNull(e.restartStarted())
        assertEquals(3, e.restartStarted())
        e.recovered()
        assertTrue(e.isRelayOnly)   // stays on
        assertNull(e.restartStarted())
    }

    @Test fun relayLearnedLateStillSwitchesOnNextRestart() {
        val e = RelayEscalation()
        repeat(4) { assertNull(e.restartStarted()) }
        e.setRelayAvailable(true)
        assertEquals(5, e.restartStarted())
    }
}
