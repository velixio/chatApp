import AppCore
import Foundation
import LocalStore
import ServerKit
import Testing
@testable import Messaging
import MessagingTestKit

/// Server-confirmed delivery: the recipient reports with `POST /v1/inbox/received` before acking; the sender gets a
/// `delivered` inbox item.
@MainActor
@Suite("Delivered") struct DeliveredTests {
    private func raw(_ cursor: Int64, kind: String, conversation: String, seq: Int64?, from account: String,
                     payload: Data = Data()) -> RawInboxRecord {
        RawInboxRecord(cursor: cursor, kind: kind, conversationID: conversation, seq: seq, epoch: 0, senderAccount: account,
                       senderDevice: "dev-\(account)", payload: payload, sentAt: testEpochDate)
    }

    /// Ana and bob share a conversation (one message each way already). Ana sends "second"; bob's extension receives it
    /// from the push, which never sends encrypted receipts.
    private struct Setup {
        let ana: GroupMember3, bob: GroupMember3
        let server: FakeServer
        let conversation: String
        let sent: Message
        let notification: NotificationProcessor

        func receive() async -> NotificationOutcome {
            let ciphertext = await server.storedMessages(in: conversation).last!.ciphertext
            return await notification.process(pushData: DeliveredTestsPad.pad(ciphertext), deadline: Date().addingTimeInterval(30))
        }
    }

    private func setup() async throws -> Setup {
        let server = FakeServer()
        let ana = await makeDevice(server, account: "acc-ana", username: "ana")
        let bob = await makeDevice(server, account: "acc-bob", username: "bob")
        for d in [ana, bob] { _ = try await d.deps.server.uploadKeyPackages(try await d.deps.mls.makeKeyPackages(count: 5)) }
        let a = GroupMember3(ana), b = GroupMember3(bob)
        _ = await a.store.addContact(username: "bob")
        a.store.send(.text("first"), in: a.store.ensureChat(with: "acc-bob"))
        await a.store.settle()
        await b.store.syncInbox()
        await b.store.settle()
        a.store.send(.text("second"), in: "acc-bob")
        await a.store.settle()
        let sent = try #require(a.store.messages(in: "acc-bob", before: nil, limit: 20).last)
        let conversation = try #require(await server.conversationIDs().first)
        let conversations = ConversationManager(deps: bob.deps, escrowKey: { Data(repeating: 7, count: 32) })
        let notification = NotificationProcessor(
            deps: bob.deps, handler: IncomingHandler(me: bob.deps.me, now: bob.deps.now, log: { _ in }),
            inbox: b.inbox, conversations: conversations)
        return Setup(ana: a, bob: b, server: server, conversation: conversation, sent: sent, notification: notification)
    }

    @Test func aBackgroundReceiveReportsOnlyAndTheSenderGetsDelivered() async throws {
        let s = try await setup()
        #expect(s.sent.status != .delivered)
        let before = await s.server.requests()
        let cursorBefore = try s.bob.repo.get(InboxProcessor.cursorKey)
        _ = await s.receive()
        #expect(try s.bob.repo.message(id: s.sent.id) != nil)
        let added = Array(await s.server.requests().dropFirst(before.count))
        #expect(added.contains("POST /v1/inbox/received"))
        // No ack and no encrypted message (receipt) from the extension path.
        #expect(!added.contains("POST /v1/inbox/ack"))
        #expect(!added.contains { $0.hasSuffix("/messages") || $0.hasSuffix("/commits") })
        #expect(try s.bob.repo.get(InboxProcessor.cursorKey) == cursorBefore)
        await s.ana.store.syncInbox()
        await s.ana.store.settle()
        let after = try #require(s.ana.store.messages(in: "acc-bob", before: nil, limit: 20).first { $0.id == s.sent.id })
        #expect(after.status == .delivered)
        #expect(s.ana.store.messages(in: "acc-bob", before: nil, limit: 20).count == 2)
    }

    @Test func aFailedReportStillAcksInTheForegroundDrain() async throws {
        let s = try await setup()
        let reportsBefore = await s.server.requests().filter { $0 == "POST /v1/inbox/received" }.count
        let acksBefore = await s.server.requests().filter { $0 == "POST /v1/inbox/ack" }.count
        await s.server.failNextRequests("POST /v1/inbox/received")
        await s.bob.store.syncInbox()
        await s.bob.store.settle()
        #expect(try s.bob.repo.message(id: s.sent.id) != nil)
        let log = await s.server.requests()
        #expect(log.filter { $0 == "POST /v1/inbox/received" }.count == reportsBefore)
        #expect(log.filter { $0 == "POST /v1/inbox/ack" }.count == acksBefore + 1)
    }

