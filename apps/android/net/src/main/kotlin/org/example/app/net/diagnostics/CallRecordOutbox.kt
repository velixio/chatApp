package org.example.app.net.diagnostics

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import org.example.app.contracts.ServerException

/** Where the unsent records live between runs (a small app file). */
interface CallRecordStore {
    fun read(): String?
    fun write(text: String)
}

/**
 * Call quality records waiting to be sent (spec 2026-12-08-call-quality-record): at most [cap], the oldest dropped first.
 * A record the server refuses as `bad_request` (status 400) is dropped, never retried; any other failure keeps it for
 * the next flush. Only call records are in the file: they hold no peer, call ID, chat or address.
 */
class CallRecordOutbox(private val store: CallRecordStore, private val cap: Int = CAP) {
    private val lock = Mutex()
    private val items: ArrayList<JsonObject> = load()

    @Synchronized
    fun pending(): List<JsonObject> = items.toList()

    @Synchronized
    fun add(record: JsonObject) {
        items += record
        while (items.size > cap) items.removeAt(0)
        save()
    }

    /** Queues [record] and sends everything waiting, oldest first. [onDropped] gets the status of a refused record. */
    suspend fun submit(record: JsonObject, upload: suspend (JsonObject) -> Unit, onDropped: (Int) -> Unit) {
        add(record)
        flush(upload, onDropped)
    }

    /** Sends the waiting records, oldest first. The first failure that is not a refusal stops the run. */
    suspend fun flush(upload: suspend (JsonObject) -> Unit, onDropped: (Int) -> Unit) {
        lock.withLock {
            while (true) {
                val next = pending().firstOrNull() ?: return
                try {
                    upload(next)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: ServerException) {
                    if (!refused(e.status)) return
                    onDropped(e.status)
                } catch (_: Exception) {
                    return
                }
                remove(next)
            }
        }
    }

    /** Empties the queue (sign-out): nothing unsent may reach the next account. */
    @Synchronized
    fun clear() {
        items.clear()
        save()
    }

    @Synchronized
    private fun remove(record: JsonObject) {
        items.remove(record)
        save()
    }

    private fun load(): ArrayList<JsonObject> = try {
        val parsed = store.read()?.let { Json.parseToJsonElement(it) } as? JsonArray
        ArrayList(parsed.orEmpty().filterIsInstance<JsonObject>().takeLast(cap))
    } catch (_: Exception) {
        ArrayList()
    }

    private fun save() {
        try {
            store.write(JsonArray(items).toString())
        } catch (_: Exception) {
            // The file is a best-effort copy; the call itself never depends on it.
        }
    }

    companion object {
        const val CAP = 20

        /** A 4xx other than 401, 408 and 429 will be refused again: drop it so one bad record cannot block the queue. */
        fun refused(status: Int): Boolean = status in 400..499 && status != 401 && status != 408 && status != 429
    }
}
