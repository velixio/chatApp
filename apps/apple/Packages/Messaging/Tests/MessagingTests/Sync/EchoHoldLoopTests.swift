#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import AppCore
import Foundation
import LocalStore
import SecureMessagingCore
import ServerKit
import Testing
@testable import Messaging
import MessagingTestKit

private actor NoControls: ControlSender {
    func sendControl(_ body: ContentEnvelope.Body, chatID: String) async {}
}

private struct DevicesDown: HTTPTransport {
    let inner: HTTPTransport
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if request.url?.path == "/v1/devices" { throw URLError(.notConnectedToInternet) }
        return try await inner.send(request)
    }
}

private func post(_ sender: TestDevice, _ record: ConversationRecord, _ body: ContentEnvelope.Body, id: String) async throws {
    let envelope = ContentEnvelope(id: id, at: 1_700_000_000_000, body: body)
    let (ciphertext, epoch) = try await sender.deps.mls.encrypt(envelope.encoded(), in: GroupID(raw: record.groupID))
    _ = try await sender.deps.server.postMessage(
        conversationID: record.serverID, epoch: epoch, ciphertext: ciphertext, escrow: nil, clientMsgID: id)
}

private func processor(_ deps: MessagingDeps) -> InboxProcessor {
    InboxProcessor(
        deps: deps, conversations: ConversationManager(deps: deps),
        handler: IncomingHandler(me: deps.me, now: deps.now, log: { _ in }), controls: NoControls())
}

/// Commit echoes, a held conversation, and the notification extension leaving my own devices' items to the app.
@Suite("TestEchoHoldAndExtension") struct TestEchoHoldAndExtension {
    private struct Rig {
        let server: FakeServer
        let ana1: TestDevice, ana2: TestDevice, bob: TestDevice, carol: TestDevice
        let withBob: ConversationRecord, withCarol: ConversationRecord
    }

    private func rig() async throws -> Rig {
        let server = FakeServer()
        let ana1 = await makeDevice(server, account: "acc-ana", username: "ana")
        let ana2 = await makeDevice(server, account: "acc-ana", username: "ana")
        let bob = await makeDevice(server, account: "acc-bob", username: "bob")
        let carol = await makeDevice(server, account: "acc-carol", username: "carol")
        for device in [ana1, ana2, bob, carol] {
            _ = try await device.deps.server.uploadKeyPackages(try await device.deps.mls.makeKeyPackages(count: 5))
        }
        let manager = ConversationManager(deps: ana1.deps, escrowKey: { Data(repeating: 7, count: 32) })
        let withBob = try await manager.create(with: "acc-bob")
        let withCarol = try await manager.create(with: "acc-carol")
        _ = try await processor(ana2.deps).syncOnce()
        _ = try await processor(bob.deps).syncOnce()
        _ = try await processor(carol.deps).syncOnce()
        return Rig(server: server, ana1: ana1, ana2: ana2, bob: bob, carol: carol, withBob: withBob, withCarol: withCarol)
    }

    // MARK: duplicate commit

    /// bob's engine has taken a commit that ana1 posted; its inbox item is then a duplicate for the engine.
    private func duplicateCommit(_ rig: Rig, storedEpochFollowsEngine: Bool) async throws {
        let extra = FakeMLSEngine(identity: "acc-bob/extra")
        let group = GroupID(raw: rig.withBob.groupID)
        let manager = ConversationManager(deps: rig.ana1.deps)
        _ = try await manager.postCommitWithRetry(serverID: rig.withBob.serverID, group: group) {
            (try await rig.ana1.deps.mls.add(keyPackages: try await extra.makeKeyPackages(count: 1), to: group), [], [])
        }
        let item = try #require(try await rig.bob.deps.server.inbox(after: nil).items.first { $0.kind == "commit" })
        _ = try await rig.bob.deps.mls.process(item.payload)
        if storedEpochFollowsEngine {
            try rig.bob.deps.repo.setEpoch(serverID: rig.withBob.serverID, Int64(try await rig.bob.deps.mls.epoch(of: group)))
        }
        _ = try await processor(rig.bob.deps).syncOnce()
    }

    @Test func aCommitOlderThanTheStoredEpochIsAppliedNotUndecryptable() async throws {
        let rig = try await rig()
        try await duplicateCommit(rig, storedEpochFollowsEngine: true)
        let rows = try rig.bob.deps.repo.messages(chatID: "acc-ana", before: nil, limit: 20)
        #expect(!rows.contains { $0.undecryptable })
        #expect(try rig.bob.deps.repo.rawItems(limit: 10).isEmpty)
    }

