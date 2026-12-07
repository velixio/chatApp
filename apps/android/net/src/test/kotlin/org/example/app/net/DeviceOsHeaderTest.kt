package org.example.app.net

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class DeviceOsHeaderTest {
    @Test
    fun formats() {
        assertEquals("Android 16; Pixel 9", DeviceOsHeader.value("16", "Pixel 9"))
    }

    @Test
    fun rejectsJunk() {
        assertNull(DeviceOsHeader.value(null, "Pixel 9"))
        assertNull(DeviceOsHeader.value("16", ""))
        assertNull(DeviceOsHeader.value("16", "a;b"))
        assertNull(DeviceOsHeader.value("16", "é"))
        assertNull(DeviceOsHeader.value("16", "a".repeat(65)))
    }
}
