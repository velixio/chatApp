package org.example.app.core.profile

import org.example.app.core.people.JpegFrame

/**
 * Where to fetch, and how to open, the full-size copy of a profile photo (the optional `full` field of the profile
 * message): `{"id", "key" (base64, 32 bytes), "sha256" (hex of the ciphertext), "size" (ciphertext bytes), "w", "h"}`.
 * The server only holds the ciphertext; the key travels inside the end-to-end encrypted message.
 */
class FullPhotoRef(val id: String, val key: ByteArray, val sha256: String, val size: Int, val w: Int, val h: Int) {
    /**
     * An id that is safe as a path part (1 to 128 letters, digits, `_` or `-`), a 32-byte key, a 64-digit lower-case
     * hex digest, a positive size within [MAX_CIPHER_BYTES] and a picture size from 1 up to [MAX_SIDE].
     */
    val isValid: Boolean
        get() = ID.matches(id) && key.size == 32 && HEX64.matches(sha256) && size in 1..MAX_CIPHER_BYTES && w in 1..MAX_SIDE && h in 1..MAX_SIDE

    /** The digest as bytes, or null when [sha256] is not 64 hex digits. */
    val digest: ByteArray?
        get() = if (HEX64.matches(sha256)) ByteArray(32) { sha256.substring(it * 2, it * 2 + 2).toInt(16).toByte() } else null

    override fun equals(other: Any?) = other is FullPhotoRef && id == other.id && key.contentEquals(other.key) &&
        sha256 == other.sha256 && size == other.size && w == other.w && h == other.h

    override fun hashCode() = id.hashCode() * 31 + sha256.hashCode()

    companion object {
        /** The photo's 1,000,000 bytes plus a 16-byte tag per 65,536-byte chunk (1,000,256). */
        const val MAX_CIPHER_BYTES = FullPhotoSizing.MAX_BYTES + 16 * ((FullPhotoSizing.MAX_BYTES + 65_535) / 65_536)
        const val MAX_SIDE = 4_096
        private val ID = Regex("[A-Za-z0-9_-]{1,128}")
        private val HEX64 = Regex("[0-9a-f]{64}")

        fun hex(digest: ByteArray): String = digest.joinToString("") { "%02x".format(it) }
    }
}

/** The full-size copy of one person's current photo: which account, which profile version it belongs to, and where it is. */
class FullPhotoSource(val account: String, val ver: Int, val ref: FullPhotoRef) {
    override fun equals(other: Any?) = other is FullPhotoSource && account == other.account && ver == other.ver && ref == other.ref
    override fun hashCode() = account.hashCode() * 31 + ver
}

/**
 * How the full-size copy of the own photo is made: longest side 1,600 px, JPEG quality 85, at most 1,000,000 bytes.
 * Quality goes down first (85, 75, 65, 55, 45), then the picture gets smaller (1,280, 1,024, 800) and starts again at 75.
 */
object FullPhotoSizing {
    const val MAX_BYTES = 1_000_000
    val QUALITIES: List<Int> = listOf(85, 75, 65, 55, 45)
    val SIDES: List<Int> = listOf(1_600, 1_280, 1_024, 800)
    const val RETRY_QUALITY = 75

    data class Attempt(val side: Int, val quality: Int)

    sealed interface Decision {
        data object Accept : Decision
        data class Retry(val next: Attempt) : Decision
        data object GiveUp : Decision
    }

    val first = Attempt(SIDES.first(), QUALITIES.first())

    /** The pixel size of a picture scaled so its longest side is [longest]; never larger than the original. */
    fun fit(width: Int, height: Int, longest: Int): Pair<Int, Int>? {
        if (width <= 0 || height <= 0 || longest <= 0) return null
        val big = maxOf(width, height)
        if (big <= longest) return width to height
        val scale = longest.toDouble() / big
        return maxOf(1, Math.round(width * scale).toInt()) to maxOf(1, Math.round(height * scale).toInt())
    }

    fun decision(after: Attempt, bytes: Int): Decision {
        if (bytes <= 0) return Decision.GiveUp
        if (bytes <= MAX_BYTES) return Decision.Accept
        QUALITIES.firstOrNull { it < after.quality }?.let { return Decision.Retry(Attempt(after.side, it)) }
        SIDES.firstOrNull { it < after.side }?.let { return Decision.Retry(Attempt(it, RETRY_QUALITY)) }
        return Decision.GiveUp
    }
}

/**
 * The decisions of the full-photo cache: file names (`<account id>-<profile version>.jpg`), which older files to delete
 * when a newer version arrives, and which to drop when the cache is over its cap (least recently viewed first).
 */
object FullPhotoCachePlan {
    const val CAP_BYTES = 200L * 1024 * 1024
    private val SAFE = Regex("[A-Za-z0-9_-]{1,128}")

    class Entry(val name: String, val bytes: Long, val lastViewed: Long)

    /** Null when the account ID is not safe in a file name (letters, digits, `_`, `-`) or the version is below 1. */
    fun fileName(account: String, ver: Int): String? = if (ver >= 1 && SAFE.matches(account)) "$account-$ver.jpg" else null

    fun parse(name: String): Pair<String, Int>? {
        if (!name.endsWith(".jpg")) return null
        val stem = name.dropLast(4)
        val dash = stem.lastIndexOf('-')
        if (dash < 0) return null
        val ver = stem.substring(dash + 1).toIntOrNull() ?: return null
        val account = stem.substring(0, dash)
        return if (fileName(account, ver) == name) account to ver else null
    }

    /** The files of [account] with a version below [keeping]. */
    fun stale(existing: List<String>, account: String, keeping: Int): List<String> =
        existing.filter { n -> parse(n)?.let { it.first == account && it.second < keeping } == true }

    /** The files to drop so the rest fit in [cap]: least recently viewed first, the file named [keep] never. */
    fun evictions(entries: List<Entry>, cap: Long = CAP_BYTES, keep: String? = null): List<String> {
        var total = entries.sumOf { it.bytes }
        val dropped = ArrayList<String>()
        for (e in entries.sortedWith(compareBy<Entry> { it.lastViewed }.thenBy { it.name })) {
            if (total <= cap) break
            if (e.name == keep) continue
            dropped += e.name
            total -= e.bytes
        }
        return dropped
    }
}

/**
 * The pixel size check made before a full-size photo is decoded (a small file can still expand to a huge bitmap): each
 * side at most 4,096 px and equal to what the profile said, read from the JPEG frame header.
 */
object FullPhotoPixels {
    const val MAX_SIDE = 4_096

    fun isAcceptable(jpeg: ByteArray, ref: FullPhotoRef): Boolean {
        val (w, h) = JpegFrame.dimensions(jpeg) ?: return false
        return w in 1..MAX_SIDE && h in 1..MAX_SIDE && w == ref.w && h == ref.h
    }
}
