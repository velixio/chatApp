package org.example.app.messaging.sync

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import kotlinx.coroutines.test.runTest
import org.example.app.contracts.GroupId
import org.example.app.messaging.content.ContentEnvelope
import org.example.app.messaging.ports.ConversationRecord

class ContactDeviceSyncTest {
    /** ana1 created the conversation with bob; ana2, bob1 and bob2 joined it. */
    private suspend fun joined(): Pair<Rig, ConversationRecord> {
        val rig = Rig().start()
        val record = rig.ana1.manager.create("acc-bob")
        listOf(rig.ana2, rig.bob1, rig.bob2).forEach { it.processor.sync() }
        return rig to record
    }

    private suspend fun newBobDevice(rig: Rig, keyPackages: Int = 3): TestDevice {
        val bob3 = TestDevice(rig.server, "acc-bob", "bob3", rig.escrowKeys.publicKey)
        bob3.api.uploadKeyPackages(if (keyPackages == 0) emptyList() else bob3.mls.makeKeyPackages(keyPackages))
        return bob3
    }

    private suspend fun members(d: TestDevice, record: ConversationRecord) = d.mls.members(GroupId(record.groupId))

    @Test
    fun newContactDeviceIsAddedAndGetsLaterMessages() = runTest {
        val (rig, record) = joined()
        val bob3 = newBobDevice(rig)
        // ana1 learns of it (devices.changed names the conversation).
        rig.ana1.contactDevices.reconcile(listOf(record.serverId))
        assertTrue("acc-bob/bob3" in members(rig.ana1, record))
        bob3.processor.sync()
        assertTrue(bob3.repo.conversation(record.serverId) != null)
        // It gets what is sent after it was added.
        rig.ana1.send(rig.ana1.repo.conversation(record.serverId)!!, ContentEnvelope.Text("after", NOW, "hi"))
        bob3.processor.sync()
        assertTrue(bob3.repo.messages("acc-ana", null, 20).any { it.id == "after" && !it.undecryptable })
        // Nothing left to do: a second reconcile posts no commit.
        val commits = rig.server.commitPosts.size
        rig.ana1.contactDevices.reconcile(record.serverId)
        assertEquals(commits, rig.server.commitPosts.size)
        rig.assertLockDiscipline()
    }

    @Test
    fun staleContactDeviceIsRemoved() = runTest {
        val (rig, record) = joined()
        rig.server.markStale("acc-bob", "bob2")
        rig.ana1.contactDevices.reconcile(record.serverId)
        val now = members(rig.ana1, record)
        assertFalse("acc-bob/bob2" in now)
        assertTrue("acc-bob/bob1" in now)
        rig.bob1.processor.sync()
        assertFalse("acc-bob/bob2" in members(rig.bob1, record))
        rig.assertLockDiscipline()
    }

    @Test
    fun addAndRemoveTogether() = runTest {
        val (rig, record) = joined()
        val bob3 = newBobDevice(rig)
        rig.server.markStale("acc-bob", "bob2")
        rig.ana1.contactDevices.reconcile(record.serverId)
        val now = members(rig.ana1, record)
        assertTrue("acc-bob/bob3" in now)
        assertFalse("acc-bob/bob2" in now)
        bob3.processor.sync()
        assertTrue(bob3.repo.conversation(record.serverId) != null)
    }

    @Test
    fun staleEpochIsRetried() = runTest {
        val (rig, record) = joined()
        newBobDevice(rig)
        val before = rig.server.commitPosts.size
        rig.server.rejectNextCommits = 2
        rig.ana1.contactDevices.reconcile(record.serverId)
        assertTrue("acc-bob/bob3" in members(rig.ana1, record))
        assertEquals(3, rig.server.commitPosts.size - before, "two refused, one accepted")
    }

    @Test
    fun staleEpochGivesUpAfterThreeRetries() = runTest {
        val (rig, record) = joined()
        newBobDevice(rig)
        val before = rig.server.commitPosts.size
        rig.server.rejectNextCommits = 100
        rig.ana1.contactDevices.reconcile(record.serverId) // logged, not thrown
        assertFalse("acc-bob/bob3" in members(rig.ana1, record))
        assertEquals(4, rig.server.commitPosts.size - before, "one try and three retries")
    }

