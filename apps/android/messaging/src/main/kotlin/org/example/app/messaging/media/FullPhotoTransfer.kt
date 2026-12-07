package org.example.app.messaging.media

import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.io.InputStream
import java.util.UUID
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.example.app.contracts.DeliveryApi
import org.example.app.core.people.JpegFrame
import org.example.app.core.profile.FullPhotoPixels
import org.example.app.core.profile.FullPhotoRef
import org.example.app.core.profile.FullPhotoSizing
import org.example.app.messaging.crypto.AttachmentCipher

/** Why a full-size photo was refused. */
class FullPhotoException(message: String) : IOException(message)

/**
 * Upload and download of the full-size profile photo through the same attachment cipher and server calls as message
 * attachments (random key, chunked AES-GCM, SHA-256 of the ciphertext). The upload is kind `profile`. Temporary files
 * live in [tempDir] and are deleted when the call ends.
 */
class FullPhotoTransfer(private val api: DeliveryApi, private val tempDir: File) {

    /** Encrypts and uploads [jpeg] (a JPEG of at most 1,000,000 bytes) and returns what a viewer needs to fetch it. */
    suspend fun upload(jpeg: ByteArray): FullPhotoRef = withContext(Dispatchers.IO) {
        val (w, h) = JpegFrame.dimensions(jpeg)?.takeIf { it.first >= 1 && it.second >= 1 } ?: throw FullPhotoException("not a photo")
        if (jpeg.size > FullPhotoSizing.MAX_BYTES) throw FullPhotoException("too big")
        tempDir.mkdirs()
        val plain = temp("jpg")
        val sealed = temp("enc")
        try {
            plain.writeBytes(jpeg)
            val blob = AttachmentCipher.encrypt(plain, sealed)
            val uploaded = FileInputStream(sealed).use { api.uploadProfileAttachment(it, sealed.length()) }
            AttachmentIds.check(uploaded.id)
            FullPhotoRef(uploaded.id, blob.key, FullPhotoRef.hex(blob.digest), blob.cipherSize.toInt(), w, h)
                .also { if (!it.isValid) throw FullPhotoException("bad reference") }
        } finally {
            plain.delete()
            sealed.delete()
        }
    }

    /**
     * Downloads exactly the `size` bytes the profile promised (a longer body is refused), checks the SHA-256 and decrypts,
     * then checks the result is a JPEG of at most 1,000,000 bytes whose frame header declares the size the profile said
     * (each side at most 4,096 px) before anyone decodes it.
     */
    suspend fun download(ref: FullPhotoRef): ByteArray = withContext(Dispatchers.IO) {
        val digest = ref.digest?.takeIf { ref.isValid } ?: throw FullPhotoException("bad reference")
        tempDir.mkdirs()
        val sealed = temp("enc")
        val plain = temp("jpg")
        try {
            val stream = api.downloadAttachmentRange(ref.id, 0, ref.size - 1L)
            stream.use { copyExactly(it, sealed, ref.size) }
            // The size was checked above; the digest is checked by `decrypt` before any plaintext is written.
            AttachmentCipher.decrypt(sealed, plain, ref.key, digest)
            if (plain.length() > FullPhotoSizing.MAX_BYTES) throw FullPhotoException("too big")
            val jpeg = plain.readBytes()
            if (JpegFrame.dimensions(jpeg) == null) throw FullPhotoException("not a photo")
            if (!FullPhotoPixels.isAcceptable(jpeg, ref)) throw FullPhotoException("bad pixels")
            jpeg
        } finally {
            sealed.delete()
            plain.delete()
            File(plain.parentFile, plain.name + ".part").delete()
        }
    }

    /** Copies exactly [size] bytes; a longer body or a shorter one is an error. */
    private fun copyExactly(input: InputStream, to: File, size: Int) {
        var total = 0
        to.outputStream().use { out ->
            val buf = ByteArray(16 * 1024)
            while (true) {
                val n = input.read(buf)
                if (n < 0) break
                total += n
                if (total > size) throw FullPhotoException("body longer than the size")
                out.write(buf, 0, n)
            }
        }
        if (total != size) throw FullPhotoException("body shorter than the size")
    }

    private fun temp(ext: String) = File(tempDir, "full-${UUID.randomUUID()}.$ext")
}
