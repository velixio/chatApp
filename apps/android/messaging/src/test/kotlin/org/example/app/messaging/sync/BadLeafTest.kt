package org.example.app.messaging.sync

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.runTest
import org.example.app.contracts.FakeMlsEngine
import org.example.app.contracts.GroupId
import org.example.app.contracts.Incoming
import org.example.app.contracts.MemberKey
import org.example.app.messaging.content.ContentCodec
import org.example.app.messaging.content.ContentEnvelope
import org.example.app.messaging.ports.RawInboxRecord

/**
 * KeyPackage identities are chosen by whoever uploaded them. A leaf named `mallory` or `mallory/x/y` is nobody: it has no
 * rights and is not shown, it changes the safety number, and it must neither stop a group from working nor start a loop of
 * remove and add commits.
 */
class BadLeafTest {
    private suspend fun badKeyPackages() = listOf(
        FakeMlsEngine("mallory").makeKeyPackages(1).single(),
        FakeMlsEngine("mallory/x/y").makeKeyPackages(1).single(),
    )

    private fun world() = GroupWorld(
        mapOf("acc-ana" to listOf("ana1"), "acc-bob" to listOf("bob1"), "acc-cat" to listOf("cat1"), "acc-eve" to listOf("eve1"), "acc-fay" to listOf("fay1")),
    )

    private suspend fun GroupWorld.upload(badFor: String? = null) {
        for (d in all) {
            val packages = if (d.me.accountId == badFor) badKeyPackages() else d.mls.makeKeyPackages(3)
            d.api.uploadKeyPackages(packages)
        }
    }

    /** ana, bob and cat in a group; ana then adds the two bad leaves by a commit of her own (as a client with no check would). */
    private suspend fun groupWithBadLeaves(adder: String = "ana1"): Triple<GroupWorld, GroupSyncFixture, String> {
        val w = world().also { it.upload() }
        val f = GroupSyncFixture(w)
        val ana = w.device("ana1")
        val chat = ana.groups.create(listOf("acc-bob", "acc-cat"), "Book club", null).chatId
        ana.outbox.flush()
        for (d in listOf("ana1", "bob1", "cat1")) f.catchUp(w.device(d))
        val by = w.device(adder)
        val group = GroupId(by.repo.preferredConversation(chat)!!.groupId)
        val bad = badKeyPackages()
        by.manager.postCommitWithRetry("conv-0001", group, emptyList(), emptyList()) { by.mls.add(bad, group) }
        ana.outbox.flush()
        for (d in listOf("ana1", "bob1", "cat1")) f.catchUp(w.device(d))
        return Triple(w, f, chat)
    }

    @Test
    fun aGroupWithBadLeavesStaysUsableAndTheyAreNobody() = runTest {
        val (w, f, chat) = groupWithBadLeaves()
        val bob = w.device("bob1")
        val ids = bob.repo.members("conv-0001").map { it.identity }
        assertEquals(listOf("acc-ana/ana1", "acc-bob/bob1", "acc-cat/cat1"), ids.sorted(), "bad leaves have no member row")
        assertEquals(listOf("acc-ana", "acc-bob", "acc-cat"), bob.repo.groupMembers(chat).map { it.accountId }.sorted())
        // The group still works.
        w.device("ana1").send(w.device("ana1").repo.conversation("conv-0001")!!, ContentEnvelope.Text("m-1", NOW, "hi"))
        bob.processor.sync()
        assertEquals("acc-ana", bob.repo.message("m-1")?.senderAccount)
    }

    private val valid = listOf("acc-ana/ana1", "acc-bob/bob1", "acc-cat/cat1")

    @Test
    fun aBadLeafIsRemovedByTheNextSyncOfAnyMemberAndNothingReAddsIt() = runTest {
        val (w, f, _) = groupWithBadLeaves()
        val bob = w.device("bob1") // a plain member
        assertTrue(bob.groupIdentities("g:conv-0001").any { it.startsWith("mallory") }, "they are in the group")
        val before = w.server.commitPosts.size
        f.of(bob).reconcile("conv-0001")
        assertEquals(before + 1, w.server.commitPosts.size, "one commit removes both")
        for (d in listOf("ana1", "bob1", "cat1")) f.catchUp(w.device(d))
        for (d in listOf("ana1", "bob1", "cat1")) assertEquals(valid, w.device(d).groupIdentities("g:conv-0001").sorted(), d)
        // More cycles by every member: nothing removed that parses, nothing added, no more commits.
        for (round in 1..2) for (d in listOf("ana1", "bob1", "cat1")) { f.of(w.device(d)).reconcile("conv-0001"); f.catchUp(w.device(d)) }
        assertEquals(before + 1, w.server.commitPosts.size)
        assertEquals(valid, w.device("ana1").groupIdentities("g:conv-0001").sorted())
    }

    @Test
    fun aBadLeafAddedByAMemberIsGoneWhenThatMemberIsRemoved() = runTest {
        val (w, f, chat) = groupWithBadLeaves(adder = "cat1")
        val ana = w.device("ana1")
        f.admin(ana).removeMember(chat, "acc-cat")
        for (d in listOf("ana1", "bob1")) f.catchUp(w.device(d))
        for (d in listOf("ana1", "bob1")) {
            assertEquals(listOf("acc-ana/ana1", "acc-bob/bob1"), w.device(d).groupIdentities("g:conv-0001").sorted(), d)
        }
        val posts = w.server.commitPosts.size
        for (d in listOf("ana1", "bob1")) { f.of(w.device(d)).reconcile("conv-0001"); f.catchUp(w.device(d)) }
        assertEquals(posts, w.server.commitPosts.size, "no re-add")
    }

