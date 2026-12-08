package org.example.app.net.diagnostics

/**
 * A crash written synchronously by the uncaught-exception handler and read on the next launch. Holds the exception
 * class names and stack frames only: never the exception message, which may contain user data.
 */
data class CrashRecord(
    val atMs: Long,
    val appVersion: String,
    val thread: String,
    val exceptionClass: String,
    val causes: List<String>,
    val frames: List<String>,
) {
    /** Line based: `key=value` header lines, a blank line, then one frame per line. */
    fun serialize(): String = buildString {
        append("v1\n")
        append("at=").append(atMs).append('\n')
        append("version=").append(clean(appVersion)).append('\n')
        append("thread=").append(clean(thread)).append('\n')
        append("class=").append(clean(exceptionClass)).append('\n')
        for (c in causes) append("cause=").append(clean(c)).append('\n')
        append('\n')
        for (f in frames) append(clean(f)).append('\n')
    }

    companion object {
        private fun clean(s: String) = s.replace('\n', ' ').replace('\r', ' ')

        fun parse(text: String): CrashRecord? {
            val lines = text.lines()
            if (lines.firstOrNull() != "v1") return null
            val blank = lines.indexOf("")
            if (blank < 0) return null
            var at: Long? = null
            var version: String? = null
            var thread: String? = null
            var cls: String? = null
            val causes = mutableListOf<String>()
            for (l in lines.subList(1, blank)) {
                val k = l.substringBefore('=', "")
                val v = l.substringAfter('=', "")
                when (k) {
                    "at" -> at = v.toLongOrNull()
                    "version" -> version = v
                    "thread" -> thread = v
                    "class" -> cls = v
                    "cause" -> causes += v
                }
            }
            val frames = lines.drop(blank + 1).filter { it.isNotEmpty() }
            return CrashRecord(at ?: return null, version ?: return null, thread ?: return null, cls ?: return null, causes, frames)
        }
    }
}

enum class ExitKind { Crash, NativeCrash, Anr }

/** Turns crash records and system exit reasons into the log lines the app logs uploader sends. No Android types. */
object CrashLines {
    const val MAX_MSG = 30_000
    const val CAT = "app.crash"

    fun fromRecord(r: CrashRecord, appPackage: String): LogLine {
        val top = r.frames.firstOrNull { it.startsWith("$appPackage.") } ?: r.frames.firstOrNull()
        val sig = if (top == null) r.exceptionClass else "${r.exceptionClass} · $top"
        val msg = buildString {
            append(sig).append('\n')
            append("version ").append(r.appVersion).append(", thread ").append(r.thread).append('\n')
            for (c in r.causes) append("caused by ").append(c).append('\n')
            for (f in r.frames) append("  at ").append(f).append('\n')
        }
        return LogLine(r.atMs, "crash", CAT, msg.trimEnd().take(MAX_MSG))
    }

    /** [description] and [trace] come from `ApplicationExitInfo`; either may be absent. */
    fun fromExit(kind: ExitKind, atMs: Long, description: String?, trace: String?): LogLine {
        val d = description?.lineSequence()?.firstOrNull()?.trim().orEmpty()
        val (level, sig) = when (kind) {
            ExitKind.NativeCrash -> "crash" to if (d.isEmpty()) "SIGNAL/native crash" else "SIGNAL/native crash · $d"
            ExitKind.Anr -> "fault" to if (d.isEmpty()) "ANR" else "ANR · $d"
            ExitKind.Crash -> "crash" to if (d.isEmpty()) "JVM crash" else "JVM crash · $d"
        }
        val msg = if (trace.isNullOrBlank()) sig else "$sig\n${trace.trim()}"
        return LogLine(atMs, level, CAT, msg.take(MAX_MSG))
    }
}
