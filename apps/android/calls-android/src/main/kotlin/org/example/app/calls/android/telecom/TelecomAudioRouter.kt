package org.example.app.calls.android.telecom

import org.example.app.calls.android.AudioDevices
import org.example.app.calls.android.AudioRoute
import org.example.app.calls.android.PlannedAudioRouter
import org.example.app.calls.android.RouteDecision

/** What [TelecomAudioRouter] asks of the call's Telecom connection. */
interface TelecomAudioPort {
    /** Asks Telecom to move the sound. False when Telecom offers no such output (yet). */
    fun requestRoute(route: AudioRoute): Boolean
}

/**
 * Call audio through Telecom. Telecom owns the audio of a call it knows (it sets the audio mode and audio focus, and
 * drives Bluetooth), so this never touches `AudioManager`; it only asks the call's connection for a route:
 *  - API 34 and later: `Connection.requestCallEndpointChange` with an endpoint from `onAvailableCallEndpointsChanged`;
 *    the answer arrives in `onCallEndpointChanged`.
 *  - API 29 to 33: `Connection.setAudioRoute`; the answer arrives in `onCallAudioStateChanged`.
 * [AppConnection] turns both into [onTelecomState]. What the call screen shows is the route Telecom reports back,
 * never the one asked for.
 *
 * Telecom creates the connection a moment after the call is placed or answered, so this may start before the
 * connection exists: it then waits, and [bind] hands it over.
 */
internal class TelecomAudioRouter(private val callId: String) : PlannedAudioRouter() {
    private var port: TelecomAudioPort? = null
    private var devices = AudioDevices()
    private var actual: AudioRoute? = null

    @Synchronized
    fun bind(connection: AppConnection) {
        port = connection
        onTelecomState(connection.availableDevices, connection.currentRoute)
    }

    /** Telecom's outputs or the active output changed. */
    @Synchronized
    fun onTelecomState(available: AudioDevices, route: AudioRoute?) {
        devices = available
        actual = route
        devicesChanged(available)
        // The speaker button shows what Telecom really did.
        if (route != null) reportSpeaker(route == AudioRoute.Speaker)
    }

    override fun setUp() {
        AppConnections.routers[callId] = this
        AppConnections[callId]?.let {
            port = it
            devices = it.availableDevices
            actual = it.currentRoute
        }
    }

    override fun readDevices(): AudioDevices = devices

    /** Telecom reports the real route; a request it refused, or a route the user picked elsewhere, is not "applied". */
    override fun isApplied(route: AudioRoute): Boolean = actual == route

    override fun apply(route: AudioRoute): Boolean {
        if (actual == route) return true
        return port?.requestRoute(route) == true
    }

    /** Nothing is announced from the decision: [onTelecomState] reports the real route. */
    override fun announce(decision: RouteDecision, applied: Boolean) {
        if (actual == decision.route) reportSpeaker(decision.isSpeakerOn)
    }

    override fun teardown() {
        AppConnections.routers.remove(callId, this)
        port = null
    }
}
