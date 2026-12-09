package org.example.app.net.api

import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import org.example.app.contracts.ServerException
import kotlin.test.Test
import kotlin.test.assertEquals

class CallRecordsApiTest : ApiTestBase() {
    @Test
    fun postsJsonWithSessionAuth() = runBlocking {
        reply(code = 204)
        CallRecordsApi(client).upload(buildJsonObject { put("role", "caller") })
        val r = next()
        assertEquals("POST /v1/diagnostics/call", "${r.method} ${r.path}")
        assertEquals("Bearer tok", r.getHeader("Authorization"))
        assertEquals("""{"role":"caller"}""", r.body.readUtf8())
    }

    @Test
    fun badRecordIs400() = runBlocking {
        reply(code = 400, body = """{"error":"bad_request"}""")
        val e = runCatching { CallRecordsApi(client).upload(buildJsonObject { put("role", "x") }) }.exceptionOrNull()
        assertEquals(400, (e as ServerException).status)
    }
}
