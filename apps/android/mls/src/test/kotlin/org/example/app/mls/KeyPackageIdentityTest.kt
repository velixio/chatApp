package org.example.app.mls

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class KeyPackageIdentityTest {
    private fun vec(bytes: ByteArray) = byteArrayOf(bytes.size.toByte()) + bytes

    private fun keyPackage(identity: ByteArray, wire: Int = 5, credential: Int = 1): ByteArray =
        byteArrayOf(0, 1, 0, wire.toByte(), 0, 1, 0, 2) +
            vec(ByteArray(32) { 1 }) + vec(ByteArray(32) { 2 }) + vec(ByteArray(32) { 3 }) +
            byteArrayOf(0, credential.toByte()) + vec(identity)

    @Test
    fun readsTheBasicCredentialIdentity() {
        assertEquals("acc-ana/ana1", KeyPackageIdentity.read(keyPackage("acc-ana/ana1".encodeToByteArray())))
        assertEquals("mallory/x/y", KeyPackageIdentity.read(keyPackage("mallory/x/y".encodeToByteArray())))
    }

    @Test
    fun anIdentityThatIsNotUtf8IsNeverAValidOne() {
        assertEquals("�", KeyPackageIdentity.read(keyPackage(byteArrayOf(0xff.toByte(), 0xfe.toByte()))))
    }

    @Test
    fun anythingElseIsUnknown() {
        assertNull(KeyPackageIdentity.read(ByteArray(0)))
        assertNull(KeyPackageIdentity.read(keyPackage("a/b".encodeToByteArray(), wire = 3)))
        assertNull(KeyPackageIdentity.read(keyPackage("a/b".encodeToByteArray(), credential = 2)))
        assertNull(KeyPackageIdentity.read(keyPackage("a/b".encodeToByteArray()).copyOf(20)))
    }
}
