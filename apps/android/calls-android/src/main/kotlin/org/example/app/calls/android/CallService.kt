package org.example.app.calls.android

import android.Manifest
import android.annotation.SuppressLint
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import java.util.concurrent.atomic.AtomicInteger
import org.example.app.push.NotificationChannels

/**
 * The foreground service that keeps an answered or placed call alive, with [CallNotifications.ongoing]. It never
 * runs while a call rings (design: a push-woken app may not be allowed to start one; ringing uses the
 * notification and Telecom). Types `phoneCall|microphone`, plus `camera` for video. A start the system refuses
 * fails the call cleanly: from the caller it throws (ForegroundServiceStartNotAllowedException) and the engine
 * fails the call; inside the service it hangs up.
 */
class CallService : Service() {
    companion object {
        private const val ACTION_ANSWERED = "org.example.app.calls.service.ANSWERED"
        private const val ACTION_CAMERA = "org.example.app.calls.service.CAMERA"
        private const val EXTRA_SEND_VIDEO = "org.example.app.calls.service.SEND_VIDEO"

        /** Android 10 has no microphone or camera foreground service types. */
        @SuppressLint("InlinedApi") // the R constants are used only from R on
        fun serviceTypes(video: Boolean, sdk: Int = Build.VERSION.SDK_INT): Int {
            var types = ServiceInfo.FOREGROUND_SERVICE_TYPE_PHONE_CALL
            if (sdk < Build.VERSION_CODES.R) return types
            types = types or ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
            if (video) types = types or ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA
            return types
        }

        /** The user answered, or placed the call. [sendVideo] is whether the camera is on. */
        fun answered(context: Context, call: CallInfo, sendVideo: Boolean) = start(context, ACTION_ANSWERED, call, sendVideo)

        /** The call this service is running, while it runs. */
        @Volatile private var running: CallInfo? = null

        /**
         * The camera permission arrived mid-call: re-declares the foreground service with the camera type. Does nothing
         * when no call service is running (it never starts one by itself).
         */
        fun cameraGranted(context: Context) {
            val call = running ?: return
            try {
                // A plain start: the service is already in the foreground, and a stale one may stop itself at once.
                val intent = Intent(context, CallService::class.java)
                    .setAction(ACTION_CAMERA)
                    .putExtras(CallExtras.bundle(call))
                    .putExtra(EXTRA_SEND_VIDEO, true)
                context.startService(intent)
            } catch (_: RuntimeException) {
                // The system refused the restart: the call goes on as it was.
            }
        }

        /** The call whose service was asked for last; a late stop for an older call must not end it. */
        @Volatile private var wanted: String? = null

        fun stopApplies(callId: String, current: String?): Boolean = current == null || current == callId

        /**
         * Starts with `startForegroundService` that [onStartCommand] has not yet handled. A service stopped before it
         * calls `startForeground` crashes the app (ForegroundServiceDidNotStartInTimeException), and the engine can end
         * a call before the main thread delivers the start. While this is above zero [stop] only withdraws the call
         * ([wanted]); the pending start then enters the foreground and stops itself.
         */
        private val pendingStarts = AtomicInteger(0)

        /** [callId] null stops whatever runs (sign-out); otherwise only that call's service. */
        fun stop(context: Context, callId: String? = null) {
            if (callId != null && !stopApplies(callId, wanted)) return
            wanted = null
            running = null // before the stop, so a camera restart racing it finds no call
            // After `wanted` is cleared: a start that finishes after this read sees it cleared and stops itself.
            if (pendingStarts.get() > 0) return
            context.stopService(Intent(context, CallService::class.java))
        }

        /** Test hook: forget starts that were never delivered. */
        internal fun resetForTest() {
            pendingStarts.set(0)
            wanted = null
            running = null
        }

        private fun start(context: Context, action: String, call: CallInfo, sendVideo: Boolean) {
            wanted = call.callId
            val intent = Intent(context, CallService::class.java)
                .setAction(action)
                .putExtras(CallExtras.bundle(call))
                .putExtra(EXTRA_SEND_VIDEO, sendVideo)
            pendingStarts.incrementAndGet()
            try {
                ContextCompat.startForegroundService(context, intent)
            } catch (e: RuntimeException) {
                pendingStarts.decrementAndGet() // refused: no start will be delivered
                throw e
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        running = null
        super.onDestroy()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val call = CallExtras.read(intent?.extras)
        if (intent?.action == ACTION_ANSWERED) return answeredStart(call, intent, startId)
        if (call == null) {
            stopSelf() // a plain start (never startForegroundService): nothing to enter the foreground for
            return START_NOT_STICKY
        }
        if (intent?.action == ACTION_CAMERA && running == null) {
            stopSelf() // the call ended before this start arrived: no notification for a dead call
            return START_NOT_STICKY
        }
        if (intent?.action == ACTION_CAMERA) {
            running = call
            val video = intent.getBooleanExtra(EXTRA_SEND_VIDEO, false)
            foreground(CallNotifications.ongoing(this, call), allowed(serviceTypes(video)))
        }
        return START_NOT_STICKY
    }

    /**
     * A start from `startForegroundService`: always enters the foreground first (the system kills the app if it does
     * not), then stops itself (unless a later start arrived) when its call was withdrawn meanwhile ([stop]) or the intent has no call.
     */
    private fun answeredStart(call: CallInfo?, intent: Intent, startId: Int): Int {
        if (call == null) {
            foreground(genericOngoing(), ServiceInfo.FOREGROUND_SERVICE_TYPE_PHONE_CALL)
            pendingStarts.decrementAndGet()
            stopSelf(startId)
            return START_NOT_STICKY
        }
        val stillWanted = wanted == call.callId
        if (stillWanted) running = call
        val video = intent.getBooleanExtra(EXTRA_SEND_VIDEO, false)
        foreground(CallNotifications.ongoing(this, call), allowed(serviceTypes(video)))
        pendingStarts.decrementAndGet()
        // Read again after the decrement: a stop that saw this start pending relied on it to stop the service.
        if (!stillWanted || wanted != call.callId) {
            if (running?.callId == call.callId) running = null
            stopSelf(startId) // only if no later start (another call's) arrived since
        }
        return START_NOT_STICKY
    }

    /** The ongoing-call notification without a call, for a start that must still enter the foreground. */
    private fun genericOngoing(): android.app.Notification {
        NotificationChannels.ensure(this)
        return NotificationCompat.Builder(this, NotificationChannels.CALLS)
            .setSmallIcon(R.drawable.ic_stat_call)
            .setContentTitle(getString(R.string.calls_ongoing))
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setOngoing(true)
            .setSilent(true)
            .build()
    }

    /** The microphone and camera types need their runtime permission; without it the call goes on as `phoneCall` only. */
    @SuppressLint("InlinedApi") // clearing bits that Android 10 never sets
    private fun allowed(types: Int): Int {
        var t = types
        if (!granted(Manifest.permission.RECORD_AUDIO)) t = t and ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE.inv()
        if (!granted(Manifest.permission.CAMERA)) t = t and ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA.inv()
        return t
    }

    private fun granted(permission: String) =
        ContextCompat.checkSelfPermission(this, permission) == PackageManager.PERMISSION_GRANTED

    private fun foreground(notification: android.app.Notification, types: Int) {
        // Without the camera type the call keeps its microphone; as a phone call only is the last resort.
        @SuppressLint("InlinedApi") // the camera bit is only ever set from R on
        val withoutCamera = types and ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA.inv()
        for (candidate in listOf(types, withoutCamera).distinct()) {
            try {
                ServiceCompat.startForeground(this, CallNotifications.ID, notification, candidate)
                return
            } catch (_: RuntimeException) {
                // A microphone or camera type not allowed here (SecurityException): try with less.
            }
        }
        try {
            ServiceCompat.startForeground(this, CallNotifications.ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_PHONE_CALL)
        } catch (_: RuntimeException) {
            // ForegroundServiceStartNotAllowedException or a missing permission: no call without the service.
            CallsRuntime.engine?.hangUp()
            stopSelf()
        }
    }
}
