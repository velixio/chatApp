package org.example.app.core.reports

import java.io.File

/**
 * The reports waiting to be sent, one file each in [dir] (the app's own storage): at most [MAX_REPORTS], each at most
 * [MAX_BYTES], deleted after sending or after [MAX_AGE_MS]. A report gets one attempt and one retry at the next launch,
 * then it is dropped. File name: `<minute>_<eventId>_<attempts>.report`; the content is the encoded envelope.
 */
class ReportQueue(private val dir: File) {
    class Entry(val file: File, val createdAtMillis: Long, val attempts: Int)

    /** Stores [envelope] unless it is too big. The oldest reports go when the queue is full. Returns whether it was stored. */
    @Synchronized
    fun add(eventId: String, createdAtMillis: Long, envelope: String): Boolean {
        val bytes = envelope.toByteArray(Charsets.UTF_8)
        if (bytes.size > MAX_BYTES || !ID.matches(eventId)) return false
        dir.mkdirs()
        prune(createdAtMillis)
        val entries = entries()
        for (old in entries.take((entries.size - (MAX_REPORTS - 1)).coerceAtLeast(0))) old.file.delete()
        File(dir, "${createdAtMillis / 60_000L}_${eventId}_0.report").writeBytes(bytes)
        return true
    }

    /** The queued reports, oldest first. */
    @Synchronized
    fun entries(): List<Entry> = dir.listFiles().orEmpty().mapNotNull { parse(it) }.sortedBy { it.createdAtMillis }

    fun read(entry: Entry): String? = try { entry.file.readText(Charsets.UTF_8) } catch (_: Exception) { null }

    /** Deletes what is older than [MAX_AGE_MS] and every file that is not a report of this queue. */
    @Synchronized
    fun prune(nowMillis: Long) {
        for (file in dir.listFiles().orEmpty()) {
            val e = parse(file)
            if (e == null || nowMillis - e.createdAtMillis > MAX_AGE_MS || file.length() > MAX_BYTES) file.delete()
        }
    }

    @Synchronized
    fun remove(entry: Entry) { entry.file.delete() }

    /** A failed attempt: counts it, or drops the report when it has had its attempt and its retry. */
    @Synchronized
    fun failed(entry: Entry) {
        if (entry.attempts + 1 >= MAX_ATTEMPTS) entry.file.delete()
        else entry.file.renameTo(File(dir, "${entry.createdAtMillis / 60_000L}_${entry.file.name.split('_')[1]}_${entry.attempts + 1}.report"))
    }

    /** Deletes every queued report (the switch was turned off). */
    @Synchronized
    fun clear() { dir.listFiles().orEmpty().forEach { it.delete() } }

    private fun parse(file: File): Entry? {
        val m = NAME.matchEntire(file.name) ?: return null
        val minute = m.groupValues[1].toLongOrNull() ?: return null
        return Entry(file, minute * 60_000L, m.groupValues[3].toInt())
    }

    companion object {
        const val MAX_REPORTS = 20
        const val MAX_BYTES = 64 * 1024
        const val MAX_AGE_MS = 7L * 24 * 60 * 60 * 1000
        /** One attempt and one retry. */
        const val MAX_ATTEMPTS = 2
        private val ID = Regex("[0-9a-f]{32}")
        private val NAME = Regex("([0-9]{1,12})_([0-9a-f]{32})_([0-9])\\.report")
    }
}
