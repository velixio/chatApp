package org.example.app.ui.settings

import android.content.SharedPreferences
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.example.app.core.calls.DataMode
import org.example.app.core.calls.ModePreference
import org.example.app.core.lock.AppLockPolicy
import org.example.app.core.notify.NotificationPreview
import org.example.app.core.settings.AutoDownloadSettings
import org.example.app.core.settings.CallSettings
import org.example.app.core.settings.DownloadScope
import org.example.app.core.settings.IPHiding
import org.example.app.core.settings.NoiseSuppression
import org.example.app.core.settings.UserSettings
import org.example.app.ui.lock.LockSwitch
import org.example.app.ui.theme.Appearance
import org.json.JSONObject

/**
 * The user's settings: loaded from [prefs] when made and saved on every [update], so they survive a restart. Stored
 * data is read field by field: a missing key or a value this version does not know gives that field's value from
 * [initial] and keeps the rest. Data that is not JSON at all gives [initial]. Without [prefs] (sample data, tests)
 * the settings live in memory only.
 */
class SettingsStore(
    private val prefs: SharedPreferences? = null,
    initial: UserSettings = UserSettings(),
    /** Kept equal to the app lock setting for code that must not block (see [LockSwitch]). Only the live store passes one. */
    private val lockSwitch: LockSwitch? = null,
) {
    private val state = MutableStateFlow(prefs?.let { load(it, initial) } ?: initial)

    init {
        lockSwitch?.set(state.value.appLock)
        // One-time reset of the call data defaults: write the migrated blob (with its marker) so it is not redone.
        if (prefs != null && storedNeedsCallDefaultsReset(prefs)) save(prefs, state.value)
    }
    val settings: StateFlow<UserSettings> = state.asStateFlow()

    private val appearanceState = MutableStateFlow(Appearance.fromName(prefs?.getString(APPEARANCE_KEY, null)))

    /** Light, dark or follow the phone. A device choice: it is kept when the account is reset. */
    val appearance: StateFlow<Appearance> = appearanceState.asStateFlow()

    @Synchronized
    fun setAppearance(choice: Appearance) {
        appearanceState.value = choice
        prefs?.edit()?.putString(APPEARANCE_KEY, choice.name)?.apply()
    }

    private val crashReportsState = MutableStateFlow(prefs?.let { storedCrashReports(it) } ?: false)

    /** "Send crash reports" (off by default). A device choice like [appearance]: it is kept when the account is reset. */
    val crashReports: StateFlow<Boolean> = crashReportsState.asStateFlow()

    @Synchronized
    fun setCrashReports(on: Boolean) {
        crashReportsState.value = on
        prefs?.edit()?.putBoolean(CRASH_REPORTS_KEY, on)?.apply()
    }

    private val previewState = MutableStateFlow(prefs?.let { storedNotificationPreview(it) } ?: NotificationPreview.Full)

    /** "Show in notifications". Per device and not synced, so it is kept when the account is reset. */
    val notificationPreview: StateFlow<NotificationPreview> = previewState.asStateFlow()

    @Synchronized
    fun setNotificationPreview(choice: NotificationPreview) {
        previewState.value = choice
        prefs?.edit()?.putString(NOTIFICATION_PREVIEW_KEY, choice.key)?.apply()
    }

    private var epoch = 0L

    /** Counts [reset]s. Work that outlives a reset (a save in flight) carries the value it started under. */
    val generation: Long @Synchronized get() = epoch

    /**
     * Applies [change]. With [startedUnder] (the [generation] read before the work began) the update is dropped when a
     * [reset] happened since: a late result must not write the old account's value into the new account's settings.
     */
    @Synchronized
    fun update(startedUnder: Long? = null, change: (UserSettings) -> UserSettings) {
        if (startedUnder != null && startedUnder != epoch) return
        val next = change(state.value)
        state.value = next
        lockSwitch?.set(next.appLock)
        prefs?.let { save(it, next) }
    }

    /** Forgets everything stored and starts again from [initial]: the next account must not inherit these settings. */
    @Synchronized
    fun reset(initial: UserSettings) {
        epoch++
        state.value = initial
        lockSwitch?.set(initial.appLock)
        prefs?.edit()?.remove(KEY)?.commit()
    }

    companion object {
        private const val KEY = "settings"
        private const val CALL_DEFAULTS_KEY = "callDefaults"

        /** Version of the call data defaults. A stored blob with a lower (or no) marker gets them once; a later choice is kept. */
        const val CALL_DEFAULTS_VERSION = 2

        /** True when a stored blob predates [CALL_DEFAULTS_VERSION]: its mobile limit and video-off values were not chosen under the current defaults. */
        internal fun needsCallDefaultsReset(o: JSONObject): Boolean =
            ((if (o.has(CALL_DEFAULTS_KEY)) o.opt(CALL_DEFAULTS_KEY) else null) as? Int ?: 0) < CALL_DEFAULTS_VERSION

        private fun storedNeedsCallDefaultsReset(prefs: SharedPreferences): Boolean = try {
            prefs.getString(KEY, null)?.let { needsCallDefaultsReset(JSONObject(it)) } ?: false
        } catch (_: Exception) { false }
        private const val APPEARANCE_KEY = "appearance"
        private const val CRASH_REPORTS_KEY = "crashReports"
        const val NOTIFICATION_PREVIEW_KEY = "notificationPreview"

        /** The stored "Show in notifications" choice; Full when nothing (or nothing known) is stored. */
        fun storedNotificationPreview(prefs: SharedPreferences): NotificationPreview =
            NotificationPreview.fromKey(try { prefs.getString(NOTIFICATION_PREVIEW_KEY, null) } catch (_: Exception) { null })

        /** The stored "Send crash reports" switch without making a store (the crash handler reads it); false when nothing is stored. */
        fun storedCrashReports(prefs: SharedPreferences): Boolean = try { prefs.getBoolean(CRASH_REPORTS_KEY, false) } catch (_: Exception) { false }

        /** The stored appearance without making a store (read before the first frame). */
        fun storedAppearance(prefs: SharedPreferences): Appearance = Appearance.fromName(prefs.getString(APPEARANCE_KEY, null))

        /** The stored app lock setting without making a store: false when nothing (or nothing readable) is stored. May read the disk. */
        fun storedAppLock(prefs: SharedPreferences): Boolean = load(prefs, UserSettings())?.appLock ?: false

        private fun load(prefs: SharedPreferences, initial: UserSettings): UserSettings? = try {
            prefs.getString(KEY, null)?.let { decode(JSONObject(it), initial) }
        } catch (_: Exception) {
            null // not JSON, or the wrong type under the key
        }

        private fun save(prefs: SharedPreferences, s: UserSettings) {
            prefs.edit().putString(KEY, encode(s).toString()).apply()
        }

        private fun encode(s: UserSettings) = JSONObject()
            .put("callDataMode", when (val m = s.call.callDataMode) { ModePreference.Auto -> "Auto"; is ModePreference.Fixed -> m.mode.name })
            .put(CALL_DEFAULTS_KEY, CALL_DEFAULTS_VERSION)
            .put("mobileDataLimit", s.call.mobileDataLimit.name)
            .put("videoOffOnMobile", s.call.videoOffOnMobile)
            .put("onWiFi", s.autoDownload.onWiFi.name)
            .put("onMobile", s.autoDownload.onMobile.name)
            .put("voiceAlways", s.autoDownload.voiceAlways)
            .put("ipHiding", s.ipHiding.name)
            .put("findByEmail", s.findByEmail)
            .put("readReceipts", s.readReceipts)
            .put("linkPreviews", s.linkPreviews)
            .put("typingIndicator", s.typingIndicator)
            .put("onlineAndLastSeen", s.onlineAndLastSeen)
            .put("noiseSuppression", s.noiseSuppression.name)
            .put("showVideoBeforeAnswering", s.showVideoBeforeAnswering)
            .put("appLock", s.appLock)
            .put("lockAfterSeconds", s.lockAfterSeconds)

        private fun decode(o: JSONObject, d: UserSettings): UserSettings {
            fun bool(key: String, default: Boolean): Boolean = (if (o.has(key)) o.opt(key) else null) as? Boolean ?: default
            fun text(key: String): String? = (if (o.has(key)) o.opt(key) else null) as? String
            fun scope(key: String, default: DownloadScope) = text(key)?.let { v -> DownloadScope.entries.firstOrNull { it.name == v } } ?: default
            fun mode(key: String, default: DataMode) = text(key)?.let { v -> DataMode.entries.firstOrNull { it.name == v } } ?: default
            val callMode = text("callDataMode")?.let { v ->
                if (v == "Auto") ModePreference.Auto else DataMode.entries.firstOrNull { it.name == v }?.let { ModePreference.Fixed(it) }
            } ?: d.call.callDataMode
            // The one-time reset moves only the two old defaults (Data saver, video off); anything else stored was a choice.
            val reset = needsCallDefaultsReset(o)
            val fresh = CallSettings()
            val storedLimit = mode("mobileDataLimit", d.call.mobileDataLimit)
            val storedVideoOff = bool("videoOffOnMobile", d.call.videoOffOnMobile)
            return d.copy(
                call = CallSettings(
                    callMode,
                    if (reset && storedLimit == DataMode.DataSaver) fresh.mobileDataLimit else storedLimit,
                    if (reset && storedVideoOff) fresh.videoOffOnMobile else storedVideoOff,
                ),
                autoDownload = AutoDownloadSettings(
                    scope("onWiFi", d.autoDownload.onWiFi), scope("onMobile", d.autoDownload.onMobile), bool("voiceAlways", d.autoDownload.voiceAlways),
                ),
                ipHiding = text("ipHiding")?.let { v -> IPHiding.entries.firstOrNull { it.name == v } } ?: d.ipHiding,
                findByEmail = bool("findByEmail", d.findByEmail),
                readReceipts = bool("readReceipts", d.readReceipts),
                linkPreviews = bool("linkPreviews", d.linkPreviews),
                typingIndicator = bool("typingIndicator", d.typingIndicator),
                onlineAndLastSeen = bool("onlineAndLastSeen", d.onlineAndLastSeen),
                noiseSuppression = text("noiseSuppression")?.let { v -> NoiseSuppression.entries.firstOrNull { it.name == v } } ?: d.noiseSuppression,
                showVideoBeforeAnswering = bool("showVideoBeforeAnswering", d.showVideoBeforeAnswering),
                appLock = bool("appLock", d.appLock),
                lockAfterSeconds = AppLockPolicy.validDelay((if (o.has("lockAfterSeconds")) o.opt("lockAfterSeconds") else null).let { (it as? Int) ?: d.lockAfterSeconds }),
            )
        }
    }
}
