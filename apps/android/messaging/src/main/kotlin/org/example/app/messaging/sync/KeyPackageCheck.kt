package org.example.app.messaging.sync

import org.example.app.contracts.MlsEngine
import org.example.app.core.log.AppLog
import org.example.app.core.log.LogField
import org.example.app.core.log.LogKind
import org.example.app.core.log.LogOp

/**
 * KeyPackage identities are chosen by whoever uploaded them and are not verified (a separate, pending decision). Before a
 * claimed KeyPackage is added to a group, its identity must at least read as exactly `<account>/<device>` for the account
 * and device it was claimed for. One that does not is skipped, so it never becomes a leaf that no one can place and the
 * reconcile never removes and re-adds it. This is a parse-and-match check only, not identity verification.
 *
 * An engine that cannot read a KeyPackage's identity (`keyPackageIdentity` returns null) is not blocked: the KeyPackage is
 * kept, as before this check existed. The live engine's reader has not been checked against real KeyPackage bytes (only
 * against hand-made ones), so a reader that fails on every real KeyPackage would make this check do nothing silently: each
 * unreadable KeyPackage is therefore counted in the log (`key_package_unreadable`).
 */
object KeyPackageCheck {
    /** [claimed] maps device ID to KeyPackage for [account]. Returns the ones whose identity matches `<account>/<device>`. */
    fun usable(mls: MlsEngine, account: String, claimed: Map<String, ByteArray>): Map<String, ByteArray> {
        val kept = LinkedHashMap<String, ByteArray>()
        var skipped = 0
        var unreadable = 0
        for ((device, keyPackage) in claimed) {
            val identity = mls.keyPackageIdentity(keyPackage)
            if (identity == null) unreadable += 1
            val ok = identity == null || MlsIdentity.parse(identity) == MlsIdentity(account, device)
            if (ok) kept[device] = keyPackage else skipped += 1
        }
        if (unreadable > 0) AppLog.retry(LogOp.SyncParked, LogField.reason(LogKind.KeyPackageUnreadable), LogField.n(unreadable))
        if (skipped > 0) AppLog.retry(LogOp.SyncParked, LogField.reason(LogKind.BadKeyPackage), LogField.n(skipped))
        return kept
    }
}
