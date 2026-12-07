package org.example.app.net.api

import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlin.test.Test
import kotlin.test.assertEquals

class DeviceMetricsApiTest : ApiTestBase() {
    @Test
    fun postsWithSessionAuth() = runBlocking {
        reply(code = 204)
        DeviceMetricsApi(client).upload(buildJsonObject { put("platform", "android") })
        val r = next()
        assertEquals("POST /v1/diagnostics/device", "${r.method} ${r.path}")
        assertEquals("""{"platform":"android"}""", r.body.readUtf8())
        assertEquals("Bearer tok", r.getHeader("Authorization"))
    }
}
