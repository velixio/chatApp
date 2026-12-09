package org.example.app.live

import android.content.Context
import java.io.File
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import org.example.app.calls.quality.CallQualityRecord
import org.example.app.core.log.AppLog
import org.example.app.core.log.LogField
import org.example.app.core.log.LogOp
import org.example.app.net.ServerClient
import org.example.app.net.api.CallRecordsApi
import org.example.app.net.diagnostics.CallRecordOutbox
import org.example.app.net.diagnostics.CallRecordStore

/**
 * Sends each call's quality record when the call ends and keeps up to 20 unsent ones in `call_records.json` (app
 * files), to go out with the next call or the next log upload (spec 2026-12-08-call-quality-record). A record the
 * server refuses is dropped and logged as `calls.record fail code=...`.
 */
object CallRecordsOutbox {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private var outbox: CallRecordOutbox? = null

    @Synchronized
    private fun outbox(context: Context): CallRecordOutbox =
        outbox ?: CallRecordOutbox(FileStore(File(context.applicationContext.filesDir, FILE))).also { outbox = it }

    /** Queues [record] now (so it survives a cancelled session) and sends it in the background. */
    fun submit(context: Context, client: ServerClient, record: CallQualityRecord) {
        val box = outbox(context)
        box.add(record.toJson())
        scope.launch { flush(box, client) }
    }

    /** Sends whatever is waiting; the log upload calls this. */
    suspend fun flush(context: Context, client: ServerClient) = flush(outbox(context), client)

    private suspend fun flush(box: CallRecordOutbox, client: ServerClient) {
        val api = CallRecordsApi(client)
        box.flush(api::upload) { status -> AppLog.fail(LogOp.CallsRecord, LogField.code(status)) }
    }

    /** Sign-out: forgets every unsent record and deletes the file, so none can upload under another account. */
    @Synchronized
    fun clear(context: Context) {
        outbox?.clear()
        outbox = null
        val file = File(context.applicationContext.filesDir, FILE)
        File(file.parentFile, "$FILE.tmp").delete()
        if (file.exists() && !file.delete()) error("call records not deleted")
    }

    internal fun queue(context: Context, record: kotlinx.serialization.json.JsonObject) = outbox(context).add(record)

    internal fun pendingCount(context: Context): Int = outbox(context).pending().size

    private const val FILE = "call_records.json"

    private class FileStore(private val file: File) : CallRecordStore {
        override fun read(): String? = if (file.exists()) file.readText() else null
        override fun write(text: String) {
            val tmp = File(file.parentFile, "$FILE.tmp")
            tmp.writeText(text)
            if (!tmp.renameTo(file)) file.writeText(text)
        }
    }
}
