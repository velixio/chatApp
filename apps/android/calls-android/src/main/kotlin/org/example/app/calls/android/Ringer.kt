package org.example.app.calls.android

import android.app.NotificationManager
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.Ringtone
import android.media.RingtoneManager
import android.os.Build
import android.os.VibrationAttributes
import android.os.VibrationEffect
import android.os.Vibrator

/** Plays the ringtone while a call rings. A self-managed call gets no ringtone from the system. */
interface Ringer {
    /** Idempotent. */
    fun start()

    /** Idempotent. */
    fun stop()
}

/**
 * The phone's default ringtone, looping, or the ringing vibration, the way Android treats a call: the ringer
 * switch decides between sound, vibration and nothing, and Do Not Disturb silences it unless it lets calls from
 * anyone through.
 */
class SystemRinger(context: Context) : Ringer {
    enum class Alert { Ring, Vibrate, Silent }

    companion object {
        /**
         * The audio usage the ringtone plays with. `USAGE_NOTIFICATION_RINGTONE` is also played on the loudspeaker
         * when a headset is connected (a phone ringing out loud is what a ringtone is for), so with a headset the
         * ring uses `USAGE_VOICE_COMMUNICATION_SIGNALLING`, which the phone sends to where call audio goes (the
         * headset), not to the loudspeaker. Its volume is the call volume. Without a headset: the ringtone usage,
         * with the ringer volume, as before.
         */
        fun ringUsage(headsetConnected: Boolean): Int =
            if (headsetConnected) AudioAttributes.USAGE_VOICE_COMMUNICATION_SIGNALLING else AudioAttributes.USAGE_NOTIFICATION_RINGTONE

        private val PATTERN = longArrayOf(0, 1_000, 1_000)

        fun alert(ringerMode: Int, interruptionFilter: Int, callsFromAnyone: Boolean): Alert {
            val dndSilences = when (interruptionFilter) {
                NotificationManager.INTERRUPTION_FILTER_NONE, NotificationManager.INTERRUPTION_FILTER_ALARMS -> true
                NotificationManager.INTERRUPTION_FILTER_PRIORITY -> !callsFromAnyone
                else -> false
            }
            if (dndSilences) return Alert.Silent
            return when (ringerMode) {
                AudioManager.RINGER_MODE_NORMAL -> Alert.Ring
                AudioManager.RINGER_MODE_VIBRATE -> Alert.Vibrate
                else -> Alert.Silent
            }
        }
    }

    private val context = context.applicationContext
    private var ringtone: Ringtone? = null
    private var vibrating = false

    @Synchronized
    override fun start() {
        if (ringtone != null || vibrating) return
        try {
            when (currentAlert()) {
                Alert.Ring -> {
                    val uri = RingtoneManager.getActualDefaultRingtoneUri(context, RingtoneManager.TYPE_RINGTONE)
                        ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
                    ringtone = RingtoneManager.getRingtone(context, uri)?.apply {
                        audioAttributes = AudioAttributes.Builder()
                            .setUsage(ringUsage(headsetConnected()))
                            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                            .build()
                        isLooping = true
                        play()
                    }
                }
                Alert.Vibrate -> {
                    vibrator()?.let { vibrateAsRingtone(it) }
                    vibrating = true
                }
                Alert.Silent -> Unit
            }
        } catch (_: RuntimeException) {
            // No ringtone (a device without one, or a missing file): the notification still shows.
        }
    }

    @Synchronized
    override fun stop() {
        ringtone?.stop()
        ringtone = null
        if (vibrating) vibrator()?.cancel()
        vibrating = false
    }

    /** A wired, USB or Bluetooth headset (or earbuds) is connected now. */
    private fun headsetConnected(): Boolean {
        val audio = context.getSystemService(AudioManager::class.java) ?: return false
        return AudioDeviceTypes.headsetConnected(audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS).map { it.type })
    }

    private fun currentAlert(): Alert {
        val audio = context.getSystemService(AudioManager::class.java)
        val notifications = context.getSystemService(NotificationManager::class.java)
        val policy = notifications.notificationPolicy
        val callsFromAnyone = policy.priorityCategories and NotificationManager.Policy.PRIORITY_CATEGORY_CALLS != 0 &&
            policy.priorityCallSenders == NotificationManager.Policy.PRIORITY_SENDERS_ANY
        return alert(audio.ringerMode, notifications.currentInterruptionFilter, callsFromAnyone)
    }

    /**
     * Android 12+ ignores a vibration from the background unless its usage is ringtone, alarm or communication
     * request, so the usage is set: `VibrationAttributes` from 33, `AudioAttributes` before.
     */
    @Suppress("DEPRECATION")
    private fun vibrateAsRingtone(vibrator: Vibrator) {
        val effect = VibrationEffect.createWaveform(PATTERN, 0)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            vibrator.vibrate(effect, VibrationAttributes.Builder().setUsage(VibrationAttributes.USAGE_RINGTONE).build())
        } else {
            vibrator.vibrate(
                effect,
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .build(),
            )
        }
    }

    @Suppress("DEPRECATION")
    private fun vibrator(): Vibrator? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            context.getSystemService(android.os.VibratorManager::class.java)?.defaultVibrator
        } else {
            context.getSystemService(Vibrator::class.java)
        }
}

/**
 * The ringing call on screen and on the speaker, until it is answered, declined or ends. It rings only when there is
 * a visible way to answer: the notification, or the app already on screen (its own incoming-call screen shows). With
 * neither, the call does not ring; it stays open until the caller gives up and then ends as a missed call through
 * the engine's usual path. The app is not started from the background here: neither Telecom's self-managed path
 * nor a push wake-up is a documented exemption from Android's background activity start limits.
 */
class RingingCall(
    private val context: Context,
    private val ringer: Ringer,
    private val appVisible: () -> Boolean = { appOnScreen(context) },
) {
    companion object {
        /** The app has a visible activity now. */
        fun appOnScreen(context: Context): Boolean {
            val info = android.app.ActivityManager.RunningAppProcessInfo()
            android.app.ActivityManager.getMyMemoryState(info)
            return info.importance <= android.app.ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND
        }
    }

    @Volatile private var current: String? = null

    fun show(call: CallInfo) {
        current = call.callId
        if (CallNotifications.showIncoming(context, call) || appVisible()) ringer.start()
    }

    /** Stops the ringing of [callId]; does nothing when another call is the one ringing (a late end of an older call). */
    fun dismiss(callId: String) {
        if (current != callId) return
        current = null
        ringer.stop()
        CallNotifications.cancelIncoming(context)
    }
}
