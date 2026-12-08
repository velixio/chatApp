package org.example.app.net.api

import java.util.zip.GZIPInputStream
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import org.example.app.contracts.ServerException
import kotlin.test.Test
import kotlin.test.assertEquals

class AppLogsApiTest : ApiTestBase() {
    @Test
    fun postsGzipWithSessionAuth() = runBlocking {
        reply(code = 204)
        AppLogsApi(client).upload(buildJsonObject { put("platform", "android") })
        val r = next()
        assertEquals("POST /v1/diagnostics/logs", "${r.method} ${r.path}")
        assertEquals("gzip", r.getHeader("Content-Encoding"))
        assertEquals("Bearer tok", r.getHeader("Authorization"))
        assertEquals("""{"platform":"android"}""", GZIPInputStream(r.body.inputStream()).readBytes().toString(Charsets.UTF_8))
    }

    @Test
    fun badBodyIs400() = runBlocking {
        reply(code = 400, body = """{"error":"bad_request"}""")
        val e = runCatching { AppLogsApi(client).upload(buildJsonObject { put("platform", "android") }) }.exceptionOrNull()
        assertEquals(400, (e as ServerException).status)
    }
}
