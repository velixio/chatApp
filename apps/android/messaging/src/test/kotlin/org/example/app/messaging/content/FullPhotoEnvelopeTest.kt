package org.example.app.messaging.content

import java.util.Base64
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.example.app.core.profile.FullPhotoRef
import org.example.app.messaging.TestJpeg

class FullPhotoEnvelopeTest {
    private val photo = TestJpeg.of()
    private val ref = FullPhotoRef("att_1", ByteArray(32) { 3 }, "0f".repeat(32), 900_000, 1600, 900)

    private fun encode(e: ContentEnvelope) = ContentCodec.encode(e).decodeToString()

    @Test fun fullRoundTripsOnAProfileWithAPhoto() {
        val env = ContentEnvelope.Profile("p", 1, "Ann", photo, 4, full = ref)
        val back = ContentCodec.decode(ContentCodec.encode(env)) as ContentEnvelope.Profile
        assertEquals(ref, back.full)
        assertEquals(env, back)
    }

    @Test fun fullIsWrittenWithTheSpecKeysAndEncodings() {
        val json = Json.parseToJsonElement(encode(ContentEnvelope.Profile("p", 1, "Ann", photo, 4, full = ref))).jsonObject
        val full = json["full"] as JsonObject
        assertEquals(setOf("id", "key", "sha256", "size", "w", "h"), full.keys)
        assertEquals(Base64.getEncoder().encodeToString(ByteArray(32) { 3 }), full["key"]!!.jsonPrimitive.content)
        assertEquals("0f".repeat(32), full["sha256"]!!.jsonPrimitive.content)
        assertEquals("900000", full["size"]!!.jsonPrimitive.content)
        assertEquals("1600", full["w"]!!.jsonPrimitive.content)
        // Sorted keys, no whitespace, like the Swift encoder.
        assertTrue(encode(ContentEnvelope.Profile("p", 1, "Ann", photo, 4, full = ref)).contains("\"full\":{\"h\":900,\"id\":\"att_1\",\"key\":"))
    }

    @Test fun oldPayloadWithoutFullStillParses() {
        val text = encode(ContentEnvelope.Profile("p", 1, "Ann", photo, 4))
        assertFalse(text.contains("\"full\""))
        val back = ContentCodec.decode(text.encodeToByteArray()) as ContentEnvelope.Profile
        assertNull(back.full)
        assertEquals("Ann", back.name)
    }

    @Test fun aProfileWithoutAPhotoCarriesNoFull() {
        assertFalse(encode(ContentEnvelope.Profile("p", 1, "Ann", null, 5, full = ref)).contains("\"full\""))
        val raw = """{"v":1,"id":"p","at":1,"k":"profile","name":"Ann","ver":5,"full":{"id":"a","key":"${Base64.getEncoder().encodeToString(ByteArray(32))}","sha256":"${"0f".repeat(32)}","size":10,"w":1,"h":1}}"""
        val back = ContentCodec.decode(raw.encodeToByteArray()) as ContentEnvelope.Profile
        assertNull(back.photo)
        assertNull(back.full)
    }

    @Test fun aMalformedFullIsIgnoredAndTheProfileKept() {
        val good = encode(ContentEnvelope.Profile("p", 1, "Ann", photo, 4, full = ref))
        val variants = listOf(
            good.replace("\"id\":\"att_1\"", "\"id\":\"../x\""),
            good.replace("\"size\":900000", "\"size\":\"big\""),
            good.replace("\"size\":900000", "\"size\":2000000"),
            good.replace("\"w\":1600", "\"w\":5000"),
            good.replace("\"sha256\":\"${"0f".repeat(32)}\"", "\"sha256\":\"xyz\""),
            good.replace(Regex("\"key\":\"[^\"]*\""), "\"key\":\"!!!\""),
            good.replace(Regex("\"key\":\"[^\"]*\""), "\"key\":\"AAAA\""),
            good.replace(Regex("\"full\":\\{[^}]*}"), "\"full\":\"x\""),
            good.replace(Regex("\"full\":\\{[^}]*}"), "\"full\":null"),
            good.replace(Regex("\"full\":\\{[^}]*}"), "\"full\":{}"),
        )
        for (v in variants) {
            val back = ContentCodec.decode(v.encodeToByteArray())
            assertTrue(back is ContentEnvelope.Profile, v)
            assertNull(back.full, v)
            assertEquals("Ann", back.name)
            assertTrue(back.photo contentEquals photo)
        }
    }
}
