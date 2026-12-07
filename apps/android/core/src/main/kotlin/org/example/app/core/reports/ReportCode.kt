package org.example.app.core.reports

/**
 * The fixed list of error codes a report may carry. A code never comes from a system or server message: a server
 * error code is mapped through [sendRejected], which only passes codes that are on the list.
 */
object ReportCode {
    const val MLS_ENGINE_UNAVAILABLE = "mls_engine_unavailable"
    const val SESSION_START_FAILED = "session_start_failed"
    const val CALL_SETUP_FAILED = "call_setup_failed"
    const val OTHER = "other"

    /** Server codes a refused send may carry (docs/protocol). */
    private val SEND_REJECTED = listOf("no_peer_device", "escrow_required", "escrow_forbidden", "bad_request", "not_found", "forbidden", "too_large", "stale_epoch", "other")

    val ALL: List<String> = listOf(MLS_ENGINE_UNAVAILABLE, SESSION_START_FAILED, CALL_SETUP_FAILED, OTHER) + SEND_REJECTED.map { "send_rejected:$it" }

    /** `send_rejected:<code>`; a server code not on the list becomes `send_rejected:other`. */
    fun sendRejected(serverCode: String?): String = "send_rejected:" + (serverCode?.takeIf { it in SEND_REJECTED } ?: "other")

    fun isKnown(code: String?): Boolean = code in ALL

    internal fun checked(code: String?): String = code?.takeIf { it in ALL } ?: OTHER
}
