package org.example.app.messaging.sync

/**
 * An MLS member identity read strictly: `<accountId>/<deviceId>`, exactly one `/`, both parts 1-128 characters of
 * `A-Z a-z 0-9 _ -` (account IDs are UUIDs, device IDs are generated IDs). The engine accepts any 1-255 bytes as an
 * identity, so a member can name itself `/<someAccount>` or `a/b/c`; such a string is never read as any account.
 */
data class MlsIdentity(val accountId: String, val deviceId: String) {
    companion object {
        private val PART = Regex("[A-Za-z0-9_-]{1,128}")

        /** Null for anything that is not exactly `<account>/<device>`. */
        fun parse(identity: String): MlsIdentity? {
            val slash = identity.indexOf('/')
            if (slash <= 0 || slash != identity.lastIndexOf('/')) return null
            val account = identity.substring(0, slash)
            val device = identity.substring(slash + 1)
            if (!PART.matches(account) || !PART.matches(device)) return null
            return MlsIdentity(account, device)
        }

        /** The account of a valid identity, else null. */
        fun accountOf(identity: String): String? = parse(identity)?.accountId

        /** The device of a valid identity, else null. */
        fun deviceOf(identity: String): String? = parse(identity)?.deviceId
    }
}
