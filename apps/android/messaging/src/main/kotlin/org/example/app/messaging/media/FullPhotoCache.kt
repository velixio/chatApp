package org.example.app.messaging.media

import java.io.File
import java.io.IOException
import org.example.app.core.profile.FullPhotoCachePlan

/**
 * The full-size profile photos on disk, one JPEG per (account, profile version) named `<account id>-<profile version>.jpg`,
 * in a folder under the app's private files (the app passes `media/full-profile`, so the sign-out wipe of the media
 * folder clears it). Storing a photo deletes that account's older versions, then drops the least recently viewed files
 * beyond [capBytes]. "Viewed" is the file's modification time, refreshed on every read.
 */
class FullPhotoCache(
    private val directory: File,
    private val capBytes: Long = FullPhotoCachePlan.CAP_BYTES,
    private val now: () -> Long = System::currentTimeMillis,
) {
    private val lock = Any()

    /** The cached photo, or null. Counts as a view. */
    fun data(account: String, ver: Int): ByteArray? {
        val name = FullPhotoCachePlan.fileName(account, ver) ?: return null
        synchronized(lock) {
            val file = File(directory, name)
            val bytes = try { file.takeIf { it.isFile }?.readBytes() } catch (_: IOException) { null } ?: return null
            file.setLastModified(now())
            return bytes
        }
    }

    /** Writes the photo (whole or not at all), deletes this account's older versions, then evicts over the cap. Returns whether it was written. */
    fun store(bytes: ByteArray, account: String, ver: Int): Boolean {
        val name = FullPhotoCachePlan.fileName(account, ver) ?: return false
        synchronized(lock) {
            try {
                directory.mkdirs()
                val temp = File.createTempFile("tmp-", ".part", directory)
                try {
                    temp.writeBytes(bytes)
                    val target = File(directory, name)
                    target.delete()
                    if (!temp.renameTo(target)) return false
                    target.setLastModified(now())
                } finally {
                    temp.delete()
                }
            } catch (_: IOException) {
                return false
            }
            val names = directory.list()?.toList().orEmpty()
            for (old in FullPhotoCachePlan.stale(names, account, keeping = ver)) File(directory, old).delete()
            val entries = (directory.listFiles() ?: emptyArray()).filter { FullPhotoCachePlan.parse(it.name) != null }
                .map { FullPhotoCachePlan.Entry(it.name, it.length(), it.lastModified()) }
            for (drop in FullPhotoCachePlan.evictions(entries, capBytes, keep = name)) File(directory, drop).delete()
            return true
        }
    }

    /** Removes every cached photo of [account] (the photo was removed or replaced by one without a full copy). */
    fun remove(account: String) {
        synchronized(lock) {
            directory.list()?.forEach { if (FullPhotoCachePlan.parse(it)?.first == account) File(directory, it).delete() }
        }
    }

    /** Deletes leftovers of an interrupted write. */
    fun sweep() {
        synchronized(lock) { directory.list()?.forEach { if (it.endsWith(".part")) File(directory, it).delete() } }
    }
}