    @Test func aDuplicateCommitAtTheStoredEpochKeepsTheEarlierBehaviour() async throws {
        let rig = try await rig()
        try await duplicateCommit(rig, storedEpochFollowsEngine: false)
        // As before this branch: a rejected commit is parked (not counted as applied), and the queue moves on.
        let rows = try rig.bob.deps.repo.messages(chatID: "acc-ana", before: nil, limit: 20)
        #expect(rows.contains { $0.undecryptable })
        #expect(try rig.bob.deps.repo.rawItems(limit: 10).isEmpty)
    }

    // MARK: held conversation

    @Test func anItemWaitingForTheDeviceListHoldsOnlyItsConversation() async throws {
        let rig = try await rig()
        var deps = rig.ana1.deps
        deps.server = ServerClient(
            host: FakeServer.host,
            session: SessionStore(storage: MemorySessionStorage(Session(
                host: FakeServer.host, accountID: "acc-ana", deviceID: rig.ana1.deviceID, token: "test.acc-ana.\(rig.ana1.deviceID)"))),
            transport: DevicesDown(inner: await rig.server.transport(for: rig.ana1)))
        // First (lowest cursor): my other device in the chat with bob. Then carol writes in the other chat.
        try await post(rig.ana2, rig.withBob, .text("from my new phone", replyTo: nil), id: "own-1")
        try await post(rig.carol, rig.withCarol, .text("hi ana", replyTo: nil), id: "carol-1")
        let repo = deps.repo
        _ = try? await processor(deps).syncOnce()
        #expect(try repo.message(id: "carol-1") != nil)
        #expect(try repo.message(id: "own-1") == nil)
        #expect(try repo.rawItems(limit: 10).map(\.conversationID) == [rig.withBob.serverID])
    }

    @Test func aDeviceLinkedAfterTheLastListReadIsHeldNotDropped() async throws {
        let rig = try await rig()
        let repo = rig.ana1.deps.repo
        // The list was read just now (at the test clock) and does not hold ana2 yet.
        try OwnDevices.store([rig.ana1.deviceID], repo: repo, now: rig.ana1.deps.now())
        try await post(rig.ana2, rig.withBob, .text("from my new mac", replyTo: nil), id: "new-1")
        _ = try? await processor(rig.ana1.deps).syncOnce()
        // Not judged against a list that may be older than the device: held, not dropped.
        #expect(try repo.message(id: "new-1") == nil)
        #expect(try repo.rawItems(limit: 10).count == 1)
        // The throttle window passes: the list is read again, now with ana2, and the message goes through.
        try OwnDevices.store([rig.ana1.deviceID], repo: repo, now: rig.ana1.deps.now().addingTimeInterval(-60))
        _ = try? await processor(rig.ana1.deps).syncOnce()
        #expect(try repo.message(id: "new-1") != nil)
        #expect(OwnDevices.isListed(rig.ana2.deviceID, repo: repo))
    }

    // MARK: notification extension

    @Test func theExtensionLeavesAnUnlistedOwnDevicesMessageUnconsumedForTheApp() async throws {
        let rig = try await rig()
        let deps = rig.ana1.deps
        let envelope = ContentEnvelope(id: "own-2", at: 1_700_000_000_000, body: .react(target: "x", emoji: "👍"))
        let ciphertext = try await rig.ana2.deps.mls.encrypt(envelope.encoded(), in: GroupID(raw: rig.withBob.groupID)).ciphertext
        var padded = Data([UInt8(ciphertext.count >> 8), UInt8(ciphertext.count & 0xff)]) + ciphertext
        if padded.count < 256 { padded += Data(repeating: 0, count: 256 - padded.count) }
        let handler = IncomingHandler(me: deps.me, now: deps.now, log: { _ in })
        let extensionProcessor = NotificationProcessor(
            deps: deps, handler: handler, inbox: NoInboxSync(), conversations: NoConversationsHere())
        let deadline = testEpochDate.addingTimeInterval(20)
        // The cached list is empty (an upgrade): nothing is processed, the message key is not used.
        #expect(await extensionProcessor.process(pushData: padded, deadline: deadline) == .fallback)
        #expect(!(try deps.repo.isProcessed(hash: PortableSHA256.hash(ciphertext))))
        // The app (or a later list) makes the device known; the very same message now decrypts, so the key was never consumed.
        try OwnDevices.store([rig.ana1.deviceID, rig.ana2.deviceID], repo: deps.repo, now: deps.now())
        _ = await extensionProcessor.process(pushData: padded, deadline: deadline)
        #expect(try deps.repo.isProcessed(hash: PortableSHA256.hash(ciphertext)))
    }
}

