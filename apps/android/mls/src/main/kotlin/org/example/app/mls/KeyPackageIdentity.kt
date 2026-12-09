package org.example.app.mls

import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction

/**
 * The credential identity named in a KeyPackage (an MLS message of wire format key_package, as `keyPackages` returns it),
 * read without any cryptography: version, wire format, KeyPackage version, cipher suite, init key, then the leaf node's
 * encryption key, signature key and a basic credential (RFC 9420 sections 5.3, 10.1, 7.2). It only reads what the sender
 * wrote and proves nothing about who made it.
 *
 * Returns null when the bytes are not that shape (the caller then does not know the identity); a basic credential whose
 * identity is not UTF-8 gives the string "�", which is never a valid `<account>/<device>`.
 */
internal object KeyPackageIdentity {
    private const val MLS10 = 1
    private const val WIRE_KEY_PACKAGE = 5
    private const val CREDENTIAL_BASIC = 1

    fun read(keyPackage: ByteArray): String? = try {
        val b = ByteBuffer.wrap(keyPackage)
        if (b.u16() != MLS10 || b.u16() != WIRE_KEY_PACKAGE) null
        else {
            if (b.u16() != MLS10) return null
            b.u16() // cipher suite
            b.opaque() // init key
            b.opaque() // leaf node: encryption key
            b.opaque() // leaf node: signature key
            if (b.u16() != CREDENTIAL_BASIC) null
            else {
                val identity = b.opaque()
                try {
                    Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT).onUnmappableCharacter(CodingErrorAction.REPORT)
                        .decode(ByteBuffer.wrap(identity)).toString()
                } catch (_: java.nio.charset.CharacterCodingException) {
                    "�"
                }
            }
        }
    } catch (_: java.nio.BufferUnderflowException) {
        null
    } catch (_: IllegalArgumentException) {
        null
    }

    private fun ByteBuffer.u16(): Int = (get().toInt() and 0xff shl 8) or (get().toInt() and 0xff)

    /** An MLS variable-length vector: a 1, 2 or 4 byte length (top two bits of the first byte), then the bytes. */
    private fun ByteBuffer.opaque(): ByteArray {
        val first = get().toInt() and 0xff
        val length = when (first ushr 6) {
            0 -> first
            1 -> ((first and 0x3f) shl 8) or (get().toInt() and 0xff)
            2 -> ((first and 0x3f) shl 24) or ((get().toInt() and 0xff) shl 16) or ((get().toInt() and 0xff) shl 8) or (get().toInt() and 0xff)
            else -> throw IllegalArgumentException("bad length")
        }
        if (length < 0 || length > remaining()) throw IllegalArgumentException("short")
        return ByteArray(length).also { get(it) }
    }
}
