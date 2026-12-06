package org.example.app.calls.android.telecom

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.annotation.RequiresApi
import org.example.app.calls.android.AudioDeviceTypes
import org.example.app.calls.android.AudioDevices
import org.example.app.calls.android.AudioRoute
import org.example.app.calls.android.PlannedAudioRouter
import org.example.app.calls.android.RouteDecision

/**
 * Call audio without Telecom (the plain controller). Nothing else sets the audio mode or the route here, so this
 * does, for the life of the call:
 *  - the audio mode is `MODE_IN_COMMUNICATION` (the phone then treats the sound as a call: echo cancelling, the
 *    call volume, Bluetooth in call mode), and the old mode and speaker setting are put back at the end;
 *  - audio focus for voice communication is held, so music pauses, and given back at the end;
 *  - an [AudioDeviceCallback] follows headsets being connected and disconnected.
 *
 * Moving the sound depends on the Android version:
 *  - API 31 and later: `setCommunicationDevice` picks the exact output (earpiece, speaker, wired or USB headset,
 *    Bluetooth headset) from `availableCommunicationDevices`, and `clearCommunicationDevice` lets go. The system
 *    sets up Bluetooth call audio itself; no SCO calls are needed.
 *  - API 29 and 30 (the app's minimum is 29): `isSpeakerphoneOn` for the speaker, and `startBluetoothSco` /
 *    `stopBluetoothSco` for Bluetooth. A wired headset needs nothing: with the speaker off the phone sends call
 *    audio to a plugged-in headset by itself.
 *
 * Uses only `MODIFY_AUDIO_SETTINGS` (a normal permission, declared in this module). `BLUETOOTH_CONNECT` (API 31 and later) is what apps usually ask for to list and
 * pick Bluetooth devices; the audio calls used here are not documented as needing it, but that is not confirmed on
 * a real phone.
 */
class PlainAudioRouter(context: Context) : PlannedAudioRouter() {
    private val audio = context.applicationContext.getSystemService(AudioManager::class.java)
    private val main = Handler(Looper.getMainLooper())

    private var savedMode = AudioManager.MODE_NORMAL
    private var savedSpeakerphone = false
    private var focus: AudioFocusRequest? = null
    private var bluetoothSco = false
    private var announcedSpeaker: Boolean? = null

    private val deviceCallback = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>) = devicesChanged(readDevices())
        override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>) = devicesChanged(readDevices())
    }

    private val communicationListener: AudioManager.OnCommunicationDeviceChangedListener? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            AudioManager.OnCommunicationDeviceChangedListener { device ->
                // The system (or the user, from the system's sound output chooser) moved the sound: show it.
                routeMovedOutside()
                synchronized(this@PlainAudioRouter) { announcedSpeaker = null }
                reportSpeaker(device?.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER)
            }
        } else {
            null
        }

    override fun setUp() {
        savedMode = audio.mode
        @Suppress("DEPRECATION")
        savedSpeakerphone = audio.isSpeakerphoneOn
        audio.mode = AudioManager.MODE_IN_COMMUNICATION
        val request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build(),
            )
            .setOnAudioFocusChangeListener { }
            .build()
        audio.requestAudioFocus(request)
        focus = request
        audio.registerAudioDeviceCallback(deviceCallback, main)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            audio.addOnCommunicationDeviceChangedListener(main.asExecutor(), communicationListener!!)
        }
    }

    override fun readDevices(): AudioDevices {
        val types = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            audio.availableCommunicationDevices.map { it.type }
        } else {
            audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS).map { it.type }
        }
        return AudioDeviceTypes.devices(types)
    }

    override fun apply(route: AudioRoute): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) applyWithCommunicationDevice(route) else applyWithSpeakerphone(route)
        return true
    }

    /** API 31 and later: pick the output by type from the devices the system offers for calls. */
    @RequiresApi(Build.VERSION_CODES.S)
    private fun applyWithCommunicationDevice(route: AudioRoute) {
        val device = audio.availableCommunicationDevices.firstOrNull { matches(route, it.type) }
        if (device == null) audio.clearCommunicationDevice() else audio.setCommunicationDevice(device)
    }

    /** API 29 and 30: the speaker flag, and Bluetooth call audio started and stopped by hand. */
    @Suppress("DEPRECATION")
    private fun applyWithSpeakerphone(route: AudioRoute) {
        if (route == AudioRoute.Bluetooth) {
            audio.isSpeakerphoneOn = false
            if (!bluetoothSco) {
                audio.startBluetoothSco()
                bluetoothSco = true
            }
            audio.isBluetoothScoOn = true
        } else {
            if (bluetoothSco) {
                audio.isBluetoothScoOn = false
                audio.stopBluetoothSco()
                bluetoothSco = false
            }
            audio.isSpeakerphoneOn = route == AudioRoute.Speaker
        }
    }

    /** API 29 and 30: stop Bluetooth call audio if it was started, and put the speaker flag back as it was. */
    @Suppress("DEPRECATION")
    private fun restoreSpeakerphone() {
        if (bluetoothSco) {
            audio.isBluetoothScoOn = false
            audio.stopBluetoothSco()
        }
        audio.isSpeakerphoneOn = savedSpeakerphone
    }

    private fun matches(route: AudioRoute, type: Int): Boolean = when (route) {
        AudioRoute.Earpiece -> type == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE
        AudioRoute.Speaker -> type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
        AudioRoute.Wired -> AudioDeviceTypes.isWired(type)
        AudioRoute.Bluetooth -> AudioDeviceTypes.isBluetooth(type)
    }

    override fun announce(decision: RouteDecision, applied: Boolean) {
        // Once per change: the system's own listener may report the same thing.
        if (announcedSpeaker == decision.isSpeakerOn) return
        announcedSpeaker = decision.isSpeakerOn
        super.announce(decision, applied)
    }

    override fun teardown() {
        audio.unregisterAudioDeviceCallback(deviceCallback)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            audio.removeOnCommunicationDeviceChangedListener(communicationListener!!)
            audio.clearCommunicationDevice()
        } else {
            restoreSpeakerphone()
        }
        bluetoothSco = false
        announcedSpeaker = null
        focus?.let { audio.abandonAudioFocusRequest(it) }
        focus = null
        audio.mode = savedMode
    }

    private fun Handler.asExecutor() = java.util.concurrent.Executor { post(it) }
}
