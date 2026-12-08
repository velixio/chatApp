package org.example.app

import org.example.app.net.DeviceOsHeader
import android.app.Application
import android.content.Context
import org.example.app.core.log.AppLog
import org.example.app.core.log.LogField
import org.example.app.core.log.LogOp
import org.example.app.live.AndroidLogSink
import org.example.app.live.AppLogsWiring
import org.example.app.live.DeviceMetricsWiring
import org.example.app.live.PushWiring
import org.example.app.reports.CrashReporter

/**
 * Holds the live graph for the whole process, so a push that starts a killed process reaches the same services as
 * the UI. Nothing heavy runs here: the graph, the Keystore and the native libraries load on first use.
 */
class App : Application() {
    val graph: AppGraph by lazy { AppGraph(this, sampleData = false) }

    override fun onCreate() {
        super.onCreate()
        AppLog.sink = AndroidLogSink
        AndroidLogSink.logVersion()
        logNotificationPermission()
        DeviceOsHeader.install(android.os.Build.VERSION.RELEASE, android.os.Build.MODEL)
        org.example.app.live.CrashCapture.install(this)
        CrashReporter.install(this, getSharedPreferences(SETTINGS_PREFS, Context.MODE_PRIVATE))
        PushWiring.install(this) { graph }
        val logs = AppLogsWiring.install(this, getSharedPreferences(SETTINGS_PREFS, Context.MODE_PRIVATE)) { graph }
        logs.reportEarlierCrashes()
        DeviceMetricsWiring.install(this, onCallEnd = logs::onCallEnd) { graph }
    }

    private fun logNotificationPermission() {
        val granted = android.os.Build.VERSION.SDK_INT < 33 ||
            androidx.core.content.ContextCompat.checkSelfPermission(this, "android.permission.POST_NOTIFICATIONS") == android.content.pm.PackageManager.PERMISSION_GRANTED
        AppLog.ok(LogOp.PushPermission, LogField.granted(granted))
    }

    override fun onLowMemory() {
        super.onLowMemory()
        AppLog.retry(LogOp.AppMemoryWarning)
    }

    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        if (level >= TRIM_MEMORY_RUNNING_LOW && level < TRIM_MEMORY_UI_HIDDEN) AppLog.retry(LogOp.AppMemoryWarning)
    }
}