private struct NoInboxSync: InboxSyncing {
    func syncOnce(maxItems: Int) async throws -> Int { 0 }
}

private struct NoConversationsHere: ConversationManaging {
    func preferredConversation(with peer: String) async throws -> ConversationRecord { throw MLSError.unknownGroup }
    func handleStaleEpoch(_ conversation: ConversationRecord) async throws {}
}

/// A listed account whose KeyPackages give leaves it was not claimed for must be removed once and not added again.
@Suite("TestAddedLeafLoop") struct TestAddedLeafLoop {
    private func claims(_ server: FakeServer) async -> Int {
        await server.requests().filter { $0.contains("keypackages/claim") }.count
    }

    @Test func aGroupMemberWithOnlyBadKeyPackagesIsRemovedOnceAndNotAddedAgainForADay() async throws {
        let rig = try await GroupRig.make(without: ["acc-cy"])
        let ana = rig.ana
        let manager = rig.manager(ana)
        let made = try await manager.createGroup(accounts: ["acc-bob", "acc-cy"], name: "Book club", photo: nil)
        let record = try #require(try ana.deps.repo.conversations(chatID: made.chatID).first)
        let group = GroupID(raw: record.groupID)
        // cy is on the server's member list; every package it publishes gives a leaf that is not "acc-cy/<device>".
        for (index, device) in rig.cy.enumerated() {
            _ = try await device.deps.server.uploadKeyPackages(try await FakeMLSEngine(identity: "x\(index)").makeKeyPackages(count: 30))
        }
        func accounts() async throws -> Set<String> {
            Set(try await ana.deps.mls.members(of: group).map(GroupSyncPlan.account(of:)))
        }
        let start = try await ana.deps.mls.epoch(of: group)
        try await manager.reconcileGroup(conversationID: made.conversationID, actor: nil)
        // One add and one remove, and the bad leaf is gone.
        let afterFirst = try await ana.deps.mls.epoch(of: group)
        #expect(afterFirst == start + 2)
        let remaining = try await accounts()
        #expect(!remaining.contains("x") && !remaining.contains("acc-cy"))
        let firstClaims = await claims(rig.server)
        // Every further run, from any admin device of this store, does nothing: no claim, no commit.
        for _ in 0..<3 { try await manager.reconcileGroup(conversationID: made.conversationID, actor: nil) }
        #expect(try await ana.deps.mls.epoch(of: group) == afterFirst)
        #expect(await claims(rig.server) == firstClaims)
        // After a day it is tried once more (and removed again).
        let old = Date(timeIntervalSince1970: testEpochDate.timeIntervalSince1970 - 25 * 3600)
        let stamp = Data(String(Int64(old.timeIntervalSince1970 * 1000)).utf8)
        try ana.deps.repo.set("kp.skipAccount.acc-cy", stamp)
        try await manager.reconcileGroup(conversationID: made.conversationID, actor: nil)
        #expect(await claims(rig.server) == firstClaims + 1)
        #expect(try await ana.deps.mls.epoch(of: group) == afterFirst + 2)
        #expect(try await !accounts().contains("x"))
    }

