package org.example.app.messaging

import java.io.File
import java.nio.file.Files
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.test.runTest
import org.example.app.messaging.ports.ContactRecord
import org.example.app.messaging.sync.NOW
import org.example.app.messaging.sync.Rig
import org.example.app.messaging.sync.TestDevice

/** A stranger's row (blank username and name) is filled once from the server's profile; a saved name stays. */
class PeerProfileFillTest {
    private val scope = CoroutineScope(Dispatchers.Default + Job())

    private class Profiles(val answer: FoundUser?, val fail: Boolean = false) : SocialPort {
        var asked = 0
        override suspend fun lookUpUser(username: String): FoundUser? = null
        override suspend fun profileOf(accountId: String): FoundUser? { asked++; if (fail) error("offline"); return answer }
        override suspend fun block(accountId: String) = Unit
        override suspend fun unblock(accountId: String) = Unit
        override suspend fun report(accountId: String, conversationId: String?, messages: List<ReportedLine>) = Unit
    }

    private fun tmp(n: String): File = Files.createTempDirectory(n).toFile().also { it.deleteOnExit() }

    private fun store(d: TestDevice, social: SocialPort) = LiveChatStore(
        device = d.me, mls = d.mls, server = d.api, repo = d.repo, lock = d.lock, clock = d.clock, conversations = d.manager,
        inbox = d.processor, membership = d.membership, sealer = d.sealer(), escrow = d.escrow,
        readReceiptsEnabled = { true }, maxAttachmentBytes = 1234L,
        dirs = MediaDirs(tmp("blob"), tmp("open"), tmp("temp")), social = social, scope = scope,
    )

    @Test fun aStrangerRowGetsItsUsernameAndName() = runTest {
        val social = Profiles(FoundUser("acc-eve", "Eve", "Eve Adams"))
        val st = store(Rig().start().bob1, social)
        st.ensureChat("acc-eve")
        st.settle()
        assertEquals(1, social.asked)
        assertEquals("eve", st.contact("acc-eve")?.username)
        assertEquals("Eve Adams", st.contact("acc-eve")?.displayName)
        assertEquals("Eve Adams", st.chat("acc-eve")?.contactId?.let { st.contact(it)?.displayName })
    }

    @Test fun aNotFoundAnswerLeavesTheRowAndIsNotAskedAgain() = runTest {
        val social = Profiles(null)
        val st = store(Rig().start().bob1, social)
        st.ensureChat("acc-eve")
        st.settle()
        st.ensureProfile("acc-eve")
        st.ensureChat("acc-eve")
        st.settle()
        assertEquals(1, social.asked)
        assertEquals("", st.contact("acc-eve")?.username)
    }

    @Test fun anErrorKeepsTheRowAndIsNotRetried() = runTest {
        val social = Profiles(FoundUser("acc-eve", "eve", "Eve"), fail = true)
        val st = store(Rig().start().bob1, social)
        st.ensureChat("acc-eve")
        st.settle()
        st.ensureProfile("acc-eve")
        st.settle()
        assertEquals(1, social.asked)
        assertEquals("", st.contact("acc-eve")?.username)
    }

    @Test fun aNameSavedHereIsNotReplaced() = runTest {
        val d = Rig().start().bob1
        d.repo.upsertContact(ContactRecord("acc-eve", "", "Eve from work", false, NOW))
        val social = Profiles(FoundUser("acc-eve", "eve", "Eve Adams"))
        val st = store(d, social)
        st.ensureChat("acc-eve")
        st.settle()
        assertEquals(1, social.asked)
        assertEquals("Eve from work", st.contact("acc-eve")?.displayName)
        assertEquals("eve", st.contact("acc-eve")?.username)
    }
}
