package org.example.app.reports

import android.content.Context
import android.content.SharedPreferences
import java.io.File
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.example.app.BuildConfig
import org.example.app.core.reports.ReportDSN
import org.example.app.core.reports.ReportEnvelope
import org.example.app.core.reports.ReportEvent
import org.example.app.core.reports.ReportFrame
import org.example.app.core.reports.ReportQueue
import org.example.app.core.reports.ReportRateLimit

/**
 * Crash and error reports (plans/2026-12-07-crash-reports.md, part C). Nothing is active unless the build has a valid
 * address ([available]) and the person turned the switch on. What a report may hold is fixed by [ReportEvent]: an
 * exception's message is never read.
 */
object CrashReporter {
    private const val DIR = "crash-reports"
    /** The app's code package (this object's package without `.reports`), for marking frames as the app's own. */
    private val APP_PACKAGE: String = CrashReporter::class.java.name.substringBeforeLast(".reports.")

    private val dsn: ReportDSN? = ReportDSN.parse(BuildConfig.CRASH_REPORT_DSN)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val client by lazy { OkHttpClient.Builder().callTimeout(15, TimeUnit.SECONDS).followRedirects(false).followSslRedirects(false).build() }
    private val sendLock = Any()
    private val limit = ReportRateLimit()

    @Volatile private var queue: ReportQueue? = null
    @Volatile private var prefs: SharedPreferences? = null

    /** Whether this build has an address at all; the Settings switch is shown only then. */
    val available: Boolean get() = dsn != null

    private val enabled: Boolean get() = dsn != null && prefs?.let { org.example.app.ui.settings.SettingsStore.storedCrashReports(it) } == true

    /** Called once from `Application.onCreate`: installs the crash handler and sends what an earlier run left. */
    fun install(app: Context, settingsPrefs: SharedPreferences) {
        if (dsn == null) return
        prefs = settingsPrefs
        queue = ReportQueue(File(app.filesDir, DIR))
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, error ->
            try {
                if (enabled) store(crashEvent(error))
            } catch (_: Throwable) {
                // the handler must never throw: the previous handler still has to run
            }
            previous?.uncaughtException(thread, error)
        }
        if (enabled) scope.launch { sendPending() } else queue?.clear()
    }

    /** Records an error with a fixed [code] from [ReportCode]. A no-op when reporting is off. */
    fun report(code: String) {
        if (!enabled || !limit.allow(code)) return
        try {
            val event = ReportEvent.error(ReportEvent.newId(), System.currentTimeMillis(), code, BuildConfig.VERSION_NAME, BuildConfig.VERSION_CODE.toString(), android.os.Build.VERSION.RELEASE, android.os.Build.MODEL, BuildConfig.DEBUG)
            store(event)
            // One attempt now for this report only; older queued reports wait for the next launch.
            scope.launch { sendOne(event.eventId) }
        } catch (_: Exception) {
        }
    }

    /** The switch was turned off: queued reports are deleted. */
    fun deleteQueue() { queue?.clear() }

    private fun crashEvent(error: Throwable): ReportEvent {
        // The outermost exception only: its type and frames, never the message or the causes.
        val frames = error.stackTrace.reversed().map { e ->
            ReportFrame.of(e.className, e.methodName, e.fileName, e.lineNumber, e.className.startsWith(APP_PACKAGE))
        }
        return ReportEvent.crash(
            ReportEvent.newId(), System.currentTimeMillis(), error.javaClass.name, frames,
            BuildConfig.VERSION_NAME, BuildConfig.VERSION_CODE.toString(), android.os.Build.VERSION.RELEASE, android.os.Build.MODEL, BuildConfig.DEBUG,
        )
    }

    private fun store(event: ReportEvent) {
        val now = System.currentTimeMillis()
        queue?.add(event.eventId, event.timeMillis, ReportEnvelope.encode(event, now))
    }

    /** One try for every queued report; a failed one stays for the next launch, then goes. Never throws. */
    private fun sendPending() {
        val target = dsn ?: return
        val q = queue ?: return
        synchronized(sendLock) {
            try {
                q.prune(System.currentTimeMillis())
                for (entry in q.entries()) {
                    if (!enabled) return
                    val body = q.read(entry)
                    if (body == null) { q.remove(entry); continue }
                    if (post(target, body)) q.remove(entry) else q.failed(entry)
                }
            } catch (_: Exception) {
            }
        }
    }

    private fun sendOne(eventId: String) {
        val target = dsn ?: return
        val q = queue ?: return
        synchronized(sendLock) {
            try {
                if (!enabled) return
                val entry = q.entries().firstOrNull { it.file.name.contains("_${eventId}_") } ?: return
                val body = q.read(entry)
                if (body == null) q.remove(entry) else if (post(target, body)) q.remove(entry) else q.failed(entry)
            } catch (_: Exception) {
            }
        }
    }

    private fun post(target: ReportDSN, body: String): Boolean = try {
        val request = Request.Builder()
            .url(target.endpoint)
            .header("X-Sentry-Auth", target.authHeader)
            .post(body.toByteArray(Charsets.UTF_8).toRequestBody(ReportDSN.CONTENT_TYPE.toMediaType()))
            .build()
        client.newCall(request).execute().use { it.isSuccessful }
    } catch (_: Exception) {
        false
    }
}
