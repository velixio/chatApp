package org.example.app.messaging.media

import java.io.File
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class FullPhotoCacheTest {
    private val dir = File.createTempFile("fullcache", "").also { it.delete() }
    private var clock = 1_000L
    private fun cache(cap: Long = 1_000_000) = FullPhotoCache(File(dir, "full-profile"), cap) { clock.also { clock += 1_000 } }
    private fun names() = File(dir, "full-profile").list()?.sorted().orEmpty()

    @AfterTest fun clean() { dir.deleteRecursively() }

    @Test fun storesAndReadsPerAccountAndVersion() {
        val c = cache()
        assertNull(c.data("acc-1", 3))
        assertTrue(c.store(byteArrayOf(1, 2, 3), "acc-1", 3))
        assertContentEquals(byteArrayOf(1, 2, 3), c.data("acc-1", 3))
        assertNull(c.data("acc-1", 4))
        assertNull(c.data("acc-2", 3))
        assertEquals(listOf("acc-1-3.jpg"), names())
    }

    @Test fun aNewerVersionDeletesThatAccountsOlderOnesOnly() {
        val c = cache()
        c.store(ByteArray(10), "a", 1)
        c.store(ByteArray(10), "b", 1)
        c.store(ByteArray(10), "a", 2)
        assertEquals(listOf("a-2.jpg", "b-1.jpg"), names())
    }

    @Test fun unsafeNamesAndVersionsAreRefused() {
        val c = cache()
        assertFalse(c.store(ByteArray(10), "../x", 1))
        assertFalse(c.store(ByteArray(10), "a", 0))
        assertNull(c.data("../x", 1))
        assertEquals(emptyList(), names())
    }

    @Test fun overTheCapTheLeastRecentlyViewedGoFirstAndTheNewOneStays() {
        val c = cache(cap = 250)
        c.store(ByteArray(100), "a", 1)
        c.store(ByteArray(100), "b", 1)
        c.data("a", 1) // a is viewed after b
        c.store(ByteArray(100), "c", 1)
        assertEquals(listOf("a-1.jpg", "c-1.jpg"), names())
        // Even a photo bigger than the cap is kept (it is the one being shown).
        c.store(ByteArray(300), "d", 1)
        assertEquals(listOf("d-1.jpg"), names())
    }

    @Test fun removeDeletesEveryVersionOfOneAccount() {
        val c = cache()
        c.store(ByteArray(10), "a", 1)
        c.store(ByteArray(10), "b", 2)
        c.remove("a")
        assertEquals(listOf("b-2.jpg"), names())
    }

    @Test fun sweepDeletesInterruptedWrites() {
        val c = cache()
        c.store(ByteArray(10), "a", 1)
        File(dir, "full-profile/tmp-1.part").writeBytes(ByteArray(3))
        c.sweep()
        assertEquals(listOf("a-1.jpg"), names())
    }
}
