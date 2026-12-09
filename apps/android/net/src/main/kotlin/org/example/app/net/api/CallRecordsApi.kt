package org.example.app.net.api

import kotlinx.serialization.json.JsonObject
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.RequestBody.Companion.toRequestBody
import org.example.app.net.Auth
import org.example.app.net.ServerClient

/** Call quality record upload (spec 2026-12-08-call-quality-record): one JSON body per call; the server answers 204. */
class CallRecordsApi(private val client: ServerClient) {
    suspend fun upload(body: JsonObject) {
        client.requestRaw(
            "POST",
            "/v1/diagnostics/call",
            body.toString().toByteArray(Charsets.UTF_8).toRequestBody("application/json".toMediaType()),
            emptyMap(),
            Auth.Session,
        )
    }
}
