package org.example.app.core.reports

/**
 * The address crash and error reports go to: `https://<key>@<host>/<project>` (plans/2026-12-07-crash-reports.md).
 * Only that exact shape is accepted: https, a key, no password, a host (with an optional port), a numeric project,
 * no query, no fragment, nothing after the project.
 */
class ReportDSN private constructor(val key: String, val host: String, val project: String) {
    /** `POST` target of an envelope. */
    val endpoint: String get() = "https://$host/api/$project/envelope/"

    /** Value of the `X-Sentry-Auth` header. */
    val authHeader: String get() = "Sentry sentry_version=7, sentry_key=$key, sentry_client=app-reporter/1"

    companion object {
        const val CONTENT_TYPE = "application/x-sentry-envelope"
        private val SHAPE = Regex("^https://([A-Za-z0-9]{1,128})@([A-Za-z0-9](?:[A-Za-z0-9.-]{0,251}[A-Za-z0-9])?(?::[0-9]{1,5})?)/([0-9]{1,18})$")

        /** The parsed address, or null when [text] is blank or not exactly the accepted shape. */
        fun parse(text: String?): ReportDSN? {
            val m = SHAPE.matchEntire(text?.trim().orEmpty()) ?: return null
            return ReportDSN(m.groupValues[1], m.groupValues[2], m.groupValues[3])
        }
    }
}
