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

    private val callB = CallInfo("c2", Contact("bob", "Bob", "bob"), video = false)

    @Test
    fun aWithdrawnStartShowsOnlyTheGenericNotificationAndTheLiveCallKeepsItsService() {
        CallService.answered(context, call, sendVideo = false)
        val startA = assertNotNull(app.nextStartedService)
        CallService.stop(context, "c1") // A withdrawn
        CallService.answered(context, callB, sendVideo = false)
        val startB = assertNotNull(app.nextStartedService)
        assertNull(app.nextStoppedService)

        val a = deliver(startA)
        val noteA = assertNotNull(shadowOf(a.get()).lastForegroundNotification)
        assertEquals(context.getString(R.string.calls_ongoing), noteA.extras.getString(android.app.Notification.EXTRA_TITLE), "no caller name")
        assertTrue(shadowOf(a.get()).isStoppedBySelf)

        val b = deliver(startB)
        val noteB = assertNotNull(shadowOf(b.get()).lastForegroundNotification)
        assertEquals("Bob", noteB.extras.getString(android.app.Notification.EXTRA_TITLE))
        assertTrue(!shadowOf(b.get()).isStoppedBySelf, "the live call keeps its service")
        assertEquals("c2", CallService.wantedForTest())
        // B's end now stops the service for real.
        CallService.stop(context, "c2")
        assertEquals(CallService::class.java.name, app.nextStoppedService?.component?.className)
    }

    @Test
    fun aRedeliveredStartWithAnUnknownTokenDoesNotUnbalanceTheBookkeeping() {
        CallService.answered(context, callB, sendVideo = false)
        val real = assertNotNull(app.nextStartedService)
        // The system redelivers an old start (another token) after a process restart.
        val old = Intent(real).putExtra("org.example.app.calls.service.TOKEN", "from-a-dead-process")
        deliver(old)
        // B's own start is still pending: a stop must not stopService yet.
        CallService.stop(context, "c2")
        assertNull(app.nextStoppedService)
        deliver(real)
        // Balanced: with nothing pending a stop reaches the service again.
        CallService.answered(context, call, sendVideo = false)
        deliver(assertNotNull(app.nextStartedService))
        CallService.stop(context, "c1")
        assertEquals(CallService::class.java.name, app.nextStoppedService?.component?.className)
    }

    @Test
    fun aStopForAnOlderCallRacingTheStartOfANewOneLeavesTheNewOneWanted() {
        val quiet = object : android.content.ContextWrapper(context) {
            override fun startForegroundService(service: Intent?): android.content.ComponentName? = null
            override fun stopService(name: Intent?): Boolean = true
        }
        repeat(2000) {
            CallService.resetForTest()
            CallService.answered(quiet, call, sendVideo = false)
            val gate = java.util.concurrent.CyclicBarrier(2)
            val stopper = Thread { gate.await(); CallService.stop(quiet, "c1") }
            val starter = Thread { gate.await(); CallService.answered(quiet, callB, sendVideo = false) }
            stopper.start(); starter.start(); stopper.join(); starter.join()
            assertEquals("c2", CallService.wantedForTest(), "round $it")
        }
    }

    private fun deliverFailing(intent: Intent, startId: Int) =
        Robolectric.buildService(CallService::class.java, intent).create().also {
            shadowOf(it.get()).setThrowInStartForeground(IllegalStateException("not allowed"))
        }.startCommand(0, startId)

    @Test
    fun aStartThatCannotGoForegroundStopsOnlyItsOwnStartId() {
        CallService.answered(context, call, sendVideo = false)
        val startA = assertNotNull(app.nextStartedService)
        CallService.answered(context, callB, sendVideo = false) // B is already queued behind A
        val a = deliverFailing(startA, startId = 1)
        // stopSelf() without an ID would end the service before B's start calls startForeground.
        assertEquals(1, shadowOf(a.get()).stopSelfId, "stopSelf(startId): a later queued start keeps the service")
    }

    @Test
    fun aFailedForegroundStartLeavesNoRunningCallBehind() {
        CallService.answered(context, callB, sendVideo = false)
        val start = assertNotNull(app.nextStartedService)
        deliverFailing(start, startId = 1)
        while (app.nextStartedService != null) Unit
        CallService.cameraGranted(context)
        assertNull(app.nextStartedService, "no stale ongoing-call notification for a dead call")
    }
}
