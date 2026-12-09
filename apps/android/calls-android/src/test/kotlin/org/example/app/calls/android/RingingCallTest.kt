package org.example.app.calls.android

import android.app.NotificationManager
import android.content.Context
import androidx.test.core.app.ApplicationProvider
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import org.example.app.core.chats.Contact
import org.example.app.push.NotificationChannels
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/** The phone never rings without a visible way to answer: the notification, or the app's own call screen on top. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class RingingCallTest {
    private val context: Context = ApplicationProvider.getApplicationContext()
    private val call = CallInfo("c1", Contact("bob", "Bob", "bob"), video = false)
    private val manager get() = context.getSystemService(NotificationManager::class.java)

    private class FakeRinger : Ringer {
        var ringing = false
        override fun start() { ringing = true }
        override fun stop() { ringing = false }
    }

    @Test
    fun postedNotificationRings() {
        val ringer = FakeRinger()
        assertTrue(CallNotifications.showIncoming(context, call))
        RingingCall(context, ringer, appVisible = { false }).show(call)
        assertTrue(ringer.ringing)
    }

    @Test
    fun noNotificationAndAppInBackgroundDoesNotRing() {
        shadowOf(manager).setNotificationsEnabled(false)
        assertFalse(CallNotifications.showIncoming(context, call))
        val ringer = FakeRinger()
        RingingCall(context, ringer, appVisible = { false }).show(call)
        assertFalse(ringer.ringing, "no way to answer: no ringing")
        assertEquals(0, shadowOf(manager).allNotifications.size)
    }

    @Test
    fun noNotificationButAppOnScreenRings() {
        shadowOf(manager).setNotificationsEnabled(false)
        val ringer = FakeRinger()
        RingingCall(context, ringer, appVisible = { true }).show(call)
        assertTrue(ringer.ringing, "the app's own incoming-call screen is the way to answer")
    }

    @Test
    fun callsChannelSwitchedOffCountsAsNotPosted() {
        NotificationChannels.ensure(context)
        manager.getNotificationChannel(NotificationChannels.CALLS)?.let { manager.deleteNotificationChannel(it.id) }
        val blocked = android.app.NotificationChannel(NotificationChannels.CALLS, "Calls", NotificationManager.IMPORTANCE_NONE)
        manager.createNotificationChannel(blocked)
        assertFalse(CallNotifications.showIncoming(context, call))
        val ringer = FakeRinger()
        RingingCall(context, ringer, appVisible = { false }).show(call)
        assertFalse(ringer.ringing)
    }
}
