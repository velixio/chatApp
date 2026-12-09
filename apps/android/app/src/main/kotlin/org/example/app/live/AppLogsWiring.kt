package org.example.app.live

import org.example.app.core.log.AppLog
import org.example.app.core.log.LogField
import org.example.app.core.log.LogOp
import android.app.Activity
import android.app.Application
import android.content.SharedPreferences
import android.os.Build
import android.os.Bundle
import android.os.Process
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.example.app.AppGraph
import org.example.app.BuildConfig
import org.example.app.contracts.ServerException
import org.example.app.net.api.AppLogsApi
import org.example.app.net.diagnostics.AppLogsPolicy
import org.example.app.net.diagnostics.DeviceInfo

private const val KEY_LAST_UPLOADED = "appLogsLastUploadedMs"

/**
 * App logs upload (spec 2026-12-08-app-logs-upload). Reads the app process's own logcat lines off the main thread and
 * feeds [AppLogsPolicy], which decides what is kept and when it is sent. Nothing runs at install except registering
 * lifecycle callbacks.
 */
class AppLogsWiring private constructor(
    private val app: Application,
    private val prefs: SharedPreferences,
    private val graph: () -> AppGraph,
) {
    private val policy = AppLogsPolicy(lastUploadedMs = prefs.getLong(KEY_LAST_UPLOADED, 0L))
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val uploading = Mutex()
    private val lock = Any()
    private var started = 0
    private var tickJob: Job? = null
    private var callEndJob: Job? = null

    private fun install() {
        app.registerActivityLifecycleCallbacks(object : Application.ActivityLifecycleCallbacks {
            override fun onActivityStarted(activity: Activity) {
                if (synchronized(lock) { ++started == 1 }) onForeground()
            }

            override fun onActivityStopped(activity: Activity) {
                if (synchronized(lock) { --started == 0 }) onBackground()
            }

            override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) {}
            override fun onActivityResumed(activity: Activity) {}
            override fun onActivityPaused(activity: Activity) {}
            override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) {}
            override fun onActivityDestroyed(activity: Activity) {}
        })
    }

    /** Next launch: queue the crashes an earlier run left and flush them (spec: crashes reach our server). */
    fun reportEarlierCrashes() {
        scope.launch {
            try {
                val lines = withContext(Dispatchers.IO) { CrashCapture.collect(app, prefs) }
                if (lines.isNotEmpty()) {
                    policy.enqueue(lines)
                    upload(AppLogsPolicy.Trigger.Background)
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                AppLog.fail(LogOp.AppTask, LogField.err(e))
            }
        }
    }

    private fun onForeground() {
        AppLog.ok(LogOp.AppForeground)
        tickJob?.cancel()
        tickJob = scope.launch {
            while (true) {
                upload(AppLogsPolicy.Trigger.Foreground)
                delay(AppLogsPolicy.FOREGROUND_MS)
            }
        }
    }

    private fun onBackground() {
        AppLog.ok(LogOp.AppBackground)
        tickJob?.cancel()
        tickJob = null
        scope.launch { upload(AppLogsPolicy.Trigger.Background) }
    }

    /** Called when a call ends (from the same call watch as device metrics): upload 10 seconds later. */
    fun onCallEnd() {
        callEndJob?.cancel()
        callEndJob = scope.launch {
            delay(AppLogsPolicy.CALL_END_DELAY_MS)
            upload(AppLogsPolicy.Trigger.CallEnd)
        }
    }

    /** `logcat -d -v epoch,uid --pid=<own pid>`: allowed for an app's own process, no permission. Blocking: call off the main thread. */
    private fun readLogcat(): List<String> {
        val proc = ProcessBuilder("logcat", "-d", "-v", "epoch,uid", "--pid=${Process.myPid()}")
            .redirectErrorStream(true)
            .start()
        try {
            return proc.inputStream.bufferedReader().use { it.readLines() }
        } finally {
            proc.destroy()
        }
    }

    private suspend fun upload(trigger: AppLogsPolicy.Trigger) {
        uploading.withLock {
            try {
                val raw = withContext(Dispatchers.IO) { readLogcat() }
                policy.collect(raw)
                if (!policy.uploadDue(trigger)) return
                val client = graph().openSession()?.client ?: return
                CallRecordsOutbox.flush(app, client) // call records that did not go out at the call's end
                val api = AppLogsApi(client)
                val info = DeviceInfo(Build.MODEL, Build.VERSION.RELEASE, BuildConfig.VERSION_NAME, BuildConfig.VERSION_CODE.toString())
                while (true) {
                    val batch = policy.nextBatch()
                    if (batch.isEmpty()) return
                    try {
                        api.upload(policy.body(info, batch))
                    } catch (e: ServerException) {
                        // A rejected body (400, 413) would be rejected again: drop it. Anything else stays queued.
                        if (e.status != 400 && e.status != 413) {
                            policy.uploadFailed()
                            return
                        }
                    }
                    policy.uploaded(batch)
                    prefs.edit().putLong(KEY_LAST_UPLOADED, policy.lastUploadedMs).apply()
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                policy.uploadFailed()
                AppLog.fail(LogOp.AppTask, LogField.err(e))
            }
        }
    }

    companion object {
        fun install(app: Application, prefs: SharedPreferences, graph: () -> AppGraph): AppLogsWiring =
            AppLogsWiring(app, prefs, graph).also { it.install() }
    }
}
