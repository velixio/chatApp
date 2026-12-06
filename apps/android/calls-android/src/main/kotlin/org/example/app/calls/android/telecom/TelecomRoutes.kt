package org.example.app.calls.android.telecom

import android.telecom.CallAudioState
import android.telecom.CallEndpoint
import org.example.app.calls.android.AudioDevices
import org.example.app.calls.android.AudioRoute

/** Telecom's route numbers, as [AudioRoute] and [AudioDevices]. Pure mapping, unit-tested. */
internal object TelecomRoutes {
    /** API 34 and later: from `CallEndpoint.getEndpointType`. */
    fun devices(types: Collection<Int>) = AudioDevices(
        earpiece = CallEndpoint.TYPE_EARPIECE in types,
        speaker = CallEndpoint.TYPE_SPEAKER in types,
        wired = CallEndpoint.TYPE_WIRED_HEADSET in types,
        bluetooth = CallEndpoint.TYPE_BLUETOOTH in types,
    )

    fun route(type: Int): AudioRoute? = when (type) {
        CallEndpoint.TYPE_EARPIECE -> AudioRoute.Earpiece
        CallEndpoint.TYPE_SPEAKER -> AudioRoute.Speaker
        CallEndpoint.TYPE_WIRED_HEADSET -> AudioRoute.Wired
        CallEndpoint.TYPE_BLUETOOTH -> AudioRoute.Bluetooth
        else -> null // a streaming endpoint is not one a call screen shows
    }

    fun endpointType(route: AudioRoute): Int = when (route) {
        AudioRoute.Earpiece -> CallEndpoint.TYPE_EARPIECE
        AudioRoute.Speaker -> CallEndpoint.TYPE_SPEAKER
        AudioRoute.Wired -> CallEndpoint.TYPE_WIRED_HEADSET
        AudioRoute.Bluetooth -> CallEndpoint.TYPE_BLUETOOTH
    }

    /** API 29 to 33: from `CallAudioState.getSupportedRouteMask`. */
    fun devicesFromMask(mask: Int) = AudioDevices(
        earpiece = mask and CallAudioState.ROUTE_EARPIECE != 0,
        speaker = mask and CallAudioState.ROUTE_SPEAKER != 0,
        wired = mask and CallAudioState.ROUTE_WIRED_HEADSET != 0,
        bluetooth = mask and CallAudioState.ROUTE_BLUETOOTH != 0,
    )

    /** From `CallAudioState.getRoute`: one route bit. */
    fun routeFromMask(route: Int): AudioRoute? = when (route) {
        CallAudioState.ROUTE_EARPIECE -> AudioRoute.Earpiece
        CallAudioState.ROUTE_SPEAKER -> AudioRoute.Speaker
        CallAudioState.ROUTE_WIRED_HEADSET -> AudioRoute.Wired
        CallAudioState.ROUTE_BLUETOOTH -> AudioRoute.Bluetooth
        else -> null
    }

    fun mask(route: AudioRoute): Int = when (route) {
        AudioRoute.Earpiece -> CallAudioState.ROUTE_EARPIECE
        AudioRoute.Speaker -> CallAudioState.ROUTE_SPEAKER
        AudioRoute.Wired -> CallAudioState.ROUTE_WIRED_HEADSET
        AudioRoute.Bluetooth -> CallAudioState.ROUTE_BLUETOOTH
    }
}
