package org.example.app.net.account

import kotlinx.coroutines.CancellationException
import org.example.app.contracts.ServerException
import org.example.app.core.account.AccountError
import org.example.app.core.log.AppLog
import org.example.app.core.log.LogField
import org.example.app.core.log.LogOp

/** Server error codes (server design section 7) as [AccountError]. */
internal object AccountErrors {
    fun map(e: ServerException, link: Boolean = false, signup: Boolean = false): AccountError = if (e.suspended) AccountError.Suspended else when (e.code) {
        "account_suspended" -> AccountError.Suspended
        "invite_required" -> AccountError.InviteRequired
        "invite_invalid" -> AccountError.InviteInvalid
        "username_taken" -> AccountError.UsernameTaken
        "invalid_username" -> AccountError.InvalidUsername
        "invalid_email" -> AccountError.InvalidEmail
        "code_invalid" -> AccountError.CodeInvalid
        "expired" -> if (signup) AccountError.SignupExpired else if (link) AccountError.LinkExpired else AccountError.CodeExpired
        "forbidden", "not_found" -> if (signup) AccountError.SignupExpired else if (link) AccountError.LinkExpired else AccountError.Server
        "rate_limited" -> AccountError.TooManyAttempts(e.retryAfter)
        "network" -> AccountError.Network
        else -> AccountError.Server
    }
}

/**
 * Runs [block] and throws only [AccountError] (or coroutine cancellation). A storage failure such as
 * `SecretStoreUnavailable` is [AccountError.Server]: it never signs anyone out and creates nothing.
 */
internal suspend inline fun <T> accountCall(link: Boolean = false, signup: Boolean = false, op: LogOp? = null, block: () -> T): T {
    val startedAt = if (op != null) System.currentTimeMillis() else 0L
    try {
        val result = block()
        if (op != null) AppLog.ok(op, LogField.ms(System.currentTimeMillis() - startedAt))
        return result
    } catch (e: CancellationException) {
        throw e
    } catch (e: AccountError) {
        if (op != null) AppLog.fail(op, LogField.ms(System.currentTimeMillis() - startedAt), LogField.err(e))
        throw e
    } catch (e: ServerException) {
        if (op != null) AppLog.fail(op, LogField.ms(System.currentTimeMillis() - startedAt), LogField.code(e.status))
        throw AccountErrors.map(e, link, signup)
    } catch (e: Exception) {
        if (op != null) AppLog.fail(op, LogField.ms(System.currentTimeMillis() - startedAt), LogField.err(e))
        throw AccountError.Server
    }
}
