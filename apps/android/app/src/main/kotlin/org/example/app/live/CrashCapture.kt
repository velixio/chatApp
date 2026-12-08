package org.example.app.live

import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.Context
import android.content.SharedPreferences
import android.os.Build
import java.io.File
import org.example.app.BuildConfig
import org.example.app.net.diagnostics.CrashLines
import org.example.app.net.diagnostics.CrashRecord
import org.example.app.net.diagnostics.ExitKind
import org.example.app.net.diagnostics.LogLine

/**
 * Crashes for our own server, independent of the opt-in external reporter. The handler writes one small record
 * (class names and frames, never the message) and lets the previous handler run; the next launch turns records and
 * system exit reasons into app log lines.
 */
object CrashCapture {
    private const val DIR = "pending-crashes"
    private const val KEY_LAST_EXIT = "crashCaptureLastExitMs"
    /** The code namespace that marks our own frames (taken from this class, not the application id). */
    private val APP_PACKAGE: String = CrashCapture::class.java.name.substringBeforeLast(".live.")
    private const val MAX_RECORDS = 5
    private const val DEDUPE_MS = 60_000L

    fun install(app: Context) {
        val dir = File(app.noBackupFilesDir, DIR)
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, error ->
            try {
                write(dir, thread, error)
            } catch (_: Throwable) {
                // never throw from the handler: the previous one must still run
            }
            previous?.uncaughtException(thread, error)
        }
    }

    private fun write(dir: File, thread: Thread, error: Throwable) {
        dir.mkdirs()
        val causes = generateSequence(error.cause) { it.cause }.take(5).map { it.javaClass.name }.toList()
        val rec = CrashRecord(
            atMs = System.currentTimeMillis(),
            appVersion = "${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE})",
            thread = thread.name,
            exceptionClass = error.javaClass.name,
            causes = causes,
            frames = error.stackTrace.take(60).map { it.toString() },
        )
        val tmp = File(dir, "crash-${rec.atMs}.tmp")
        tmp.writeText(rec.serialize())
        tmp.renameTo(File(dir, "crash-${rec.atMs}.txt"))
    }

    /** Reads and deletes pending records, and adds exit reasons newer than the last processed one. Blocking. */
    fun collect(app: Context, prefs: SharedPreferences): List<LogLine> {
        val out = mutableListOf<LogLine>()
        val dir = File(app.noBackupFilesDir, DIR)
        val files = dir.listFiles { f -> f.name.endsWith(".txt") }.orEmpty().sortedBy { it.name }
        val recordTimes = mutableListOf<Long>()
        for (f in files) {
            CrashRecord.parse(runCatching { f.readText() }.getOrDefault(""))?.let {
                if (out.size < MAX_RECORDS) out += CrashLines.fromRecord(it, APP_PACKAGE)
                recordTimes += it.atMs
            }
            f.delete()
        }
        dir.listFiles { f -> f.name.endsWith(".tmp") }?.forEach { it.delete() }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val am = app.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
            val last = prefs.getLong(KEY_LAST_EXIT, 0L)
            var newest = last
            for (info in am.getHistoricalProcessExitReasons(null, 0, 10)) {
                if (info.timestamp <= last) continue
                if (info.timestamp > newest) newest = info.timestamp
                val kind = when (info.reason) {
                    ApplicationExitInfo.REASON_CRASH -> ExitKind.Crash
                    ApplicationExitInfo.REASON_CRASH_NATIVE -> ExitKind.NativeCrash
                    ApplicationExitInfo.REASON_ANR -> ExitKind.Anr
                    else -> continue
                }
                // The handler's own record already covers a JVM crash.
                if (kind == ExitKind.Crash && recordTimes.any { kotlin.math.abs(it - info.timestamp) < DEDUPE_MS }) continue
                out += CrashLines.fromExit(kind, info.timestamp, info.description, null)
            }
            if (newest > last) prefs.edit().putLong(KEY_LAST_EXIT, newest).apply()
        }
        return out
    }
}
