package org.example.app.calls.android

import android.app.Application
import android.content.Context
import android.content.Intent
import androidx.test.core.app.ApplicationProvider
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import org.example.app.core.chats.Contact
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/**
 * A stop that overtakes its own startForegroundService must not stopService: the system kills the app when a service
 * started that way never calls startForeground. The start enters the foreground first and then stops itself.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class CallServiceTest {
    private val context: Context = ApplicationProvider.getApplicationContext()
    private val app = shadowOf(context as Application)
    private val call = CallInfo("c1", Contact("bob", "Bob", "bob"), video = false)

    @Before
    fun reset() {
        CallService.resetForTest()
        while (app.nextStartedService != null) Unit
        while (app.nextStoppedService != null) Unit
    }

    private fun deliver(intent: Intent) =
        Robolectric.buildService(CallService::class.java, intent).create().startCommand(0, 1)

    @Test
    fun stopBeforeTheStartArrivesDoesNotStopTheServiceDirectly() {
        CallService.answered(context, call, sendVideo = false)
        val start = assertNotNull(app.nextStartedService)
        CallService.stop(context, "c1")
        assertNull(app.nextStoppedService, "no stopService while the start is pending")
        val controller = deliver(start)
        assertNotNull(shadowOf(controller.get()).lastForegroundNotification, "it still enters the foreground")
        assertTrue(shadowOf(controller.get()).isStoppedBySelf, "and then stops itself")
    }

    @Test
    fun stopAfterTheStartArrivedStopsTheService() {
        CallService.answered(context, call, sendVideo = false)
        val controller = deliver(assertNotNull(app.nextStartedService))
        assertTrue(!shadowOf(controller.get()).isStoppedBySelf)
        CallService.stop(context, "c1")
        assertEquals(CallService::class.java.name, app.nextStoppedService?.component?.className)
    }

    @Test
    fun aStartWithoutACallStillEntersTheForegroundBeforeStopping() {
        // A foreground start whose extras are lost: still startForeground, then stop.
        CallService.answered(context, call, sendVideo = false)
        val start = assertNotNull(app.nextStartedService)
        val bare = Intent(start.action).setClassName(context, CallService::class.java.name)
        val controller = deliver(bare)
        assertNotNull(shadowOf(controller.get()).lastForegroundNotification)
        assertTrue(shadowOf(controller.get()).isStoppedBySelf)
    }

    @Test
    fun aRefusedStartDoesNotLeaveAStartPending() {
        val refusing = object : android.content.ContextWrapper(context) {
            override fun startForegroundService(service: Intent?): android.content.ComponentName? =
                throw IllegalStateException("not allowed")
        }
        try {
            CallService.answered(refusing, call, sendVideo = false)
        } catch (_: IllegalStateException) {
        }
        CallService.stop(context, "c1")
        assertEquals(CallService::class.java.name, app.nextStoppedService?.component?.className)
    }
}
