package org.example.app.calls.android

import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.telecom.CallAudioState
import android.telecom.CallEndpoint
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import org.example.app.calls.android.telecom.TelecomRoutes
import org.junit.Test

class AudioRoutePlanTest {
    private val phone = AudioDevices()
    private val wired = AudioDevices(wired = true)
    private val bluetooth = AudioDevices(bluetooth = true)
    private val both = AudioDevices(wired = true, bluetooth = true)

    private fun plan(d: AudioDevices = phone, video: Boolean = false) = AudioRoutePlan.start(d, video)

    private fun AudioRoutePlan.route() = decision().route

    @Test
    fun anAudioCallStartsOnTheEarpieceAndAVideoCallOnTheSpeaker() {
        assertEquals(RouteDecision(AudioRoute.Earpiece, false), plan().decision())
        assertEquals(RouteDecision(AudioRoute.Speaker, true), plan(video = true).decision())
    }

    @Test
    fun aHeadsetWinsAndBluetoothBeatsWired() {
        assertEquals(AudioRoute.Wired, plan(wired).route())
        assertEquals(AudioRoute.Bluetooth, plan(bluetooth).route())
        assertEquals(AudioRoute.Bluetooth, plan(both).route())
        assertFalse(plan(wired, video = true).decision().isSpeakerOn, "a video call does not use the speaker with a headset")
        assertFalse(plan(bluetooth, video = true).decision().isSpeakerOn)
    }

    @Test
    fun theSpeakerButtonOverridesAHeadsetAndOffGoesBack() {
        val onSpeaker = plan(wired).speakerTapped(true)
        assertEquals(RouteDecision(AudioRoute.Speaker, true), onSpeaker.decision())
        assertEquals(AudioRoute.Wired, onSpeaker.speakerTapped(false).route())
        assertEquals(AudioRoute.Earpiece, plan().speakerTapped(true).speakerTapped(false).route())
    }

    @Test
    fun connectingAHeadsetMidCallMovesTheSoundToItEvenFromTheSpeaker() {
        val p = plan().speakerTapped(true).devicesChanged(bluetooth)
        assertEquals(RouteDecision(AudioRoute.Bluetooth, false), p.decision())
        assertEquals(AudioRoute.Wired, plan(video = true).devicesChanged(wired).route())
    }

    @Test
    fun disconnectingTheHeadsetGoesToTheSpeakerWithVideoElseTheEarpiece() {
        assertEquals(AudioRoute.Speaker, plan(wired, video = true).devicesChanged(phone).route())
        assertEquals(AudioRoute.Earpiece, plan(wired).devicesChanged(phone).route())
        // Bluetooth goes, a wired headset stays: still the wired headset.
        assertEquals(AudioRoute.Wired, plan(both).devicesChanged(wired).route())
        // A headset gone while the user had chosen the speaker: the choice is cleared too.
        assertEquals(AudioRoute.Earpiece, plan(wired).speakerTapped(true).devicesChanged(phone).route())
    }

    @Test
    fun anExplicitSpeakerChoiceSurvivesUnrelatedDeviceChanges() {
        assertEquals(AudioRoute.Speaker, plan().speakerTapped(true).devicesChanged(phone.copy()).route())
    }

    @Test
    fun turningVideoOnMovesToTheSpeakerOnlyWithoutAHeadset() {
        assertEquals(AudioRoute.Speaker, plan().videoChanged(true).route())
        assertEquals(AudioRoute.Wired, plan(wired).videoChanged(true).route())
        assertEquals(AudioRoute.Bluetooth, plan(bluetooth).videoChanged(true).route())
    }

    @Test
    fun turningVideoOffKeepsTheSpeakerButAnExplicitOffWins() {
        assertEquals(AudioRoute.Speaker, plan(video = true).videoChanged(false).route())
        assertEquals(AudioRoute.Earpiece, plan(video = true).speakerTapped(false).route())
        assertEquals(AudioRoute.Earpiece, plan(video = true).speakerTapped(false).videoChanged(false).route())
        assertEquals(AudioRoute.Earpiece, plan().videoChanged(true).speakerTapped(false).route())
    }

    @Test
    fun aPhoneWithoutAnEarpieceUsesTheSpeaker() {
        val tablet = AudioDevices(earpiece = false)
        assertEquals(AudioRoute.Speaker, plan(tablet).route())
        assertEquals(AudioRoute.Wired, plan(tablet.copy(wired = true)).route())
        assertEquals(AudioRoute.Speaker, plan(tablet.copy(wired = true)).speakerTapped(true).route())
    }

    @Test
    fun theRouteReportedAsSpeakerIsOnlyTheSpeaker() {
        for (d in listOf(phone, wired, bluetooth, both)) for (v in listOf(false, true)) for (c in listOf(null, true, false)) {
            val decision = AudioRoutePlan(d, v, c).decision()
            assertEquals(decision.route == AudioRoute.Speaker, decision.isSpeakerOn)
        }
    }

