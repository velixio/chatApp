package org.example.app.core.reports

/** Error reports per app launch: one per code, five in all. Crashes are not limited by this. */
class ReportRateLimit {
    private val seen = mutableSetOf<String>()

    /** `true` when an error with this code may be sent now; counts it. */
    @Synchronized
    fun allow(code: String): Boolean = seen.size < MAX_PER_LAUNCH && seen.add(code)

    companion object {
        const val MAX_PER_LAUNCH = 5
    }
}