    @Test
    fun anotherMembersJoinSucceedsWhileTheyArePresent() = runTest {
        val (w, f, chat) = groupWithBadLeaves()
        val ana = w.device("ana1")
        assertEquals(emptyList(), f.admin(ana).addMembers(chat, listOf("acc-eve")))
        ana.outbox.flush()
        val eve = w.device("eve1")
        f.catchUp(eve)
        assertNotNull(eve.repo.conversation("conv-0001"), "eve joined")
        assertEquals(listOf("acc-ana", "acc-bob", "acc-cat", "acc-eve"), eve.repo.groupMembers(chat).map { it.accountId }.sorted())
        assertTrue(eve.repo.members("conv-0001").none { it.identity.startsWith("mallory") })
    }

    @Test
    fun anAccountWithOnlyBadKeyPackagesIsNotAddedAndNotRetriedInALoop() = runTest {
        val w = world().also { it.upload(badFor = "acc-eve") }
        val f = GroupSyncFixture(w)
        val ana = w.device("ana1")
        val chat = ana.groups.create(listOf("acc-bob", "acc-cat"), "Book club", null).chatId
        ana.outbox.flush()
        for (d in listOf("ana1", "bob1", "cat1")) f.catchUp(w.device(d))
        val before = w.server.commitPosts.size
        assertEquals(listOf("acc-eve"), f.admin(ana).addMembers(chat, listOf("acc-eve")), "not added yet, like an account with no KeyPackage")
        for (i in 1..3) f.catchUp(ana)
        assertEquals(before, w.server.commitPosts.size, "no add commit, no remove commit")
        assertTrue(w.server.conversation("conv-0001")!!.members.none { it.startsWith("acc-eve/") })
    }

    @Test
    fun theOldExploitAccountSlashXSlashYIsNotTheAdmin() = runTest {
        val (w, _, _) = groupWithBadLeaves()
        val bob = w.device("bob1")
        val conversation = bob.repo.conversation("conv-0001")!!
        val raw = RawInboxRecord(9, "message", "conv-0001", null, 1, "", "", ByteArray(0), NOW)
        for (sender in listOf("acc-ana/x/y", "/acc-ana", "acc-ana/", "acc-ana")) {
            val incoming = Incoming.Application(GroupId(conversation.groupId), sender, ContentCodec.encode(ContentEnvelope.Text("m-$sender", NOW, "hi")), 1)
            bob.repo.transaction { bob.handler.apply(incoming, raw, bob.repo) }
            assertNull(bob.repo.message("m-$sender"), sender)
        }
    }

    @Test
    fun aBadLeafLeavesTheOneToOneSafetyNumberAsItWasAndIsRemovedByCleanUp() = runTest {
        val rig = Rig().start()
        val record = rig.ana1.manager.create("acc-bob")
        val bob = rig.bob1
        bob.processor.sync()
        val before = assertNotNull(bob.repo.safety("acc-ana")?.current)
        val group = GroupId(record.groupId)
        val bad = badKeyPackages()
        rig.ana1.manager.postCommitWithRetry(record.serverId, group, emptyList(), emptyList()) { rig.ana1.mls.add(bad, group) }
        bob.processor.sync()
        assertEquals(before, bob.repo.safety("acc-ana")?.current, "the number is the same with the bad leaves present")
        assertTrue(bob.repo.members(record.serverId).none { it.identity.startsWith("mallory") })
        // Clean-up (the contact-device reconcile, which also runs at app start, after a send and on a new device) removes them.
        val inGroup = { runBlocking { bob.mls.members(group) } }
        assertTrue(inGroup().any { it.startsWith("mallory") })
        bob.contactDevices.reconcile(record.serverId)
        assertEquals(listOf("acc-ana/ana1", "acc-ana/ana2", "acc-bob/bob1", "acc-bob/bob2"), inGroup().sorted(), "nothing that parses is removed")
        val posts = rig.server.commitPosts.size
        bob.contactDevices.reconcile(record.serverId)
        rig.ana1.processor.sync()
        assertEquals(posts, rig.server.commitPosts.size, "and nothing re-adds them")
        assertEquals(before, bob.repo.safety("acc-ana")?.current, "the number is still the same")
    }

    @Test
    fun theNumberKeepsThePinnedLooseAccountRuleForIdentitiesThatDoNotParse() {
        val keys = listOf(MemberKey("acc-a/d1", byteArrayOf(1)), MemberKey("acc-b/d2", byteArrayOf(2)))
        val plain = SafetyNumber.compute(keys, "acc-a", "acc-b")
        for (other in listOf("mallory", "mallory/x/y", "/acc-a")) {
            assertEquals(plain, SafetyNumber.compute(keys + MemberKey(other, byteArrayOf(3)), "acc-a", "acc-b"), other)
        }
        // Same rule as main and the Apple apps: the part before the first "/" decides the side, so these change the number.
        for (counted in listOf("acc-a/x/y", "acc-a/", "acc-b/x/y")) {
            assertNotEquals(plain, SafetyNumber.compute(keys + MemberKey(counted, byteArrayOf(3)), "acc-a", "acc-b"), counted)
        }
    }
}