    @Test
    fun deviceWithoutKeyPackageIsSkippedAndRetriedLater() = runTest {
        val (rig, record) = joined()
        val bob3 = newBobDevice(rig, keyPackages = 0)
        val commits = rig.server.commitPosts.size
        rig.ana1.contactDevices.reconcile(record.serverId)
        assertEquals(commits, rig.server.commitPosts.size)
        assertFalse("acc-bob/bob3" in members(rig.ana1, record))
        // It uploads KeyPackages; the next trigger adds it.
        bob3.api.uploadKeyPackages(bob3.mls.makeKeyPackages(2))
        rig.ana1.contactDevices.reconcile(record.serverId)
        assertTrue("acc-bob/bob3" in members(rig.ana1, record))
    }

    @Test
    fun bothMembersRacingAddTheDeviceOnce() = runTest {
        val (rig, record) = joined()
        val bob3 = newBobDevice(rig)
        val epochBefore = rig.server.conversation(record.serverId)!!.epoch
        var inner = false
        // ana2 has fetched the conversation and is claiming bob3's KeyPackage when ana1 commits the same add first.
        rig.server.onCall = { identity, call ->
            if (identity == "acc-ana/ana2" && call == "claimKeyPackages" && !inner) {
                inner = true
                rig.ana1.contactDevices.reconcile(record.serverId)
            }
        }
        rig.ana2.contactDevices.reconcile(record.serverId)
        rig.server.onCall = null
        assertTrue(inner)
        assertEquals(1, members(rig.ana2, record).count { it == "acc-bob/bob3" })
        rig.ana1.processor.sync()
        assertEquals(members(rig.ana1, record).toSet(), members(rig.ana2, record).toSet())
        assertEquals(epochBefore + 1, rig.server.conversation(record.serverId)!!.epoch, "one add, not two")
        bob3.processor.sync()
        assertTrue(bob3.repo.conversation(record.serverId) != null)
        rig.assertLockDiscipline()
    }

    @Test
    fun sendAnswerWithMissingDevicesIsReported() = runTest {
        val (rig, record) = joined()
        newBobDevice(rig)
        rig.ana1.outbox.enqueue(ContentEnvelope.Text("m-1", NOW, "hi"), "acc-bob")
        rig.ana1.outbox.flush()
        assertEquals("sent", rig.ana1.repo.message("m-1")?.status)
        assertEquals(listOf(record.serverId), rig.ana1.missingDeviceReports)
        rig.ana1.contactDevices.reconcile(rig.ana1.missingDeviceReports.single())
        rig.ana1.outbox.enqueue(ContentEnvelope.Text("m-2", NOW, "again"), "acc-bob")
        rig.ana1.outbox.flush()
        assertEquals(1, rig.ana1.missingDeviceReports.size, "nothing missing any more")
    }

    @Test
    fun devicesChangedInboxItemIsHandedOverAndAcked() = runTest {
        val (rig, record) = joined()
        val seen = mutableListOf<Pair<String, List<String>>>()
        rig.ana1.processor.onDevicesChanged = { seen += it.accountId to it.conversations }
        val bob3 = newBobDevice(rig)
        rig.server.inject("acc-ana/ana1") { cursor ->
            org.example.app.contracts.InboxItem(
                cursor, "devices.changed", record.serverId, null, 0, "acc-bob", "bob3", ByteArray(0), java.time.Instant.EPOCH,
                devicesAccountId = "acc-bob", devicesConversations = listOf(record.serverId),
            )
        }
        rig.ana1.processor.sync()
        assertEquals(listOf("acc-bob" to listOf(record.serverId)), seen)
        assertTrue(rig.server.pending("acc-ana/ana1").isEmpty() || rig.ana1.repo.rawItems(10).isEmpty(), "never stored as a message")
        rig.ana1.contactDevices.reconcile(seen.single().second)
        assertTrue("acc-bob/bob3" in members(rig.ana1, record))
        bob3.processor.sync()
        assertTrue(bob3.repo.conversation(record.serverId) != null)
    }

