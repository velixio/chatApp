package org.example.app.net.api

import kotlinx.serialization.json.JsonObject
import org.example.app.net.Auth
import org.example.app.net.ServerClient

/** Device health metrics (spec 2026-12-07-device-health-metrics). The server answers 204. */
class DeviceMetricsApi(private val client: ServerClient) {
    suspend fun upload(body: JsonObject) {
        client.requestNoContent("POST", "/v1/diagnostics/device", body, Auth.Session)
    }
}
