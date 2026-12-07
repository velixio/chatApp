package org.example.app.messaging

import java.io.File
import java.nio.file.Files
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.test.runTest
import org.example.app.contracts.DeliveryApi
import org.example.app.contracts.ServerException
import org.example.app.messaging.sync.Rig
import org.example.app.messaging.sync.TestDevice

private val PHOTO = TestJpeg.of()

/** The unencrypted copy of the small profile photo for the server operator (`PUT`/`DELETE /v1/me/photo`). */
class ServerPhotoUploadTest {
    private val scope = CoroutineScope(Dispatchers.Default + Job())

    private class Social : SocialPort {
        override suspend fun lookUpUser(username: String) = null
        override suspend fun block(accountId: String) = Unit
        override suspend fun unblock(accountId: String) = Unit
        override suspend fun report(accountId: String, conversationId: String?, messages: List<ReportedLine>) = Unit
    }

    private class Calls(val real: DeliveryApi, @Volatile var failPut: Boolean = false) {
        val puts = java.util.concurrent.CopyOnWriteArrayList<ByteArray>()
        @Volatile var deletes = 0
        val api: DeliveryApi = object : DeliveryApi by real {
            override suspend fun putMyPhoto(jpeg: ByteArray) {
                if (failPut) throw ServerException(0, "network", null, null)
                puts += jpeg
            }
            override suspend fun deleteMyPhoto() { deletes++ }
        }
    }

    private fun tmp(n: String): File = Files.createTempDirectory(n).toFile().also { it.deleteOnExit() }

    private fun store(d: TestDevice, calls: Calls) = LiveChatStore(
        device = d.me, mls = d.mls, server = calls.api, repo = d.repo, lock = d.lock, clock = d.clock, conversations = d.manager,
        inbox = d.processor, membership = d.membership, sealer = d.sealer(), escrow = d.escrow,
        readReceiptsEnabled = { true }, maxAttachmentBytes = 1234L,
        dirs = MediaDirs(tmp("blob"), tmp("open"), tmp("temp")), social = Social(), scope = scope,
    )

    @Test fun aNewPhotoIsUploadedAndRemovalDeletesIt() = runTest {
        val rig = Rig().start()
        val calls = Calls(rig.bob1.api)
        val st = store(rig.bob1, calls)
        st.setMyDisplayName("Bob")
        st.setMyPhoto(PHOTO); st.settle()
        awaitUntil { calls.puts.size == 1 }
        assertContentEquals(PHOTO, calls.puts.single())
        st.setMyPhoto(null); st.settle()
        awaitUntil { calls.deletes == 1 }
        assertEquals(1, calls.deletes)
    }

    @Test fun aPhotoFromBeforeIsUploadedOnceAtStart() = runTest {
        val rig = Rig().start()
        rig.bob1.repo.set("profile.photo", PHOTO)
        rig.bob1.repo.set("profile.ver", "1700000005".encodeToByteArray())
        val calls = Calls(rig.bob1.api)
        store(rig.bob1, calls).settle()
        awaitUntil { calls.puts.size == 1 }
        store(rig.bob1, calls).settle()
        Thread.sleep(300)
        assertEquals(1, calls.puts.size, "the same version is not uploaded again")
    }

    @Test fun aFailedUploadDoesNotBreakAndIsRetriedAtNextStart() = runTest {
        val rig = Rig().start()
        rig.bob1.repo.set("profile.photo", PHOTO)
        rig.bob1.repo.set("profile.ver", "1700000005".encodeToByteArray())
        val calls = Calls(rig.bob1.api, failPut = true)
        store(rig.bob1, calls).settle()
        Thread.sleep(300)
        assertEquals(0, calls.puts.size)
        calls.failPut = false
        store(rig.bob1, calls).settle()
        awaitUntil { calls.puts.size == 1 }
    }

    @Test fun noPhotoMeansNoCalls() = runTest {
        val rig = Rig().start()
        val calls = Calls(rig.bob1.api)
        store(rig.bob1, calls).settle()
        Thread.sleep(300)
        assertEquals(0, calls.puts.size); assertEquals(0, calls.deletes)
    }

    private fun awaitUntil(cond: () -> Boolean) {
        val end = System.currentTimeMillis() + 5000
        while (!cond() && System.currentTimeMillis() < end) Thread.sleep(20)
        kotlin.test.assertTrue(cond(), "timed out")
    }
}
