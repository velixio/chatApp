package org.example.app.live

import android.os.Build
import android.os.Process
import android.os.SystemClock
import android.util.Log
import android.view.View
import org.example.app.BuildConfig
import org.example.app.core.log.AppLog
import org.example.app.core.log.LogField
import org.example.app.core.log.LogKind
import org.example.app.core.log.LogLevel
import org.example.app.core.log.LogOp
import org.example.app.core.log.LogSink

/**
 * Writes the app's events through android.util.Log with tag `Yapp.<area>` (spec 2026-12-08-app-logging-coverage). The
 * upload reads the app's own logcat, so these lines reach the server with it.
 */
object AndroidLogSink : LogSink {
    override fun write(level: LogLevel, tag: String, line: String) {
        when (level) {
            LogLevel.Info -> Log.i(tag, line)
            LogLevel.Warn -> Log.w(tag, line)
            LogLevel.Error -> Log.e(tag, line)
        }
    }

    @Volatile private var firstActivityLogged = false

    /** Once per launch: version and OS. */
    fun logVersion() {
        AppLog.ok(LogOp.AppVersion, LogField.build(BuildConfig.VERSION_CODE), LogField.sdk(Build.VERSION.SDK_INT))
    }

    /** `app.launch` with the time from process start to the first drawn frame; cold for the first activity of the process. */
    fun logFirstScreen(decor: View, newInstance: Boolean) {
        val cold = !firstActivityLogged && newInstance
        firstActivityLogged = true
        decor.post {
            val sinceStart = SystemClock.elapsedRealtime() - Process.getStartElapsedRealtime()
            AppLog.ok(LogOp.AppLaunch, LogField.kind(if (cold) LogKind.Cold else LogKind.Warm), LogField.ms(sinceStart))
        }
    }
}