    @Test
    fun appStartReconcilesAllChatsAtMostOncePerHour() = runTest {
        val (rig, record) = joined()
        newBobDevice(rig)
        rig.ana1.contactDevices.reconcileAll()
        assertTrue("acc-bob/bob3" in members(rig.ana1, record))
        val bob4 = TestDevice(rig.server, "acc-bob", "bob4", rig.escrowKeys.publicKey)
        bob4.api.uploadKeyPackages(bob4.mls.makeKeyPackages(2))
        rig.ana1.contactDevices.reconcileAll()
        assertFalse("acc-bob/bob4" in members(rig.ana1, record), "less than an hour later")
        rig.ana1.nowMs += ContactDeviceSync.ALL_EVERY_MS
        rig.ana1.contactDevices.reconcileAll()
        assertTrue("acc-bob/bob4" in members(rig.ana1, record))
    }

    @Test
    fun beforeACallTheContactsDevicesAreAdded() = runTest {
        val (rig, record) = joined()
        newBobDevice(rig)
        rig.ana1.contactDevices.reconcileForCall("acc-bob")
        assertTrue("acc-bob/bob3" in members(rig.ana1, record))
    }

    @Test
    fun ownAccountDevicesAreLeftToDeviceSync() = runTest {
        val (rig, record) = joined()
        val ana3 = TestDevice(rig.server, "acc-ana", "ana3", rig.escrowKeys.publicKey)
        ana3.api.uploadKeyPackages(ana3.mls.makeKeyPackages(2))
        rig.server.markStale("acc-ana", "ana2")
        val commits = rig.server.commitPosts.size
        rig.ana1.contactDevices.reconcile(record.serverId)
        assertEquals(commits, rig.server.commitPosts.size, "no commit for own devices")
        assertFalse("acc-ana/ana3" in members(rig.ana1, record))
        assertTrue("acc-ana/ana2" in members(rig.ana1, record))
    }

    @Test
    fun commitNamesOnlyTheDevicesActuallyInIt() = runTest {
        val (rig, record) = joined()
        newBobDevice(rig)
        val bob4 = TestDevice(rig.server, "acc-bob", "bob4", rig.escrowKeys.publicKey)
        bob4.api.uploadKeyPackages(bob4.mls.makeKeyPackages(2))
        var done = false
        // Before ana1's commit lands, bob1 adds bob4 itself: ana1's commit is refused and rebuilt without bob4.
        rig.server.onCall = { identity, call ->
            if (identity == "acc-ana/ana1" && call == "postCommit" && !done) {
                done = true
                val group = GroupId(record.groupId)
                val kp = rig.bob1.api.claimKeyPackages("acc-bob", listOf("bob4"))
                val bundle = rig.bob1.lock.withLock { rig.bob1.mls.add(kp.values.toList(), group) }
                rig.bob1.api.postCommit(record.serverId, rig.bob1.mls.epoch(group), bundle.commit, bundle.welcome, listOf("bob4"), emptyList())
            }
        }
        val before = rig.server.commitAdds.size
        rig.ana1.contactDevices.reconcile(record.serverId)
        rig.server.onCall = null
        val adds = rig.server.commitAdds.drop(before)
        assertEquals(listOf("bob3"), adds.last().sorted(), "the rebuilt commit names only bob3")
        assertTrue("acc-bob/bob3" in members(rig.ana1, record))
    }

    @Test
    fun aTriggerForAConversationAlreadyQueuedIsDropped() = runTest {
        val (rig, record) = joined()
        newBobDevice(rig)
        var inner = 0
        rig.server.onCall = { identity, call ->
            if (identity == "acc-ana/ana1" && call == "conversation" && inner == 0) {
                inner += 1
                rig.ana1.contactDevices.reconcile(record.serverId) // while the first one runs
            }
        }
        val before = rig.server.calls.count { it == "acc-ana/ana1 conversation" }
        rig.ana1.contactDevices.reconcile(record.serverId)
        rig.server.onCall = null
        assertEquals(1, rig.server.calls.count { it == "acc-ana/ana1 conversation" } - before, "the second trigger did not fetch")
    }
}
