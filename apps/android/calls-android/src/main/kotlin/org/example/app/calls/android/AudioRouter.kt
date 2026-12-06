package org.example.app.calls.android

import android.media.AudioDeviceInfo

/**
 * Sends the sound of one call to the earpiece, the speaker, a wired or USB headset or a Bluetooth headset, and tells
 * the call what it really did. One instance per call, chosen the way the [CallController] is (Telecom or plain).
 * Any thread; never blocks.
 */
interface AudioRouter {
    /**
     * The call's audio starts. [onSpeaker] is told whether the sound really is on the speaker, now and each time the
     * route changes (a headset connected, a route the system picked), so the speaker button always shows the truth.
     */
    fun start(video: Boolean, onSpeaker: (Boolean) -> Unit)

    /** The user tapped the speaker button. A headset connected afterwards still takes the sound back. */
    fun setSpeaker(on: Boolean)

    /** Own video went on or off. */
    fun setVideo(on: Boolean)

    /** The call ended: give everything back. Idempotent; safe before [start]. */
    fun release()
}

/** For a controller that routes nothing (tests, the simulator). */
object NoAudioRouter : AudioRouter {
    override fun start(video: Boolean, onSpeaker: (Boolean) -> Unit) = Unit
    override fun setSpeaker(on: Boolean) = Unit
    override fun setVideo(on: Boolean) = Unit
    override fun release() = Unit
}

/**
 * The part both routers share: it keeps the [AudioRoutePlan], and calls [apply] only when the route to use changes.
 * A subclass says what the phone has ([readDevices]), how to move the sound ([apply]) and how to give it back
 * ([teardown]), and calls [devicesChanged] when the phone's outputs change.
 */
abstract class PlannedAudioRouter : AudioRouter {
    private var plan: AudioRoutePlan? = null
    private var report: ((Boolean) -> Unit)? = null
    private var applied: AudioRoute? = null

    protected abstract fun readDevices(): AudioDevices

    /** Moves the sound. Returns false when it could not be done yet (it is tried again on the next change). */
    protected abstract fun apply(route: AudioRoute): Boolean

    /** Called once from [release], after the plan is dropped. */
    protected abstract fun teardown()

    /** Called once from [start], before the first [apply]. */
    protected open fun setUp() = Unit

    /** What the call screen is told after a decision. A router that hears the real route from the system overrides this. */
    protected open fun announce(decision: RouteDecision, applied: Boolean) {
        report?.invoke(decision.isSpeakerOn)
    }

    /** True when [route] is what plays now. A router that hears the real route from the system overrides this. */
    protected open fun isApplied(route: AudioRoute): Boolean = applied == route

    /**
     * The system or the user moved the sound without this router: the last route applied no longer holds, so the
     * next decision is applied again even when it is the same as the last one (a second tap on Speaker must work).
     */
    @Synchronized
    protected fun routeMovedOutside() {
        applied = null
    }

    /** For a subclass that learns the real speaker state itself. */
    protected fun reportSpeaker(on: Boolean) {
        synchronized(this) { report?.invoke(on) }
    }

    @Synchronized
    override fun start(video: Boolean, onSpeaker: (Boolean) -> Unit) {
        if (plan != null) return
        report = onSpeaker
        applied = null
        setUp()
        plan = AudioRoutePlan.start(readDevices(), video)
        run()
    }

    @Synchronized
    override fun setSpeaker(on: Boolean) = update { it.speakerTapped(on) }

    @Synchronized
    override fun setVideo(on: Boolean) = update { it.videoChanged(on) }

    @Synchronized
    protected fun devicesChanged(now: AudioDevices) = update { it.devicesChanged(now) }

    @Synchronized
    override fun release() {
        if (plan == null) return
        plan = null
        report = null
        applied = null
        teardown()
    }

    private fun update(change: (AudioRoutePlan) -> AudioRoutePlan) {
        plan = change(plan ?: return)
        run()
    }

    private fun run() {
        val decision = plan?.decision() ?: return
        val done = if (isApplied(decision.route)) true else apply(decision.route)
        if (done) applied = decision.route
        announce(decision, done)
    }
}

/** Android's device type numbers, as the call's outputs. Pure mapping, unit-tested. */
object AudioDeviceTypes {
    /** What `AudioManager.getDevices` (outputs) or `availableCommunicationDevices` list, as call outputs. */
    fun devices(types: Collection<Int>) = AudioDevices(
        earpiece = types.any { it == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE },
        speaker = types.any { it == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER },
        wired = types.any { it in WIRED },
        bluetooth = types.any { it in BLUETOOTH_CALL },
    )

    /**
     * A headset or earbuds of any kind is connected, for the ringtone: it also counts Bluetooth music output (A2DP),
     * because earbuds that are not in a call yet show up that way.
     */
    fun headsetConnected(types: Collection<Int>): Boolean =
        types.any { it in WIRED || it in BLUETOOTH_CALL || it == AudioDeviceInfo.TYPE_BLUETOOTH_A2DP }

    fun isBluetooth(type: Int) = type in BLUETOOTH_CALL

    fun isWired(type: Int) = type in WIRED

    private val WIRED = setOf(
        AudioDeviceInfo.TYPE_WIRED_HEADSET,
        AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
        AudioDeviceInfo.TYPE_USB_HEADSET,
    )

    /** The Bluetooth outputs a call can use: classic SCO, LE audio headsets (API 31) and hearing aids (API 28). */
    private val BLUETOOTH_CALL = setOf(
        AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
        TYPE_BLE_HEADSET,
        AudioDeviceInfo.TYPE_HEARING_AID,
    )

    /** `AudioDeviceInfo.TYPE_BLE_HEADSET`, written out because it was added in API 31. */
    private const val TYPE_BLE_HEADSET = 26
}
