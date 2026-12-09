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
import org.example.app.core.log.AppLog
import org.example.app.core.log.LogField
import org.example.app.core.log.LogOp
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
        private const val EXTRA_TOKEN = "org.example.app.calls.service.TOKEN"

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

        /** Guards [wanted] and [pending]: a stop and a start from different threads must not lose each other's update. */
        private val lock = Any()

        /** The call whose service was asked for last; a late stop for an older call must not end it. */
        @Volatile private var wanted: String? = null

        /**
         * Tokens of the `startForegroundService` starts that [onStartCommand] has not yet carried into the foreground.
         * A service stopped before it calls `startForeground` crashes the app (ForegroundServiceDidNotStartInTimeException),
         * and the engine can end a call before the main thread delivers the start. While a token is pending [stop] only
         * withdraws the call ([wanted]); the pending start then enters the foreground and stops itself. A start whose token
         * is unknown (redelivered after the process died) is not counted.
         */
        private val pending = HashSet<String>()

        fun stopApplies(callId: String, current: String?): Boolean = current == null || current == callId

        /** [callId] null stops whatever runs (sign-out); otherwise only that call's service. */
        fun stop(context: Context, callId: String? = null) {
            synchronized(lock) {
                if (callId != null && !stopApplies(callId, wanted)) return
                wanted = null
                running = null // before the stop, so a camera restart racing it finds no call
                // A pending start sees `wanted` cleared once it is in the foreground and stops itself.
                if (pending.isNotEmpty()) return
                context.stopService(Intent(context, CallService::class.java))
            }
        }

        /** Test hook: forget starts that were never delivered. */
        fun resetForTest() {
            synchronized(lock) {
                pending.clear()
                wanted = null
                running = null
            }
        }

        /** Test hook. */
        internal fun wantedForTest(): String? = wanted

        private fun start(context: Context, action: String, call: CallInfo, sendVideo: Boolean) {
            val token = java.util.UUID.randomUUID().toString()
            val intent = Intent(context, CallService::class.java)
                .setAction(action)
                .putExtras(CallExtras.bundle(call))
                .putExtra(EXTRA_SEND_VIDEO, sendVideo)
                .putExtra(EXTRA_TOKEN, token)
            synchronized(lock) {
                wanted = call.callId
                pending += token
            }
            try {
                ContextCompat.startForegroundService(context, intent)
            } catch (e: RuntimeException) {
                synchronized(lock) { pending -= token } // refused: no start will be delivered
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
            val video = intent.getBooleanExtra(EXTRA_SEND_VIDEO, false)
            if (foreground(CallNotifications.ongoing(this, call), allowed(serviceTypes(video)))) running = call else stopSelf(startId)
        }
        return START_NOT_STICKY
    }

    /**
     * A start from `startForegroundService`: always enters the foreground first (the system kills the app if it does
     * not), then stops itself (unless a later start arrived) when its call was withdrawn meanwhile ([stop]) or the
     * intent has no call. A start that is no longer wanted shows only the generic notification with the phone-call type:
     * no caller name, no microphone or camera indicator, and it never hangs up (the live call may be another one).
     */
    private fun answeredStart(call: CallInfo?, intent: Intent, startId: Int): Int {
        val token = intent.getStringExtra(EXTRA_TOKEN)
        val wantedNow = call != null && synchronized(lock) { wanted == call.callId }
        val entered = if (call != null && wantedNow) {
            val video = intent.getBooleanExtra(EXTRA_SEND_VIDEO, false)
            foreground(CallNotifications.ongoing(this, call), allowed(serviceTypes(video)), hangUpOnFailure = true)
        } else {
            foreground(genericOngoing(), ServiceInfo.FOREGROUND_SERVICE_TYPE_PHONE_CALL, hangUpOnFailure = false)
        }
        // After startForeground: a stop that saw this start pending relied on it to stop the service.
        val keep = synchronized(lock) {
            if (token != null) pending -= token
            val keep = entered && call != null && wanted == call.callId
            if (keep) running = call else if (call != null && running?.callId == call.callId) running = null
            keep
        }
        if (!keep) stopSelf(startId) // only if no later start (another call's) arrived since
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

    /** Whether the service is in the foreground now. On false the caller stops it, with its start ID. */
    private fun foreground(notification: android.app.Notification, types: Int, hangUpOnFailure: Boolean = true): Boolean {
        // Without the camera type the call keeps its microphone; as a phone call only is the last resort.
        @SuppressLint("InlinedApi") // the camera bit is only ever set from R on
        val withoutCamera = types and ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA.inv()
        val phone = ServiceInfo.FOREGROUND_SERVICE_TYPE_PHONE_CALL
        for (candidate in listOf(types, withoutCamera, phone).distinct()) {
            try {
                ServiceCompat.startForeground(this, CallNotifications.ID, notification, candidate)
                logDowngrade(types, candidate)
                return true
            } catch (_: RuntimeException) {
                // A type not allowed here (SecurityException): try with less.
            }
        }
        try {
            // The call's own notification may be what is refused: the generic one, phone-call type only.
            ServiceCompat.startForeground(this, CallNotifications.ID, genericOngoing(), phone)
            logDowngrade(types, phone)
            return true
        } catch (_: RuntimeException) {
            // ForegroundServiceStartNotAllowedException or a missing permission: no call without the service.
        }
        // Nothing more can be done for a start made with startForegroundService; the caller stops it.
        if (hangUpOnFailure) CallsRuntime.engine?.hangUp()
        return false
    }

    /**
     * The microphone type was requested (its permission is granted) but refused: the call goes on as a phone call only,
     * and on Android 14+ the microphone may go silent in the background. Behaviour is unchanged; this only leaves a trace
     * in the uploaded logs: SDK level, the types requested and the types used (bit masks). No names or IDs.
     */
    @SuppressLint("InlinedApi")
    private fun logDowngrade(requested: Int, used: Int) {
        val mic = ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
        if (requested and mic != 0 && used and mic == 0) {
            AppLog.fail(LogOp.CallsForeground, LogField.sdk(Build.VERSION.SDK_INT), LogField.from(requested), LogField.to(used))
        }
    }
}
