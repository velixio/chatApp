import AppCore
import Foundation
import LocalStore
import SecureMessagingCore
import ServerKit
import Testing
@testable import Messaging
import MessagingTestKit

private let escrowKey = Data(repeating: 7, count: 32)

private final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T { lock.withLock { stored } }
    func update(_ body: (inout T) -> Void) { lock.withLock { body(&stored) } }
}

private final class ProcessorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var processor: InboxProcessor?
    func set(_ p: InboxProcessor) { lock.withLock { processor = p } }
    func syncOnce() async throws -> Int {
        guard let p = lock.withLock({ processor }) else { return 0 }
        return try await p.syncOnce()
    }
}

/// One device with an inbox processor and a reconciler whose random wait is recorded and not slept.
private struct Node: Sendable {
    let device: TestDevice
    let processor: InboxProcessor
    let conversations: ConversationManager
    let reconciler: ContactDeviceReconciler
    let waits: Box<Int>

    var id: String { device.deviceID }
    func syncInbox() async throws { _ = try await processor.syncOnce() }
    var server: ServerClient { device.deps.server }
    func epoch(_ serverID: String) throws -> Int64 { try #require(try device.deps.repo.conversation(serverID: serverID)).epoch }
    func members(_ serverID: String) async throws -> [String] {
        try await device.deps.mls.members(of: GroupID(raw: try #require(try device.deps.repo.conversation(serverID: serverID)).groupID))
    }

    static func make(_ device: TestDevice, beforeSync: Box<(@Sendable () async -> Void)?>? = nil) -> Node {
        let box = ProcessorBox()
        let manager = ConversationManager(deps: device.deps, escrowKey: { escrowKey }, syncOnce: {
            await beforeSync?.value?()
            _ = try await box.syncOnce()
        })
        let processor = InboxProcessor(
            deps: device.deps, conversations: manager,
            handler: IncomingHandler(me: device.deps.me, now: device.deps.now, log: { _ in }))
        box.set(processor)
        let waits = Box(0)
        let reconciler = ContactDeviceReconciler(
            deps: device.deps, conversations: manager, delay: { waits.update { $0 += 1 }; return .zero }, sleep: { _ in })
        return Node(device: device, processor: processor, conversations: manager, reconciler: reconciler, waits: waits)
    }
}

private func upload(_ device: TestDevice, count: Int = 5) async throws {
    _ = try await device.deps.server.uploadKeyPackages(try await device.deps.mls.makeKeyPackages(count: count))
}

/// ana (one device) and bob (one device) share a direct conversation; ana also shares a group with bob and carol.
private struct Rig {
    let server: FakeServer
    let ana: Node, bob: Node, carol: Node
    let direct: String
    var clock: Box<Date>

    static func make(group: Bool = false) async throws -> Rig {
        let clock = Box(testEpochDate)
        let server = FakeServer()
        let now: @Sendable () -> Date = { clock.value }
        let a = await makeDevice(server, account: "acc-ana", username: "ana", now: now)
        let b = await makeDevice(server, account: "acc-bob", username: "bob")
        let c = await makeDevice(server, account: "acc-carol", username: "carol")
        for d in [a, b, c] { try await upload(d) }
        let ana = Node.make(a), bob = Node.make(b), carol = Node.make(c)
        let conv = try await ana.conversations.create(with: "acc-bob")
        try await bob.syncInbox()
        return Rig(server: server, ana: ana, bob: bob, carol: carol, direct: conv.serverID, clock: clock)
    }

    /// A rig whose ana runs `beforeSync` each time a stale epoch makes her read the inbox.
    static func make(beforeSync: Box<(@Sendable () async -> Void)?>) async throws -> Rig {
        let clock = Box(testEpochDate)
        let server = FakeServer()
        let a = await makeDevice(server, account: "acc-ana", username: "ana", now: { clock.value })
        let b = await makeDevice(server, account: "acc-bob", username: "bob")
        let c = await makeDevice(server, account: "acc-carol", username: "carol")
        for d in [a, b, c] { try await upload(d) }
        let ana = Node.make(a, beforeSync: beforeSync), bob = Node.make(b), carol = Node.make(c)
        let conv = try await ana.conversations.create(with: "acc-bob")
        try await bob.syncInbox()
        return Rig(server: server, ana: ana, bob: bob, carol: carol, direct: conv.serverID, clock: clock)
    }

    func newDevice(of account: String, username: String, keyPackages: Bool = true) async throws -> Node {
        let d = await makeDevice(server, account: account, username: username)
        if keyPackages { try await upload(d) }
        return Node.make(d)
    }
}

@Suite("ContactDeviceReconciler") struct ContactDeviceReconcilerTests {
    @Test func newContactDeviceIsAddedOnDevicesChanged() async throws {
        let rig = try await Rig.make()
        let events = await rig.server.events(for: rig.ana.id)
        let bob2 = try await rig.newDevice(of: "acc-bob", username: "bob")

        // The server told ana (a member device) about bob's new device.
        var heard: ServerEvent?
        for await event in events { heard = event; break }
        guard case .inbox(let item)? = heard else { Issue.record("no inbox event"); return }
        #expect(item.kind == "devices.changed" && item.accountID == "acc-bob" && item.conversations == [rig.direct])
        #expect(try await rig.ana.server.conversation(id: rig.direct).missingDevices == [bob2.id])

        await rig.ana.reconciler.devicesChanged(conversations: [rig.direct])

        #expect(await rig.server.memberDevices(of: rig.direct).contains(bob2.id))
        #expect(try await rig.ana.members(rig.direct).contains("acc-bob/\(bob2.id)"))
        #expect(try await rig.ana.server.conversation(id: rig.direct).missingDevices.isEmpty)
        #expect(rig.ana.waits.value == 1)   // the random wait ran once before committing
        // bob2 got a Welcome and joins; it gets nothing older.
        try await bob2.syncInbox()
        #expect(try await bob2.members(rig.direct).contains("acc-ana/\(rig.ana.id)"))
    }

    @Test func devicesChangedInboxItemTriggersTheFixAndIsNeverShown() async throws {
        let rig = try await Rig.make()
        let tasks = Box<[Task<Void, Never>]>([])
        let reconciler = rig.ana.reconciler
        // As the app wires it: start the reconcile and return (it reads the inbox itself).
        rig.ana.processor.setOnDevicesChanged { ids in
            tasks.update { $0.append(Task { await reconciler.devicesChanged(conversations: ids) }) }
        }
        let bob2 = try await rig.newDevice(of: "acc-bob", username: "bob")
        try await rig.ana.syncInbox()
        for task in tasks.value { await task.value }

        #expect(tasks.value.count == 1)
        #expect(await rig.server.memberDevices(of: rig.direct).contains(bob2.id))
        let repo = rig.ana.device.deps.repo
        #expect(try repo.rawItems(limit: 100).allSatisfy { $0.kind != "devices.changed" })
        // Acknowledged: the item does not come again.
        try await rig.ana.syncInbox()
        #expect(tasks.value.count == 1)
    }

    @Test func staleEpochRetryPostsOnlyTheDevicesTheRebuiltCommitHas() async throws {
        let hook = Box<(@Sendable () async -> Void)?>(nil)
        let rig = try await Rig.make(beforeSync: hook)
        let bob2 = try await rig.newDevice(of: "acc-bob", username: "bob")
        let bob3 = try await rig.newDevice(of: "acc-bob", username: "bob")
        await rig.server.rejectNextCommits(1)
        let bob = rig.bob.device
        let direct = rig.direct
        let bob2ID = bob2.id
        // While ana reads the inbox after the refusal, another device of bob's contact side adds bob2 alone.
        hook.update { $0 = {
            guard let record = try? bob.deps.repo.conversation(serverID: direct) else { return }
            let group = GroupID(raw: record.groupID)
            _ = try? await bob.deps.server.inbox(after: nil)
            guard let kp = try? await bob.deps.server.claimKeyPackages(accountID: "acc-bob", deviceIDs: [bob2ID]),
                  let bundle = try? await bob.deps.mls.add(keyPackages: kp.map(\.keyPackage), to: group),
                  let epoch = try? await bob.deps.mls.epoch(of: group) else { return }
            _ = try? await bob.deps.server.postCommit(
                conversationID: direct, epoch: epoch, commit: bundle.commit, welcome: bundle.welcome,
                addDevices: [bob2ID], removeDevices: [])
            try? await bob.deps.mls.commitAccepted(group)
        } }
        try await rig.ana.reconciler.reconcile(serverID: rig.direct)
        let adds = await rig.server.acceptedCommits().filter { $0.conversationID == rig.direct }.map(\.add).filter { !$0.isEmpty }
        // bob's commit added bob2; ana's retry added only bob3 (the list she first claimed had both).
        #expect(Array(adds.dropFirst()) == [[bob2.id], [bob3.id]])   // the first add is the chat's own creation
        #expect(await rig.server.memberDevices(of: rig.direct).contains(bob3.id))
    }

    @Test func ownDevicesAreLeftToDeviceSync() async throws {
        let rig = try await Rig.make()
        let ana2 = try await rig.newDevice(of: "acc-ana", username: "ana")
        let before = try rig.ana.epoch(rig.direct)
        await rig.ana.reconciler.devicesChanged(conversations: [rig.direct])
        #expect(await rig.server.memberDevices(of: rig.direct).contains(ana2.id) == false)
        #expect(try rig.ana.epoch(rig.direct) == before)
        // Added by DeviceSync, then stale: ana's own reconcile leaves it to DeviceSync (bob's side may remove it).
        try await DeviceSync(deps: rig.ana.device.deps, conversations: rig.ana.conversations, wipeMLS: {}).reconcileOwnDevices()
        try await rig.bob.syncInbox()
        #expect(await rig.server.memberDevices(of: rig.direct).contains(ana2.id))
        await rig.server.setStale(ana2.id)
        await rig.ana.reconciler.devicesChanged(conversations: [rig.direct])
        #expect(await rig.server.memberDevices(of: rig.direct).contains(ana2.id))
    }

    @Test func aChangeDuringARunRunsItOnceMore() async throws {
        let hook = Box<(@Sendable () async -> Void)?>(nil)
        let rig = try await Rig.make(beforeSync: hook)
        let bob2 = try await rig.newDevice(of: "acc-bob", username: "bob")
        let bob3ID = Box<String?>(nil)
        let reconciler = rig.ana.reconciler
        let direct = rig.direct
        let server = rig.server
        // The run is past its fetch (its commit is being retried) when bob3 appears and its item arrives.
        await server.rejectNextCommits(1)
        hook.update { $0 = {
            let d = await makeDevice(server, account: "acc-bob", username: "bob")
            _ = try? await d.deps.server.uploadKeyPackages(try await d.deps.mls.makeKeyPackages(count: 3))
            bob3ID.update { $0 = d.deviceID }
            Task { await reconciler.devicesChanged(conversations: [direct]) }
            try? await Task.sleep(for: .milliseconds(200))
        } }
        await rig.ana.reconciler.devicesChanged(conversations: [rig.direct])
        let members = await rig.server.memberDevices(of: rig.direct)
        #expect(members.contains(bob2.id))
        #expect(members.contains(try #require(bob3ID.value)))
    }

    @Test func hourlyRunIsRecordedEvenWhenAConversationIsGone() async throws {
        let rig = try await Rig.make()
        await rig.server.removeConversation(rig.direct)
        await rig.ana.reconciler.reconcileAllIfDue()
        let key = try rig.ana.device.deps.repo.get(ContactDeviceReconciler.lastAllKey)
        #expect(key != nil && key?.isEmpty == false)
    }

    @Test func beforeCallLeavesTheModeAnnouncementToTheNextSend() async throws {
        let rig = try await Rig.make()
        let bob2 = try await rig.newDevice(of: "acc-bob", username: "bob")
        let sent = await rig.server.storedMessages(in: rig.direct).count
        await rig.ana.reconciler.beforeCall(with: "acc-bob")
        try await Task.sleep(for: .milliseconds(200))
        #expect(await rig.server.memberDevices(of: rig.direct).contains(bob2.id))
        #expect(await rig.server.storedMessages(in: rig.direct).count == sent)
        #expect(try await rig.ana.conversations.isModePending(rig.direct))
    }

    @Test func nothingToDoMeansNoWaitAndNoCommit() async throws {
        let rig = try await Rig.make()
        let before = try rig.ana.epoch(rig.direct)
        await rig.ana.reconciler.devicesChanged(conversations: [rig.direct])
        #expect(rig.ana.waits.value == 0)
        #expect(try rig.ana.epoch(rig.direct) == before)
    }

    @Test func olderServerWithoutTheListsDoesNothing() async throws {
        let rig = try await Rig.make()
        _ = try await rig.newDevice(of: "acc-bob", username: "bob")
        await rig.server.setReportsDeviceLists(false)
        let before = try rig.ana.epoch(rig.direct)
        await rig.ana.reconciler.devicesChanged(conversations: [rig.direct])
        #expect(try rig.ana.epoch(rig.direct) == before)
    }

    @Test func staleDeviceIsRemoved() async throws {
        let rig = try await Rig.make()
        let bob2 = try await rig.newDevice(of: "acc-bob", username: "bob")
        await rig.ana.reconciler.devicesChanged(conversations: [rig.direct])
        #expect(await rig.server.memberDevices(of: rig.direct).contains(bob2.id))

        await rig.server.setStale(bob2.id)
        #expect(try await rig.ana.server.conversation(id: rig.direct).staleDevices == [bob2.id])
        await rig.ana.reconciler.devicesChanged(conversations: [rig.direct])

        #expect(await rig.server.memberDevices(of: rig.direct).contains(bob2.id) == false)
        #expect(try await rig.ana.members(rig.direct).contains("acc-bob/\(bob2.id)") == false)
        #expect(try await rig.ana.members(rig.direct).contains("acc-bob/\(rig.bob.id)"))
        // Nothing left to do: a second run changes nothing.
        let epoch = try rig.ana.epoch(rig.direct)
        await rig.ana.reconciler.devicesChanged(conversations: [rig.direct])
        #expect(try rig.ana.epoch(rig.direct) == epoch)
    }

    @Test func addAndRemoveTogether() async throws {
        let rig = try await Rig.make()
        let old = try await rig.newDevice(of: "acc-bob", username: "bob")
        await rig.ana.reconciler.devicesChanged(conversations: [rig.direct])
        await rig.server.setStale(old.id)
        let fresh = try await rig.newDevice(of: "acc-bob", username: "bob")
        await rig.ana.reconciler.devicesChanged(conversations: [rig.direct])
        let members = await rig.server.memberDevices(of: rig.direct)
        #expect(members.contains(fresh.id) && !members.contains(old.id))
    }

    @Test func staleEpochIsRetried() async throws {
        let rig = try await Rig.make()
        let bob2 = try await rig.newDevice(of: "acc-bob", username: "bob")
        await rig.server.rejectNextCommits(2)
        await rig.ana.reconciler.devicesChanged(conversations: [rig.direct])
        #expect(await rig.server.memberDevices(of: rig.direct).contains(bob2.id))
    }

    @Test func staleEpochGivesUpAfterThreeRetries() async throws {
        let rig = try await Rig.make()
        let bob2 = try await rig.newDevice(of: "acc-bob", username: "bob")
        await rig.server.rejectNextCommits(10)
        await #expect(throws: SyncError.epochConflict) { try await rig.ana.reconciler.reconcile(serverID: rig.direct) }
        #expect(await rig.server.memberDevices(of: rig.direct).contains(bob2.id) == false)
        // The next trigger works once the server accepts again.
        await rig.server.rejectNextCommits(0)
        await rig.ana.reconciler.devicesChanged(conversations: [rig.direct])
        #expect(await rig.server.memberDevices(of: rig.direct).contains(bob2.id))
    }

    @Test func deviceWithoutKeyPackageIsSkippedUntilItHasOne() async throws {
        let rig = try await Rig.make()
        let bob2 = try await rig.newDevice(of: "acc-bob", username: "bob", keyPackages: false)
        let before = try rig.ana.epoch(rig.direct)
        try await rig.ana.reconciler.reconcile(serverID: rig.direct)   // no throw
        #expect(try rig.ana.epoch(rig.direct) == before)
        #expect(await rig.server.memberDevices(of: rig.direct).contains(bob2.id) == false)

        try await upload(bob2.device)
        await rig.ana.reconciler.devicesChanged(conversations: [rig.direct])
        #expect(await rig.server.memberDevices(of: rig.direct).contains(bob2.id))
    }

    @Test func oneDeviceWithoutKeyPackageDoesNotBlockAnother() async throws {
        let rig = try await Rig.make()
        let noKP = try await rig.newDevice(of: "acc-bob", username: "bob", keyPackages: false)
        let ok = try await rig.newDevice(of: "acc-bob", username: "bob")
        await rig.ana.reconciler.devicesChanged(conversations: [rig.direct])
        let members = await rig.server.memberDevices(of: rig.direct)
        #expect(members.contains(ok.id) && !members.contains(noKP.id))
    }

    @Test func bothMembersRacing() async throws {
        let rig = try await Rig.make()
        let bob2 = try await rig.newDevice(of: "acc-bob", username: "bob")
        let before = try rig.ana.epoch(rig.direct)
        async let a: Void = rig.ana.reconciler.devicesChanged(conversations: [rig.direct])
        async let b: Void = rig.bob.reconciler.devicesChanged(conversations: [rig.direct])
        _ = await (a, b)
        try await rig.ana.syncInbox()
        try await rig.bob.syncInbox()

        let members = await rig.server.memberDevices(of: rig.direct)
        #expect(members.filter { $0 == bob2.id }.count == 1)
        // One add landed; the loser saw it done and committed nothing more.
        #expect(await rig.server.epoch(of: rig.direct) == UInt64(before) + 1)
        #expect(try await rig.ana.members(rig.direct) == rig.bob.members(rig.direct))
        #expect(try await rig.ana.server.conversation(id: rig.direct).missingDevices.isEmpty)
    }

    @Test func groupMissingAndStale() async throws {
        let rig = try await Rig.make()
        let made = try await rig.ana.conversations.createGroup(accounts: ["acc-bob", "acc-carol"], name: "Club", photo: nil)
        try await rig.bob.syncInbox()
        try await rig.carol.syncInbox()
        let group = made.conversationID
        let carol2 = try await rig.newDevice(of: "acc-carol", username: "carol")

        await rig.bob.reconciler.devicesChanged(conversations: [group])   // a member other than the creator fixes it
        #expect(await rig.server.memberDevices(of: group).contains(carol2.id))

        await rig.server.setStale(carol2.id)
        await rig.bob.reconciler.devicesChanged(conversations: [group])   // a member removes another member's stale device
        #expect(await rig.server.memberDevices(of: group).contains(carol2.id) == false)
        #expect(await rig.server.memberDevices(of: group).contains(rig.carol.id))
    }

    @Test func groupReconcileWaitsForTheGroupLock() async throws {
        let rig = try await Rig.make()
        let made = try await rig.ana.conversations.createGroup(accounts: ["acc-bob", "acc-carol"], name: "Club", photo: nil)
        let group = made.conversationID
        let carol2 = try await rig.newDevice(of: "acc-carol", username: "carol")

        await rig.ana.conversations.acquireGroup()   // a group sync or change is running
        let run = Task { try await rig.ana.reconciler.reconcile(serverID: group) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await rig.server.memberDevices(of: group).contains(carol2.id) == false)
        await rig.ana.conversations.releaseGroup()
        try await run.value
        #expect(await rig.server.memberDevices(of: group).contains(carol2.id))
        // The lock is free again afterwards.
        await rig.ana.conversations.acquireGroup()
        await rig.ana.conversations.releaseGroup()
    }

    @Test func appStartRunsAllConversationsAtMostOncePerHour() async throws {
        let rig = try await Rig.make()
        let bob2 = try await rig.newDevice(of: "acc-bob", username: "bob")
        await rig.ana.reconciler.reconcileAllIfDue()
        #expect(await rig.server.memberDevices(of: rig.direct).contains(bob2.id))

        let bob3 = try await rig.newDevice(of: "acc-bob", username: "bob")
        rig.clock.update { $0 = $0.addingTimeInterval(59 * 60) }
        await rig.ana.reconciler.reconcileAllIfDue()
        #expect(await rig.server.memberDevices(of: rig.direct).contains(bob3.id) == false)

        rig.clock.update { $0 = $0.addingTimeInterval(2 * 60) }
        await rig.ana.reconciler.reconcileAllIfDue()
        #expect(await rig.server.memberDevices(of: rig.direct).contains(bob3.id))
    }

    @Test func beforeCallFixesAtOnceWithoutTheRandomWait() async throws {
        let rig = try await Rig.make()
        let bob2 = try await rig.newDevice(of: "acc-bob", username: "bob")
        await rig.ana.reconciler.beforeCall(with: "acc-bob")
        #expect(await rig.server.memberDevices(of: rig.direct).contains(bob2.id))
        #expect(rig.ana.waits.value == 0)
        // A group id is not a contact: nothing happens and nothing throws.
        await rig.ana.reconciler.beforeCall(with: "g:none")
    }

    @Test func sendReplyNamesMissingDevicesAndTriggersTheFix() async throws {
        let rig = try await Rig.make()
        let bob2 = try await rig.newDevice(of: "acc-bob", username: "bob")
        let record = try #require(try rig.ana.device.deps.repo.conversation(serverID: rig.direct))
        let group = GroupID(raw: record.groupID)
        let (ciphertext, epoch) = try await rig.ana.device.deps.mls.encrypt(Data("x".utf8), in: group)
        let posted = try await rig.ana.server.postMessageResult(
            conversationID: rig.direct, epoch: epoch, ciphertext: ciphertext, escrow: nil, clientMsgID: "m1")
        #expect(posted.missingDevices == [bob2.id])   // delivered to the others all the same

        await rig.ana.reconciler.sendReportedMissing(serverID: rig.direct, devices: [])   // empty: nothing
        #expect(await rig.server.memberDevices(of: rig.direct).contains(bob2.id) == false)
        await rig.ana.reconciler.sendReportedMissing(serverID: rig.direct, devices: posted.missingDevices)
        #expect(await rig.server.memberDevices(of: rig.direct).contains(bob2.id))
    }

    @Test func outboxReportsMissingDevicesFromTheSendReply() async throws {
        let p = try await makePair(serverMode: "e2ee", inner: "e2ee")
        let bob2 = await p.server.registerDevice(account: "acc-bob", username: "bob")
        let heard = Box<[(String, [String])]>([])
        let outbox = Outbox(
            deps: p.ana.deps, conversations: p.conversations, readReceiptsEnabled: { true },
            onMissingDevices: { id, devices in heard.update { $0.append((id, devices)) } })
        let env = p.envelope("hello")
        try await outbox.enqueue(env, chatID: p.chatID)
        try await outbox.flush()
        #expect(try p.repo.message(id: env.id)?.status == "sent")
        #expect(heard.value.count == 1)
        #expect(heard.value.first?.0 == p.conversation.serverID)
        #expect(heard.value.first?.1 == [bob2])
    }
}