    @Test func anOwnDeviceWithABadKeyPackageIsRemovedOnceAndNotAddedAgainForADay() async throws {
        let server = FakeServer()
        let ana1 = await makeDevice(server, account: "acc-ana", username: "ana")
        let ana2 = await makeDevice(server, account: "acc-ana", username: "ana")
        let bob = await makeDevice(server, account: "acc-bob", username: "bob")
        for device in [ana1, bob] {
            _ = try await device.deps.server.uploadKeyPackages(try await device.deps.mls.makeKeyPackages(count: 5))
        }
        let record = try await ConversationManager(deps: ana1.deps, escrowKey: { Data(repeating: 7, count: 32) }).create(with: "acc-bob")
        let group = GroupID(raw: record.groupID)
        _ = try await ana2.deps.server.uploadKeyPackages(try await FakeMLSEngine(identity: "x").makeKeyPackages(count: 20))
        let sync = DeviceSync(deps: ana1.deps, conversations: ConversationManager(deps: ana1.deps), wipeMLS: {})
        let start = try await ana1.deps.mls.epoch(of: group)
        try await sync.reconcileOwnDevices()
        // The bad leaf came in with the add and went out again at once.
        #expect(try await ana1.deps.mls.epoch(of: group) == start + 2)
        #expect(try await !ana1.deps.mls.members(of: group).contains("x"))
        let firstClaims = await claims(server)
        for _ in 0..<3 { try await sync.reconcileOwnDevices() }
        #expect(try await ana1.deps.mls.epoch(of: group) == start + 2)
        #expect(await claims(server) == firstClaims)
        // After a day: once more.
        let old = Date(timeIntervalSince1970: testEpochDate.timeIntervalSince1970 - 25 * 3600)
        try ana1.deps.repo.set("kp.skip.acc-ana/\(ana2.deviceID)", Data(String(Int64(old.timeIntervalSince1970 * 1000)).utf8))
        try await sync.reconcileOwnDevices()
        #expect(await claims(server) == firstClaims + 1)
        #expect(try await ana1.deps.mls.epoch(of: group) == start + 4)
    }

    @Test func aLeafNamedForAnotherAccountOfTheGroupIsRemoved() async throws {
        let rig = try await GroupRig.make(without: ["acc-cy"])
        let ana = rig.ana
        let manager = rig.manager(ana)
        let made = try await manager.createGroup(accounts: ["acc-bob", "acc-cy"], name: "Book club", photo: nil)
        let record = try #require(try ana.deps.repo.conversations(chatID: made.chatID).first)
        let group = GroupID(raw: record.groupID)
        // cy's KeyPackages name bob's account: a member's account, but not the one claimed for.
        for (index, device) in rig.cy.enumerated() {
            _ = try await device.deps.server.uploadKeyPackages(
                try await FakeMLSEngine(identity: "acc-bob/evil\(index)").makeKeyPackages(count: 5))
        }
        try await manager.reconcileGroup(conversationID: made.conversationID, actor: nil)
        let members = try await ana.deps.mls.members(of: group)
        #expect(!members.contains { $0.hasPrefix("acc-bob/evil") })
    }

    @Test func aPeersConcurrentAddMergedDuringMyRetryIsLeftAlone() async throws {
        let server = FakeServer()
        let ana1 = await makeDevice(server, account: "acc-ana", username: "ana")
        let bob = await makeDevice(server, account: "acc-bob", username: "bob")
        for device in [ana1, bob] {
            _ = try await device.deps.server.uploadKeyPackages(try await device.deps.mls.makeKeyPackages(count: 5))
        }
        let record = try await ConversationManager(deps: ana1.deps, escrowKey: { Data(repeating: 7, count: 32) }).create(with: "acc-bob")
        let group = GroupID(raw: record.groupID)
        // bob takes the group's first commit, then adds a device of his own while ana1 has not read the inbox.
        let bobProcessor = InboxProcessor(
            deps: bob.deps, conversations: ConversationManager(deps: bob.deps),
            handler: IncomingHandler(me: bob.deps.me, now: bob.deps.now, log: { _ in }), controls: NoControls())
        _ = try await bobProcessor.syncOnce()
        let extra = FakeMLSEngine(identity: "acc-bob/dev-9")
        _ = try await ConversationManager(deps: bob.deps).postCommitWithRetry(serverID: record.serverID, group: group) {
            (try await bob.deps.mls.add(keyPackages: try await extra.makeKeyPackages(count: 1), to: group), [], [])
        }
        // ana links a new device and syncs: her add is stale first, merges bob's commit, then goes through.
        let ana2 = await makeDevice(server, account: "acc-ana", username: "ana")
        _ = try await ana2.deps.server.uploadKeyPackages(try await ana2.deps.mls.makeKeyPackages(count: 5))
        let anaInbox = processor(ana1.deps)
        let sync = DeviceSync(
            deps: ana1.deps, conversations: ConversationManager(deps: ana1.deps, syncOnce: { _ = try await anaInbox.syncOnce() }),
            wipeMLS: {})
        try await sync.reconcileOwnDevices()
        let members = try await ana1.deps.mls.members(of: group)
        #expect(members.contains("acc-ana/\(ana2.deviceID)"))
        #expect(members.contains("acc-bob/dev-9"))
    }
}
