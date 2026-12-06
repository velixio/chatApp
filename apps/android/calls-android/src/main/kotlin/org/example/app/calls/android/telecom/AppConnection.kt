package org.example.app.calls.android.telecom

import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.OutcomeReceiver
import android.telecom.CallAudioState
import android.telecom.CallEndpoint
import android.telecom.CallEndpointException
import android.telecom.Connection
import android.telecom.DisconnectCause
import android.telecom.TelecomManager
import android.telecom.VideoProfile
import java.util.concurrent.ConcurrentHashMap
import androidx.annotation.RequiresApi
import org.example.app.calls.android.AudioDevices
import org.example.app.calls.android.AudioRoute
import org.example.app.calls.android.CallExtras
import org.example.app.calls.android.CallInfo
import org.example.app.calls.android.CallsRuntime
import org.example.app.calls.android.IncomingCallActivity
import org.example.app.core.calls.CallEndReason

/**
 * One call in Telecom. Telecom's requests (answer from a headset or watch, reject, disconnect) go to the engine;
 * the engine's results come back through [TelecomCallController]. Being self-managed, it shows its own UI.
 */
class AppConnection(private val context: Context, val call: CallInfo) : Connection(), TelecomAudioPort {
    init {
        connectionProperties = PROPERTY_SELF_MANAGED
        connectionCapabilities = CAPABILITY_MUTE
        audioModeIsVoip = true
        setAddress(Uri.fromParts(PhoneAccounts.SCHEME, call.contact.id, null), TelecomManager.PRESENTATION_ALLOWED)
        setCallerDisplayName(CallExtras.displayName(context, call), TelecomManager.PRESENTATION_ALLOWED)
        videoState = if (call.video) VideoProfile.STATE_BIDIRECTIONAL else VideoProfile.STATE_AUDIO_ONLY
    }

    /** Self-managed: the app shows the ringing call and rings, with no foreground service until it is answered. */
    override fun onShowIncomingCallUi() {
        AppConnections.showIncomingUi?.invoke(call)
    }

    override fun onAnswer() = answer(call.video)

    override fun onAnswer(videoState: Int) = answer(call.video && VideoProfile.isVideo(videoState))

    /** Without the microphone the call is not answered here: the app's call screen opens and asks first. */
    private fun answer(video: Boolean) {
        val mic = context.checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) == android.content.pm.PackageManager.PERMISSION_GRANTED
        if (IncomingCallActivity.answersWithoutAsking(mic)) CallsRuntime.engine?.answer(video)
        else context.startActivity(IncomingCallActivity.intent(context, IncomingCallActivity.ACTION_OPEN, call))
    }

    override fun onReject() {
        CallsRuntime.engine?.decline()
    }

    override fun onDisconnect() {
        CallsRuntime.engine?.hangUp()
    }

    override fun onAbort() {
        CallsRuntime.engine?.hangUp()
    }

    // Audio routes. Telecom tells the connection which outputs exist and which one is in use; the call's
    // [TelecomAudioRouter] (if the call already started its audio) is told at once, else it reads these when it starts.

    @Volatile var availableDevices = AudioDevices()
        private set
    @Volatile var currentRoute: AudioRoute? = null
        private set
    @Volatile private var endpoints: List<CallEndpoint> = emptyList()

    /** API 34 and later: the outputs Telecom offers changed (a headset or earbuds connected or disconnected). */
    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    override fun onAvailableCallEndpointsChanged(availableEndpoints: List<CallEndpoint>) {
        endpoints = availableEndpoints
        availableDevices = TelecomRoutes.devices(availableEndpoints.map { it.endpointType })
        notifyRouter()
    }

    /** API 34 and later: the output in use changed. */
    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    override fun onCallEndpointChanged(endpoint: CallEndpoint) {
        currentRoute = TelecomRoutes.route(endpoint.endpointType)
        notifyRouter()
    }

    /** API 29 to 33 (and still called after, but then the endpoint callbacks above are the ones used). */
    @Suppress("OVERRIDE_DEPRECATION", "DEPRECATION")
    override fun onCallAudioStateChanged(state: CallAudioState?) {
        if (state == null || Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) return
        availableDevices = TelecomRoutes.devicesFromMask(state.supportedRouteMask)
        currentRoute = TelecomRoutes.routeFromMask(state.route)
        notifyRouter()
    }

    private fun notifyRouter() {
        AppConnections.routers[call.callId]?.onTelecomState(availableDevices, currentRoute)
    }

    @Suppress("DEPRECATION")
    override fun requestRoute(route: AudioRoute): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            val type = TelecomRoutes.endpointType(route)
            val endpoint = endpoints.firstOrNull { it.endpointType == type } ?: return false
            requestCallEndpointChange(
                endpoint,
                java.util.concurrent.Executor { it.run() },
                object : OutcomeReceiver<Void, CallEndpointException> {
                    override fun onResult(result: Void?) = Unit

                    // Refused: the screen goes back to the route that is really in use.
                    override fun onError(error: CallEndpointException) = notifyRouter()
                },
            )
        } else {
            setAudioRoute(TelecomRoutes.mask(route))
        }
        return true
    }

    /** The engine ended the call. */
    fun end(reason: CallEndReason) {
        setDisconnected(DisconnectCause(cause(reason)))
        destroy()
    }

    private fun cause(reason: CallEndReason): Int = when (reason) {
        CallEndReason.HungUp -> DisconnectCause.LOCAL
        CallEndReason.Declined -> DisconnectCause.REJECTED
        CallEndReason.Missed -> DisconnectCause.MISSED
        CallEndReason.AnsweredElsewhere -> DisconnectCause.ANSWERED_ELSEWHERE
        CallEndReason.ConnectionLost, CallEndReason.Failed, CallEndReason.Unavailable, CallEndReason.AccountSuspended -> DisconnectCause.ERROR
    }
}

/**
 * The live connections by call ID, and the calls the engine already ended. `addNewIncomingCall` and `placeCall`
 * are asynchronous: a call can end before Telecom creates its connection, which must then fail, not ring or dial
 * forever.
 */
internal object AppConnections {
    private const val MAX_ENDED = 64
    private val byCall = ConcurrentHashMap<String, AppConnection>()
    private val ended = LinkedHashSet<String>()

    /** Set by [TelecomCallController]: shows the ringing call. */
    @Volatile var showIncomingUi: ((CallInfo) -> Unit)? = null

    fun markEnded(callId: String) = synchronized(ended) {
        ended += callId
        if (ended.size > MAX_ENDED) ended.remove(ended.first())
    }

    fun isEnded(callId: String): Boolean = synchronized(ended) { callId in ended }

    /** The call's audio router, while its audio runs. */
    val routers = ConcurrentHashMap<String, TelecomAudioRouter>()

    fun put(connection: AppConnection) {
        byCall[connection.call.callId] = connection
        routers[connection.call.callId]?.bind(connection)
    }

    operator fun get(callId: String): AppConnection? = byCall[callId]

    fun remove(callId: String): AppConnection? = byCall.remove(callId)
}
