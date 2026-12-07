package org.example.app.core.reports

/** `crash` (an uncaught exception) or `error` (a fixed code from [ReportCode]). */
enum class ReportKind(val wire: String) { Crash("crash"), Error("error") }

/** One stack frame: names of code only. [filename] is a base name, never a path. [lineno] 0 means unknown. */
class ReportFrame private constructor(val module: String, val function: String, val filename: String, val lineno: Int, val inApp: Boolean) {
    companion object {
        /** Cuts every text to what a code symbol can hold; a path is reduced to its base name. */
        fun of(module: String?, function: String?, filename: String?, lineno: Int, inApp: Boolean) = ReportFrame(
            ReportText.symbol(module), ReportText.symbol(function), ReportText.baseName(filename), if (lineno in 0..9_999_999) lineno else 0, inApp,
        )
    }
}

/**
 * Everything a report may say (the allow-list). Built only through [crash] and [error], which cut each field to a
 * safe shape. There is no field for a message, a path, an ID, a name or a log line.
 */
class ReportEvent private constructor(
    val eventId: String,
    /** Milliseconds since the epoch, rounded down to the minute. */
    val timeMillis: Long,
    val kind: ReportKind,
    /** The fixed code of an error report; the exception type of a crash. */
    val code: String,
    /** The exception type of a crash; the code again for an error report. */
    val exceptionType: String,
    /** Oldest first; the crash site is last. */
    val frames: List<ReportFrame>,
    val appVersion: String,
    val build: String,
    val osVersion: String,
    val deviceModel: String,
    val debug: Boolean,
) {
    companion object {
        const val PLATFORM = "android"
        const val MAX_FRAMES = 64

        /** A new random report ID: 32 lowercase hex digits. */
        fun newId(random: kotlin.random.Random = kotlin.random.Random.Default): String =
            ByteArray(16).also { random.nextBytes(it) }.joinToString("") { "%02x".format(it.toInt() and 0xff) }

        fun roundToMinute(millis: Long): Long = millis - Math.floorMod(millis, 60_000L)

        /** [exceptionType] is the class name of the outermost exception; its message is never an input. [frames] oldest first. */
        fun crash(
            id: String, nowMillis: Long, exceptionType: String?, frames: List<ReportFrame>,
            appVersion: String?, build: String?, osVersion: String?, deviceModel: String?, debug: Boolean,
        ): ReportEvent {
            val type = ReportText.symbol(exceptionType)
            return ReportEvent(
                ReportText.id(id), roundToMinute(nowMillis), ReportKind.Crash, type, type, frames.takeLast(MAX_FRAMES),
                ReportText.version(appVersion), ReportText.version(build), ReportText.version(osVersion), ReportText.device(deviceModel), debug,
            )
        }

        /** [code] must be known to [ReportCode]; an unknown one is sent as [ReportCode.OTHER]. */
        fun error(
            id: String, nowMillis: Long, code: String, appVersion: String?, build: String?, osVersion: String?, deviceModel: String?, debug: Boolean,
        ): ReportEvent = ReportEvent(
            ReportText.id(id), roundToMinute(nowMillis), ReportKind.Error, ReportCode.checked(code), ReportCode.checked(code), emptyList(),
            ReportText.version(appVersion), ReportText.version(build), ReportText.version(osVersion), ReportText.device(deviceModel), debug,
        )
    }
}

/** Cuts free text to the characters a code symbol, a version or a device model can hold. */
internal object ReportText {
    private fun clean(text: String?, allowed: Regex, max: Int, empty: String) =
        text.orEmpty().filter { allowed.matches(it.toString()) }.take(max).ifEmpty { empty }

    private val SYMBOL = Regex("[A-Za-z0-9_.$<>-]")
    private val VERSION = Regex("[A-Za-z0-9._+-]")
    private val DEVICE = Regex("[A-Za-z0-9 ._-]")
    private val HEX = Regex("[0-9a-f]")

    fun symbol(text: String?) = clean(text, SYMBOL, 200, "unknown")
    fun version(text: String?) = clean(text, VERSION, 32, "unknown")
    fun device(text: String?) = clean(text, DEVICE, 64, "unknown")
    fun id(text: String?) = text.orEmpty().takeIf { it.length == 32 && it.all { c -> HEX.matches(c.toString()) } } ?: "0".repeat(32)

    /** The part after the last `/` or `\`, cut to symbol characters. */
    fun baseName(path: String?): String = clean(path.orEmpty().substringAfterLast('/').substringAfterLast('\\'), SYMBOL, 100, "unknown")
}
