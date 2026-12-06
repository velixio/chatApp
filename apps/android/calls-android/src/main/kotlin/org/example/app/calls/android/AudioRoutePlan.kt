package org.example.app.calls.android

/** Where the sound of a call can go. */
enum class AudioRoute { Earpiece, Speaker, Wired, Bluetooth }

/** The outputs the phone has right now. [wired] is a wired or USB headset or headphones. */
data class AudioDevices(
    val earpiece: Boolean = true,
    val speaker: Boolean = true,
    val wired: Boolean = false,
    val bluetooth: Boolean = false,
) {
    val hasHeadset: Boolean get() = wired || bluetooth
}

/** What to play the call on, and what the call screen's speaker button shows. */
data class RouteDecision(val route: AudioRoute, val isSpeakerOn: Boolean)

/**
 * Which output a call uses. Pure: no Android types, so every rule is unit-tested. Each event returns the next plan;
 * [decision] is the answer.
 *
 * The rules, best first:
 *  1. A Bluetooth headset, then a wired or USB headset, unless the user tapped Speaker.
 *  2. The speaker, when the user tapped it, or when video is on and no headset is connected.
 *  3. The earpiece (the speaker on a device that has none).
 *
 * [speakerChoice] is what the user asked for: true (Speaker), false (not the speaker), or null (nothing asked, so
 * video decides). Plugging a headset in, or taking the last one out, clears it: the sound then follows the rules
 * again, which moves it to the headset on connect and back to the speaker (video) or earpiece on disconnect.
 */
data class AudioRoutePlan(
    val devices: AudioDevices,
    val videoOn: Boolean,
    val speakerChoice: Boolean? = null,
) {
    companion object {
        /** The call's audio starts (answered or placed). */
        fun start(devices: AudioDevices, videoOn: Boolean) = AudioRoutePlan(devices, videoOn)
    }

    fun decision(): RouteDecision {
        val headset = when {
            devices.bluetooth -> AudioRoute.Bluetooth
            devices.wired -> AudioRoute.Wired
            else -> null
        }
        val wantsSpeaker = speakerChoice ?: (videoOn && headset == null)
        val route = when {
            wantsSpeaker && devices.speaker -> AudioRoute.Speaker
            headset != null -> headset
            devices.earpiece -> AudioRoute.Earpiece
            else -> AudioRoute.Speaker
        }
        return RouteDecision(route, isSpeakerOn = route == AudioRoute.Speaker)
    }

    /** A device was connected or disconnected. */
    fun devicesChanged(now: AudioDevices): AudioRoutePlan {
        val gained = (now.bluetooth && !devices.bluetooth) || (now.wired && !devices.wired)
        val lostLast = devices.hasHeadset && !now.hasHeadset
        return copy(devices = now, speakerChoice = if (gained || lostLast) null else speakerChoice)
    }

    /** The user tapped the speaker button. */
    fun speakerTapped(on: Boolean) = copy(speakerChoice = on)

    /**
     * Own video went on or off. Turning video off while the sound is on the speaker keeps it there (the user was
     * already hearing it that way); only an explicit choice or a headset moves it.
     */
    fun videoChanged(on: Boolean): AudioRoutePlan {
        val keepSpeaker = !on && videoOn && decision().route == AudioRoute.Speaker
        return copy(videoOn = on, speakerChoice = if (keepSpeaker) true else speakerChoice)
    }
}
