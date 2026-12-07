package org.example.app.messaging.media

import java.io.ByteArrayInputStream
import java.io.File
import java.io.InputStream
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue
import kotlinx.coroutines.runBlocking
import org.example.app.contracts.AttachmentRef
import org.example.app.contracts.ConversationInfo
import org.example.app.contracts.DeliveryApi
import org.example.app.contracts.DeviceRecord
import org.example.app.contracts.InboxPage
import org.example.app.core.profile.FullPhotoRef
import org.example.app.messaging.TestJpeg
import org.example.app.messaging.crypto.AttachmentCipher
import org.example.app.messaging.crypto.AttachmentException

private class ProfileServer : DeliveryApi {
    var blob = ByteArray(0)
    var uploads = 0
    val ranges = mutableListOf<Pair<Long, Long>>()
    var downloads = 0
    /** Appended to what a download returns (a server that sends more than was asked for). */
    var extra = 0
    /** Cut off this many bytes from the end. */
    var cut = 0
    var tamper = false

    override suspend fun uploadProfileAttachment(bytes: InputStream, length: Long): AttachmentRef {
        uploads++
        blob = bytes.readBytes()
        assertEquals(length, blob.size.toLong())
        return AttachmentRef("prof_1", null)
    }

    override suspend fun downloadAttachmentRange(id: String, from: Long, toInclusive: Long): InputStream {
        downloads++
        ranges += from to toInclusive
        var out = blob.copyOfRange(from.toInt(), minOf(blob.size, toInclusive.toInt() + 1))
        if (tamper) out = out.copyOf().also { it[5] = (it[5].toInt() xor 1).toByte() }
        out = out.copyOf(out.size - cut + extra)
        return ByteArrayInputStream(out)
    }

    override suspend fun uploadKeyPackages(keyPackages: List<ByteArray>): Int = TODO()
    override suspend fun keyPackageCount(): Int = TODO()
    override suspend fun claimKeyPackages(accountId: String, deviceIds: List<String>?): Map<String, ByteArray> = TODO()
    override suspend fun createConversation(peerAccountId: String): ConversationInfo = TODO()
    override suspend fun conversation(id: String): ConversationInfo = TODO()
    override suspend fun postCommit(id: String, epoch: Long, commit: ByteArray, welcome: ByteArray?, addDevices: List<String>, removeDevices: List<String>): Long = TODO()
    override suspend fun postMessage(id: String, epoch: Long, ciphertext: ByteArray, escrow: ByteArray?, clientMsgId: String): Long = TODO()
    override suspend fun inbox(after: Long?, limit: Int): InboxPage = TODO()
    override suspend fun ack(upTo: Long) = TODO()
    override suspend fun devices(): List<DeviceRecord> = TODO()
    override suspend fun uploadAttachment(bytes: InputStream, length: Long): AttachmentRef = TODO()
    override suspend fun downloadAttachment(id: String, fromByte: Long): InputStream = TODO()
}

class FullPhotoTransferTest {
    private val temp = File.createTempFile("fulltransfer", "").also { it.delete() }
    private val server = ProfileServer()
    private val transfer = FullPhotoTransfer(server, temp)
    private val jpeg = TestJpeg.of(1600, 900, size = 5_000)

    @AfterTest fun clean() { temp.deleteRecursively() }

    private fun leftovers() = temp.list()?.toList().orEmpty()

    @Test fun uploadThenDownloadGivesTheSameBytes() = runBlocking {
        val ref = transfer.upload(jpeg)
        assertTrue(ref.isValid)
        assertEquals("prof_1", ref.id)
        assertEquals(AttachmentCipher.sealedSize(jpeg.size.toLong()), ref.size.toLong())
        assertEquals(1600, ref.w)
        assertEquals(900, ref.h)
        assertEquals(FullPhotoRef.hex(java.security.MessageDigest.getInstance("SHA-256").digest(server.blob)), ref.sha256)
        assertContentEquals(jpeg, transfer.download(ref))
        assertEquals(listOf(0L to ref.size - 1L), server.ranges)
        assertEquals(emptyList(), leftovers())
    }

    @Test fun anotherUploadUsesAnotherKey() = runBlocking {
        val a = transfer.upload(jpeg)
        val b = transfer.upload(jpeg)
        assertTrue(!a.key.contentEquals(b.key))
    }

    @Test fun uploadRefusesWhatIsNotAPhotoOrTooBig() = runBlocking<Unit> {
        assertFailsWith<FullPhotoException> { transfer.upload(ByteArray(100)) }
        assertFailsWith<FullPhotoException> { transfer.upload(TestJpeg.of(1600, 900, size = 1_000_001)) }
        assertEquals(0, server.uploads)
        transfer.upload(TestJpeg.of(1600, 900, size = 1_000_000))
        assertEquals(1, server.uploads)
    }

    @Test fun aLongerBodyIsRefusedBeforeDecrypting() = runBlocking<Unit> {
        val ref = transfer.upload(jpeg)
        server.extra = 1
        assertFailsWith<FullPhotoException> { transfer.download(ref) }
        assertEquals(emptyList(), leftovers())
    }

    @Test fun aShorterBodyIsRefused() = runBlocking<Unit> {
        val ref = transfer.upload(jpeg)
        server.cut = 1
        assertFailsWith<FullPhotoException> { transfer.download(ref) }
    }

    @Test fun aTamperedBodyFailsTheDigest() = runBlocking<Unit> {
        val ref = transfer.upload(jpeg)
        server.tamper = true
        assertFailsWith<AttachmentException.Digest> { transfer.download(ref) }
        assertEquals(emptyList(), leftovers())
    }

    @Test fun aWrongKeyFails() = runBlocking<Unit> {
        val ref = transfer.upload(jpeg)
        val wrong = FullPhotoRef(ref.id, ByteArray(32), ref.sha256, ref.size, ref.w, ref.h)
        assertFailsWith<AttachmentException.Authentication> { transfer.download(wrong) }
        assertEquals(emptyList(), leftovers())
    }

    @Test fun aPictureOfAnotherSizeThanTheProfileSaidIsRefused() = runBlocking<Unit> {
        val ref = transfer.upload(jpeg)
        val lie = FullPhotoRef(ref.id, ref.key, ref.sha256, ref.size, 1600, 901)
        assertFailsWith<FullPhotoException> { transfer.download(lie) }
    }

    @Test fun aBadRefNeverReachesTheNetwork() = runBlocking<Unit> {
        val ref = transfer.upload(jpeg)
        val bad = FullPhotoRef("../x", ref.key, ref.sha256, ref.size, ref.w, ref.h)
        assertFailsWith<FullPhotoException> { transfer.download(bad) }
        assertEquals(0, server.downloads)
    }

    @Test fun aPlaintextOverTheCapIsRefused() = runBlocking<Unit> {
        // A sender can seal a bigger file than the cap allows and put an honest digest in the message.
        val big = TestJpeg.of(1600, 900, size = 1_000_001)
        val plain = File(temp, "p.jpg").also { temp.mkdirs(); it.writeBytes(big) }
        val sealed = File(temp, "p.enc")
        val blob = AttachmentCipher.encrypt(plain, sealed)
        server.blob = sealed.readBytes()
        plain.delete(); sealed.delete()
        val ref = FullPhotoRef("prof_1", blob.key, FullPhotoRef.hex(blob.digest), blob.cipherSize.toInt(), 1600, 900)
        // Too big for the ciphertext limit as well: refused as a bad reference, before any request.
        assertFailsWith<FullPhotoException> { transfer.download(ref) }
        assertEquals(0, server.downloads)
    }
}
