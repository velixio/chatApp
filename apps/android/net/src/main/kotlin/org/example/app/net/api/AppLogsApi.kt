package org.example.app.net.api

import java.io.ByteArrayOutputStream
import java.util.zip.GZIPOutputStream
import kotlinx.serialization.json.JsonObject
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.RequestBody.Companion.toRequestBody
import org.example.app.net.Auth
import org.example.app.net.ServerClient

/** App logs upload (spec 2026-12-08-app-logs-upload): a gzip JSON body; the server answers 204. */
class AppLogsApi(private val client: ServerClient) {
    suspend fun upload(body: JsonObject) {
        client.requestRaw(
            "POST",
            "/v1/diagnostics/logs",
            gzip(body.toString().toByteArray(Charsets.UTF_8)).toRequestBody("application/json".toMediaType()),
            mapOf("Content-Encoding" to "gzip"),
            Auth.Session,
        )
    }

    companion object {
        fun gzip(bytes: ByteArray): ByteArray {
            val out = ByteArrayOutputStream()
            GZIPOutputStream(out).use { it.write(bytes) }
            return out.toByteArray()
        }
    }
}
