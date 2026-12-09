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

/// A leaf named `<myAccount>/<anything>` is not one of my devices unless the device ID is on my device list.
@Suite("TestOwnDeviceVerification") struct TestOwnDeviceVerification {
    private let group = GroupID(raw: Data(repeating: 0xA, count: 16))

    private struct Rig {
        let repo: Repository
        let handler: IncomingHandler
        let now: Date
    }

    private func rig(listed: [String] = []) async throws -> Rig {
        let server = FakeServer()
        let me = await makeDevice(server, account: "acc-me", username: "me")
        let repo = me.deps.repo
        try repo.upsertChat(ChatRecord(id: "acc-ana", isRequest: false, unread: 0, muted: false, lastActivity: testEpochDate))
        try repo.upsertConversation(ConversationRecord(
            serverID: "conv-a", chatID: "acc-ana", groupID: group.raw, mode: "e2ee", innerMode: "e2ee",
            modeMismatch: false, epoch: 5, active: true, createdAt: testEpochDate))
        if !listed.isEmpty { try OwnDevices.store(listed + [me.deps.me.deviceID], repo: repo, now: testEpochDate) }
        return Rig(repo: repo, handler: IncomingHandler(me: me.deps.me, now: me.deps.now, log: { _ in }), now: me.deps.now())
    }

    private func raw(_ cursor: Int64 = 1) -> RawInboxRecord {
        RawInboxRecord(cursor: cursor, kind: "message", conversationID: "conv-a", seq: nil, epoch: 5, senderAccount: "acc-me",
                       senderDevice: "x", payload: Data(), sentAt: testEpochDate)
    }

    @discardableResult
    private func send(_ rig: Rig, _ body: ContentEnvelope.Body, from sender: String, id: String = UUID().uuidString.lowercased(), at: Int64 = 1_700_000_000_000) throws -> AppliedResult {
        let plaintext = ContentEnvelope(id: id, at: at, body: body).encoded()
        return try rig.handler.apply(.application(group: group, sender: sender, plaintext: plaintext, epoch: 5), raw: raw(), db: rig.repo)
    }

    /// A message of the peer (unread 1) and a message of mine, both with the peer's chat.
    private func seed(_ rig: Rig) throws {
        try send(rig, .text("from ana", replyTo: nil), from: "acc-ana/d1", id: "in1")
        try send(rig, .text("mine", replyTo: nil), from: "acc-me/d-home", id: "own1")
    }

    @Test func aFakeOwnDeviceCannotActOnMyData() async throws {
        let rig = try await rig(listed: ["d-home"])
        try seed(rig)
        #expect(try rig.repo.chat(id: "acc-ana")?.unread == 1)
        let fake = "acc-me/fake"
        try send(rig, .delete(target: "own1"), from: fake)
        try send(rig, .edit(target: "own1", text: "changed"), from: fake)
        try send(rig, .receipt(.read, ids: ["in1"]), from: fake)
        try send(rig, .profile(name: "Evil", photo: nil, ver: 9), from: fake)
        try send(rig, .react(target: "in1", emoji: "👍"), from: fake)
        let mine = try #require(try rig.repo.message(id: "own1"))
        #expect(!mine.deleted && mine.editedAt == nil)
        #expect(try rig.repo.chat(id: "acc-ana")?.unread == 1)
        #expect(OwnProfile.storedVersion(rig.repo) == 0)
        #expect(try rig.repo.reactions(messageID: "in1").isEmpty)
        // The list says it is not mine: not even content is kept.
        #expect(try send(rig, .text("hello", replyTo: nil), from: fake) == .ignored)
    }

    @Test func whenTheListCouldNotBeReadContentIsKeptButNothingActsOnMyData() async throws {
        let rig = try await rig(listed: ["d-home"])
        try seed(rig)
        func apply(_ body: ContentEnvelope.Body, id: String) throws -> AppliedResult {
            let plaintext = ContentEnvelope(id: id, at: 1_700_000_000_000, body: body).encoded()
            return try rig.handler.apply(
                .application(group: group, sender: "acc-me/new-phone", plaintext: plaintext, epoch: 5), raw: raw(), db: rig.repo,
                ownDeviceListUnreadable: true)
        }
        guard case .stored = try apply(.text("from my new phone", replyTo: nil), id: "t1") else { Issue.record("content dropped"); return }
        #expect(try apply(.delete(target: "own1"), id: "d1") == .ignored)
        #expect(try apply(.receipt(.read, ids: ["in1"]), id: "r1") == .ignored)
        #expect(try rig.repo.message(id: "own1")?.deleted == false)
        #expect(try rig.repo.chat(id: "acc-ana")?.unread == 1)
    }

    @Test func aListedOtherDeviceActsNormally() async throws {
        let rig = try await rig(listed: ["d-home", "d-two"])
        try seed(rig)
        let two = "acc-me/d-two"
        try send(rig, .receipt(.read, ids: ["in1"]), from: two)
        #expect(try rig.repo.chat(id: "acc-ana")?.unread == 0)
        try send(rig, .edit(target: "own1", text: "changed"), from: two, at: 1_700_000_001_000)
        #expect(try rig.repo.message(id: "own1")?.editedAt != nil)
        try send(rig, .profile(name: "Me Too", photo: nil, ver: 3), from: two)
        #expect(OwnProfile.storedVersion(rig.repo) == 3)
        try send(rig, .delete(target: "own1"), from: two, at: 1_700_000_002_000)
        #expect(try rig.repo.message(id: "own1")?.deleted == true)
    }
}

