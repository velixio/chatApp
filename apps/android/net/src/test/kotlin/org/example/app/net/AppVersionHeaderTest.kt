package org.example.app.net

import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.example.app.contracts.MemorySecretStore
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class AppVersionHeaderTest {
    @Test
    fun formats() {
        assertEquals("android/0.1.0 (1)", AppVersionHeader.value("android", "0.1.0", "1"))
        assertEquals("ios/0.4.3 (57)", AppVersionHeader.value("ios", "0.4.3", "57"))
        assertEquals("macos/1.0", AppVersionHeader.value("macos", "1.0", null))
    }

    @Test
    fun sanitizes() {
        assertNull(AppVersionHeader.value("android", "0.1.0-debug", "1"))
        assertNull(AppVersionHeader.value("android", "1.0\r\nX: y", "1"))
        assertNull(AppVersionHeader.value("android", null, "1"))
        assertNull(AppVersionHeader.value("android", "", "1"))
        assertNull(AppVersionHeader.value("android", ".1.", "1"))
        assertNull(AppVersionHeader.value("tvos", "1.0", "1"))
        assertEquals("android/1.0", AppVersionHeader.value("android", "1.0", "5a"))
        assertEquals("android/1.0", AppVersionHeader.value("android", "1.0", ""))
    }

    private fun sentHeader(appVersion: String?): String? {
        val server = MockWebServer()
        server.start()
        try {
            server.enqueue(MockResponse().setBody("ok"))
            val client = ServerClient(server.url("/"), SessionStore(MemorySecretStore()), OkHttpClient(), appVersion = appVersion)
            runBlocking { client.requestRaw("GET", "/v1/ping", null, emptyMap(), Auth.None) }
            return server.takeRequest().getHeader(AppVersionHeader.NAME)
        } finally {
            server.shutdown()
        }
    }

    @Test
    fun headerOnRequestWhenConfigured() {
        assertEquals("android/0.1.0 (1)", sentHeader("android/0.1.0 (1)"))
    }

    @Test
    fun headerAbsentWhenNotConfigured() {
        assertNull(sentHeader(null))
    }
}
