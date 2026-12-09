package org.example.app.calls.android

import android.content.Context
import android.media.AudioAttributes
import android.app.NotificationManager
import android.media.AudioManager
import android.os.VibrationAttributes
import android.os.VibratorManager
import androidx.test.core.app.ApplicationProvider
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/** Android 12+ drops a background vibration unless its usage is ringtone, alarm or communication request. */
@RunWith(RobolectricTestRunner::class)
class RingerVibrationTest {
    private val context: Context = ApplicationProvider.getApplicationContext()

    private fun vibrateRinger() {
        context.getSystemService(AudioManager::class.java).ringerMode = AudioManager.RINGER_MODE_VIBRATE
        // Robolectric has no notification policy until one is set.
        val notifications = context.getSystemService(NotificationManager::class.java)
        shadowOf(notifications).setNotificationPolicyAccessGranted(true)
        notifications.notificationPolicy = NotificationManager.Policy(0, 0, 0)
        SystemRinger(context).start()
    }

    private fun shadow() = shadowOf(
        if (android.os.Build.VERSION.SDK_INT >= 31) context.getSystemService(VibratorManager::class.java).defaultVibrator
        else context.getSystemService(android.os.Vibrator::class.java),
    )

    @Test
    @Config(sdk = [34])
    fun vibratesAsARingtoneFromAndroid13() {
        vibrateRinger()
        assertTrue(shadow().isVibrating)
        val attributes = assertNotNull(shadow().vibrationAttributesFromLastVibration as VibrationAttributes?)
        assertEquals(VibrationAttributes.USAGE_RINGTONE, attributes.usage)
    }

    @Test
    @Config(sdk = [30])
    fun vibratesWithRingtoneAudioAttributesBeforeAndroid13() {
        vibrateRinger()
        assertTrue(shadow().isVibrating)
        assertEquals(AudioAttributes.USAGE_NOTIFICATION_RINGTONE, assertNotNull(shadow().audioAttributesFromLastVibration).usage)
    }
}