    @Test
    fun deviceTypesMapToTheCallOutputs() {
        assertEquals(phone, AudioDeviceTypes.devices(listOf(AudioDeviceInfo.TYPE_BUILTIN_EARPIECE, AudioDeviceInfo.TYPE_BUILTIN_SPEAKER)))
        for (t in listOf(AudioDeviceInfo.TYPE_WIRED_HEADSET, AudioDeviceInfo.TYPE_WIRED_HEADPHONES, AudioDeviceInfo.TYPE_USB_HEADSET)) {
            assertTrue(AudioDeviceTypes.devices(listOf(t)).wired, "type $t")
        }
        for (t in listOf(AudioDeviceInfo.TYPE_BLUETOOTH_SCO, 26 /* BLE headset */, AudioDeviceInfo.TYPE_HEARING_AID)) {
            assertTrue(AudioDeviceTypes.devices(listOf(t)).bluetooth, "type $t")
        }
        // Music-only Bluetooth is not a call output, but the ringtone counts it as earbuds.
        assertFalse(AudioDeviceTypes.devices(listOf(AudioDeviceInfo.TYPE_BLUETOOTH_A2DP)).bluetooth)
        assertTrue(AudioDeviceTypes.headsetConnected(listOf(AudioDeviceInfo.TYPE_BLUETOOTH_A2DP)))
        assertFalse(AudioDeviceTypes.headsetConnected(listOf(AudioDeviceInfo.TYPE_BUILTIN_SPEAKER, AudioDeviceInfo.TYPE_BUILTIN_EARPIECE)))
    }

    @Test
    fun telecomRoutesMapBothWays() {
        for (route in AudioRoute.entries) {
            assertEquals(route, TelecomRoutes.route(TelecomRoutes.endpointType(route)))
            assertEquals(route, TelecomRoutes.routeFromMask(TelecomRoutes.mask(route)))
        }
        val mask = CallAudioState.ROUTE_EARPIECE or CallAudioState.ROUTE_SPEAKER or CallAudioState.ROUTE_BLUETOOTH
        assertEquals(AudioDevices(bluetooth = true), TelecomRoutes.devicesFromMask(mask))
        assertEquals(
            AudioDevices(earpiece = false, speaker = true, wired = true),
            TelecomRoutes.devices(listOf(CallEndpoint.TYPE_SPEAKER, CallEndpoint.TYPE_WIRED_HEADSET)),
        )
    }

    @Test
    fun theRingtonePlaysInTheHeadsetNotOnTheLoudspeakerWhenOneIsConnected() {
        assertEquals(AudioAttributes.USAGE_VOICE_COMMUNICATION_SIGNALLING, SystemRinger.ringUsage(headsetConnected = true))
        assertEquals(AudioAttributes.USAGE_NOTIFICATION_RINGTONE, SystemRinger.ringUsage(headsetConnected = false))
    }

    /** The shared router: applies a route only when it changes, reports the decision, gives up on release. */
    private class FakeRouter(var devices: AudioDevices) : PlannedAudioRouter() {
        val applied = mutableListOf<AudioRoute>()
        var torn = 0
        var failApply = false
        override fun readDevices() = devices
        override fun apply(route: AudioRoute): Boolean {
            if (failApply) return false
            applied += route
            return true
        }
        override fun teardown() { torn++ }
        fun plug(d: AudioDevices) { devices = d; devicesChanged(d) }
    }

    @Test
    fun theRouterAppliesChangesOnlyAndReportsThem() {
        val r = FakeRouter(phone)
        val shown = mutableListOf<Boolean>()
        r.start(video = false) { shown += it }
        assertEquals(listOf(AudioRoute.Earpiece), r.applied)
        r.setSpeaker(true)
        r.setSpeaker(true)
        r.plug(wired)
        r.plug(phone)
        assertEquals(listOf(AudioRoute.Earpiece, AudioRoute.Speaker, AudioRoute.Wired, AudioRoute.Earpiece), r.applied)
        assertEquals(false, shown.first())
        assertEquals(true, shown[1])
        assertEquals(false, shown.last())
        r.release()
        r.release()
        assertEquals(1, r.torn)
        r.setSpeaker(true)
        assertEquals(4, r.applied.size, "nothing is applied after release")
    }

    @Test
    fun aRouteThatCouldNotBeAppliedYetIsTriedAgain() {
        val r = FakeRouter(phone)
        r.failApply = true
        r.start(video = false) { }
        assertEquals(emptyList(), r.applied)
        r.failApply = false
        r.plug(phone)
        assertEquals(listOf(AudioRoute.Earpiece), r.applied)
    }
}
