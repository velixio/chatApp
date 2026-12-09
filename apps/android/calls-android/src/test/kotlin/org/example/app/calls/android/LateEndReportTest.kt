package org.example.app.calls.android

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import org.example.app.calls.android.telecom.PlainCallController
import org.example.app.core.calls.CallEndReason
import org.example.app.core.chats.Contact
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** A late end report for call A (its decline or hang-up settled after call B began) must never touch call B. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class LateEndReportTest {
    @org.junit.Before
    fun resetCallService() = CallService.resetForTest()

    private val context: Context = ApplicationProvider.getApplicationContext()
    private val bob = Contact("bob", "Bob", "bob")

    private class FakeRinger : Ringer {
        var ringing = false
        override fun start() { ringing = true }
        override fun stop() { ringing = false }
    }

    @Test
    fun aLateEndOfCallAKeepsCallBRinging() {
        val ringer = FakeRinger()
        val controller = PlainCallController(context, ringer)
        val a = CallInfo("c1", bob, video = false)
        val b = CallInfo("c2", bob, video = false)
        controller.reportIncoming(a)
        controller.reportRingEnded("c1", CallEndReason.Declined)
        assertTrue(!ringer.ringing, "declined: the ringing stops at once")
        controller.reportIncoming(b)
        assertTrue(ringer.ringing)
        controller.reportEnded("c1", CallEndReason.Declined) // the decline settles late
        assertTrue(ringer.ringing, "call B keeps ringing")
        controller.reportEnded("c2", CallEndReason.Declined)
        assertTrue(!ringer.ringing)
    }

    @Test
    fun aLateStopOfCallAsServiceDoesNotStopCallBs() {
        assertTrue(CallService.stopApplies("c1", current = "c1"))
        assertTrue(CallService.stopApplies("c1", current = null))
        assertEquals(false, CallService.stopApplies("c1", current = "c2"))
    }
}