private func send(_ sender: TestDevice, _ record: ConversationRecord, _ body: ContentEnvelope.Body, id: String) async throws {
    let envelope = ContentEnvelope(id: id, at: 1_700_000_000_000, body: body)
    let (ciphertext, epoch) = try await sender.deps.mls.encrypt(envelope.encoded(), in: GroupID(raw: record.groupID))
    _ = try await sender.deps.server.postMessage(
        conversationID: record.serverID, epoch: epoch, ciphertext: ciphertext, escrow: nil, clientMsgID: id)
}

/// The inbox reads my device list once when a message comes from an own device it does not know yet.
@Suite("TestOwnDeviceRefresh") struct TestOwnDeviceRefresh {
    private struct Rig {
        let server: FakeServer
        let ana1: TestDevice, ana2: TestDevice, bob: TestDevice
        let record: ConversationRecord
        let processor: InboxProcessor
    }

    private func rig() async throws -> Rig {
        let server = FakeServer()
        let ana1 = await makeDevice(server, account: "acc-ana", username: "ana")
        let ana2 = await makeDevice(server, account: "acc-ana", username: "ana")
        let bob = await makeDevice(server, account: "acc-bob", username: "bob")
        for device in [ana1, ana2, bob] {
            _ = try await device.deps.server.uploadKeyPackages(try await device.deps.mls.makeKeyPackages(count: 3))
        }
        let record = try await ConversationManager(deps: ana1.deps, escrowKey: { Data(repeating: 7, count: 32) }).create(with: "acc-bob")
        let ana2Processor = InboxProcessor(
            deps: ana2.deps, conversations: ConversationManager(deps: ana2.deps),
            handler: IncomingHandler(me: ana2.deps.me, now: ana2.deps.now, log: { _ in }), controls: NoControls())
        _ = try await ana2Processor.syncOnce()
        // ana1 drains what it must before the test (its own commit's echo).
        let processor = InboxProcessor(
            deps: ana1.deps, conversations: ConversationManager(deps: ana1.deps),
            handler: IncomingHandler(me: ana1.deps.me, now: ana1.deps.now, log: { _ in }), controls: NoControls())
        _ = try await processor.syncOnce()
        return Rig(server: server, ana1: ana1, ana2: ana2, bob: bob, record: record, processor: processor)
    }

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

    @Test func anOfflineRefreshLeavesTheItemForLaterThenAcceptsItUnverified() async throws {
        let rig = try await rig()
        var deps = rig.ana1.deps
        deps.server = ServerClient(
            host: FakeServer.host,
            session: SessionStore(storage: MemorySessionStorage(Session(
                host: FakeServer.host, accountID: "acc-ana", deviceID: rig.ana1.deviceID, token: "test.acc-ana.\(rig.ana1.deviceID)"))),
            transport: DevicesDown(inner: await rig.server.transport(for: rig.ana1)))
        let repo = deps.repo
        let processor = InboxProcessor(
            deps: deps, conversations: ConversationManager(deps: deps),
            handler: IncomingHandler(me: deps.me, now: deps.now, log: { _ in }), controls: NoControls())
        try await send(rig.ana2, rig.record, .text("from my new phone", replyTo: nil), id: "t1")
        // Offline: the item is not consumed (its MLS key is untouched), twice; the third try accepts it as content only.
        for _ in 0..<2 {
            _ = try? await processor.syncOnce()
            #expect(try repo.message(id: "t1") == nil)
            #expect(try repo.rawItems(limit: 10).count == 1)
        }
        _ = try? await processor.syncOnce()
        #expect(try repo.message(id: "t1") != nil)
        #expect(!OwnDevices.isListed(rig.ana2.deviceID, repo: repo))
    }

    @Test func aNewlyLinkedDeviceIsAcceptedAfterOneRefresh() async throws {
        let rig = try await rig()
        let repo = rig.ana1.deps.repo
        #expect(!OwnDevices.isListed(rig.ana2.deviceID, repo: repo))
        // A message of the peer's, then ana2 (listed on the server, unknown to ana1's cache) reacts to it.
        try repo.insertMessage(MessageRecord(
            id: "in1", chatID: "acc-bob", conversationID: rig.record.serverID, senderAccount: "acc-bob", senderDevice: "d",
            sentAt: testEpochDate, receivedAt: testEpochDate, envelope: ContentEnvelope(id: "in1", at: 1, body: .text("hi", replyTo: nil)).encoded(),
            status: "delivered", replyTo: nil, editedAt: nil, deleted: false, undecryptable: false, folded: ""))
        try await send(rig.ana2, rig.record, .react(target: "in1", emoji: "👍"), id: "r1")
        _ = try await rig.processor.syncOnce()
        #expect(OwnDevices.isListed(rig.ana2.deviceID, repo: repo))
        #expect(try repo.reactions(messageID: "in1").map(\.accountID) == ["acc-ana"])
    }
}