    @Test func theForegroundDrainReportsBeforeTheAck() async throws {
        let s = try await setup()
        await s.bob.store.syncInbox()
        let log = await s.server.requests()
        let reported = try #require(log.lastIndex(of: "POST /v1/inbox/received"))
        #expect(log[(reported + 1)...].contains("POST /v1/inbox/ack"))
    }

    @Test func readIsNeverLoweredToDelivered() async throws {
        let s = try await setup()
        try s.ana.repo.updateStatus(ids: [s.sent.id], to: "read")
        let seq = await s.server.storedMessages(in: s.conversation).last!.seq
        try s.ana.repo.insertRaw([raw(9001, kind: "delivered", conversation: s.conversation, seq: seq, from: "acc-bob")])
        await s.ana.inbox.drainRaw()
        #expect(try s.ana.repo.message(id: s.sent.id)?.status == "read")
        #expect(try s.ana.repo.rawItems(limit: 10).isEmpty)
    }

    @Test func theClientMessageIDMatchesWhenTheSeqIsUnknown() async throws {
        let s = try await setup()
        let payload = Data(#"{"clientMsgID":"\#(s.sent.id)"}"#.utf8)
        try s.ana.repo.insertRaw([raw(9002, kind: "delivered", conversation: s.conversation, seq: 999, from: "acc-bob", payload: payload)])
        await s.ana.inbox.drainRaw()
        #expect(try s.ana.repo.message(id: s.sent.id)?.status == "delivered")
    }

    @Test func aDeliveredItemIsNeverAMessageAndUnknownKindsAreDropped() async throws {
        let s = try await setup()
        let before = try s.ana.repo.messages(chatID: "acc-bob", before: nil, limit: 50).count
        try s.ana.repo.insertRaw([
            raw(9003, kind: "delivered", conversation: s.conversation, seq: 77, from: "acc-bob", payload: Data("not json".utf8)),
            raw(9004, kind: "something-new", conversation: s.conversation, seq: 78, from: "acc-bob", payload: Data([1, 2, 3])),
        ])
        await s.ana.inbox.drainRaw()
        let after = try s.ana.repo.messages(chatID: "acc-bob", before: nil, limit: 50)
        #expect(after.count == before)
        #expect(after.allSatisfy { !$0.undecryptable })
        #expect(try s.ana.repo.rawItems(limit: 10).isEmpty)
    }

    @Test func aGroupAggregatesDeliveredPerMember() async throws {
        let g = try await GroupOfThree.make()
        g.ana.store.send(.text("hello all"), in: g.chatID)
        await g.ana.store.settle()
        let message = try #require(g.newestOfAna())
        let conversation = String(g.chatID.dropFirst(2))
        let seq = await g.rig.server.storedMessages(in: conversation).last!.seq
        try g.ana.repo.insertRaw([raw(9005, kind: "delivered", conversation: conversation, seq: seq, from: "acc-bob")])
        await g.ana.inbox.drainRaw()
        var lists = g.ana.store.receiptLists(messageID: message.id, in: g.chatID)
        #expect(lists.deliveredTo.map(\.accountID) == ["acc-bob"])
        #expect(try #require(g.newestOfAna()).status != .delivered)
        try g.ana.repo.insertRaw([raw(9006, kind: "delivered", conversation: conversation, seq: seq, from: "acc-cy")])
        await g.ana.inbox.drainRaw()
        lists = g.ana.store.receiptLists(messageID: message.id, in: g.chatID)
        #expect(Set(lists.deliveredTo.map(\.accountID)) == ["acc-bob", "acc-cy"])
        g.ana.store.refresh()
        #expect(try #require(g.newestOfAna()).status == .delivered)
    }
}

enum DeliveredTestsPad {
    static func pad(_ payload: Data) -> Data {
        var out = Data([UInt8(payload.count >> 8), UInt8(payload.count & 0xff)]) + payload
        if out.count < 256 { out += Data(repeating: 0, count: 256 - out.count) }
        return out
    }
}
