package org.example.app.core.profile

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue
import org.example.app.core.profile.FullPhotoSizing.Attempt
import org.example.app.core.profile.FullPhotoSizing.Decision

class FullProfilePhotoTest {
    private fun jpeg(w: Int, h: Int): ByteArray {
        val head = byteArrayOf(-1, -40, -1, -64, 0, 11, 8, (h shr 8).toByte(), h.toByte(), (w shr 8).toByte(), w.toByte(), 1, 1, 0x11, 0)
        return head.copyOf(100)
    }

    private fun ref(w: Int = 1600, h: Int = 900, size: Int = 900_000, id: String = "att_1", sha: String = "0f".repeat(32), key: Int = 32) =
        FullPhotoRef(id, ByteArray(key) { 3 }, sha, size, w, h)

    // ---- ref validation ----

    @Test fun aGoodRefIsValid() {
        assertTrue(ref().isValid)
        assertEquals(1_000_256, FullPhotoRef.MAX_CIPHER_BYTES)
    }

    @Test fun badRefsAreInvalid() {
        assertFalse(ref(id = "../x").isValid)
        assertFalse(ref(id = "").isValid)
        assertFalse(ref(id = "a".repeat(129)).isValid)
        assertFalse(ref(key = 16).isValid)
        assertFalse(ref(sha = "0F".repeat(32)).isValid)
        assertFalse(ref(sha = "0f".repeat(31)).isValid)
        assertFalse(ref(size = 0).isValid)
        assertFalse(ref(size = FullPhotoRef.MAX_CIPHER_BYTES + 1).isValid)
        assertFalse(ref(w = 4097).isValid)
        assertFalse(ref(h = 0).isValid)
    }

    @Test fun digestIsTheHexAsBytes() {
        assertEquals(32, ref().digest!!.size)
        assertEquals(0x0f, ref().digest!![0].toInt())
        assertNull(ref(sha = "zz".repeat(32)).digest)
    }

    // ---- sizing steps ----

    @Test fun fitScalesTheLongestSideOnly() {
        assertEquals(1600 to 900, FullPhotoSizing.fit(4000, 2250, 1600))
        assertEquals(900 to 1600, FullPhotoSizing.fit(2250, 4000, 1600))
        assertEquals(800 to 600, FullPhotoSizing.fit(800, 600, 1600))
        assertNull(FullPhotoSizing.fit(0, 10, 1600))
    }

    @Test fun qualityGoesDownFirstThenTheSide() {
        assertEquals(Decision.Accept, FullPhotoSizing.decision(FullPhotoSizing.first, 1_000_000))
        assertEquals(Decision.Retry(Attempt(1600, 75)), FullPhotoSizing.decision(FullPhotoSizing.first, 1_000_001))
        assertEquals(Decision.Retry(Attempt(1600, 45)), FullPhotoSizing.decision(Attempt(1600, 55), 2_000_000))
        assertEquals(Decision.Retry(Attempt(1280, 75)), FullPhotoSizing.decision(Attempt(1600, 45), 2_000_000))
        assertEquals(Decision.Retry(Attempt(800, 75)), FullPhotoSizing.decision(Attempt(1024, 45), 2_000_000))
        assertEquals(Decision.GiveUp, FullPhotoSizing.decision(Attempt(800, 45), 2_000_000))
        assertEquals(Decision.GiveUp, FullPhotoSizing.decision(FullPhotoSizing.first, 0))
    }

    // ---- pixel check ----

    @Test fun pixelCheckNeedsTheDeclaredSize() {
        assertTrue(FullPhotoPixels.isAcceptable(jpeg(1600, 900), ref(1600, 900)))
        assertFalse(FullPhotoPixels.isAcceptable(jpeg(1600, 901), ref(1600, 900)))
        assertFalse(FullPhotoPixels.isAcceptable(jpeg(900, 1600), ref(1600, 900)))
        assertFalse(FullPhotoPixels.isAcceptable(ByteArray(50), ref()))
    }

    @Test fun pixelCheckRefusesSidesOver4096() {
        assertTrue(FullPhotoPixels.isAcceptable(jpeg(4096, 100), ref(4096, 100)))
        assertFalse(FullPhotoPixels.isAcceptable(jpeg(4097, 100), FullPhotoRef("a", ByteArray(32), "0f".repeat(32), 10, 4097, 100)))
    }

    // ---- cache plan ----

    @Test fun fileNamesAreAccountDashVersion() {
        assertEquals("acc-1-7.jpg", FullPhotoCachePlan.fileName("acc-1", 7))
        assertNull(FullPhotoCachePlan.fileName("a/b", 1))
        assertNull(FullPhotoCachePlan.fileName("acc", 0))
        assertEquals("acc-1" to 7, FullPhotoCachePlan.parse("acc-1-7.jpg"))
        assertNull(FullPhotoCachePlan.parse("acc.jpg"))
        assertNull(FullPhotoCachePlan.parse("acc-0.jpg"))
        assertNull(FullPhotoCachePlan.parse("acc-1.png"))
    }

    @Test fun staleIsOlderVersionsOfThatAccountOnly() {
        val files = listOf("a-1.jpg", "a-2.jpg", "a-3.jpg", "b-1.jpg", "a-b-1.jpg", "junk")
        assertEquals(listOf("a-1.jpg", "a-2.jpg"), FullPhotoCachePlan.stale(files, "a", keeping = 3))
    }

    @Test fun evictionDropsLeastRecentlyViewedFirstAndKeepsTheNewOne() {
        val entries = listOf(
            FullPhotoCachePlan.Entry("a-1.jpg", 60, 10), FullPhotoCachePlan.Entry("b-1.jpg", 60, 5),
            FullPhotoCachePlan.Entry("c-1.jpg", 60, 20),
        )
        assertEquals(listOf("b-1.jpg"), FullPhotoCachePlan.evictions(entries, cap = 120))
        assertEquals(listOf("b-1.jpg", "a-1.jpg"), FullPhotoCachePlan.evictions(entries, cap = 70))
        assertEquals(listOf("a-1.jpg", "c-1.jpg"), FullPhotoCachePlan.evictions(entries, cap = 70, keep = "b-1.jpg"))
        assertEquals(emptyList(), FullPhotoCachePlan.evictions(entries, cap = 200))
        assertEquals(200L * 1024 * 1024, FullPhotoCachePlan.CAP_BYTES)
    }
}
