import AppCore
import Foundation
import LocalStore
import SecureMessagingCore
import Testing
@testable import Messaging
import MessagingTestKit

/// The sender picks a received attachment's ID. A new message never takes over the row (or file) of another message.
@Suite("TestAttachmentTakeover") struct TestAttachmentTakeover {
    private let group = GroupID(raw: Data(repeating: 0xA, count: 16))

    private func rig() async throws -> (repo: Repository, handler: IncomingHandler) {
        let server = FakeServer()
        let me = await makeDevice(server, account: "acc-me", username: "me")
        let repo = me.deps.repo
        try repo.upsertChat(ChatRecord(id: "acc-ana", isRequest: false, unread: 0, muted: false, lastActivity: testEpochDate))
        try repo.upsertConversation(ConversationRecord(
            serverID: "conv-a", chatID: "acc-ana", groupID: group.raw, mode: "e2ee", innerMode: "e2ee",
            modeMismatch: false, epoch: 5, active: true, createdAt: testEpochDate))
        return (repo, IncomingHandler(me: me.deps.me, now: me.deps.now, log: { _ in }))
    }

    private func photo(_ messageID: String, attachment: String) -> Data {
        let att = Att(id: attachment, key: Data(repeating: 3, count: 32), dg: Data(repeating: 4, count: 32), sz: 10, csz: 27)
        return ContentEnvelope(id: messageID, at: 1_700_000_000_000, body: .photo(att, w: 1, h: 1, thumb: nil, replyTo: nil)).encoded()
    }

    private func receive(_ rig: (repo: Repository, handler: IncomingHandler), _ plaintext: Data, cursor: Int64) throws -> AppliedResult {
        let raw = RawInboxRecord(cursor: cursor, kind: "message", conversationID: "conv-a", seq: nil, epoch: 5,
                                 senderAccount: "acc-ana", senderDevice: "d1", payload: Data(), sentAt: testEpochDate)
        return try rig.handler.apply(.application(group: group, sender: "acc-ana/d1", plaintext: plaintext, epoch: 5), raw: raw, db: rig.repo)
    }

    @Test func aNewMessageCannotTakeOverAnotherMessagesAttachment() async throws {
        let rig = try await rig()
        _ = try receive(rig, photo("m1", attachment: "att-1"), cursor: 1)
        // The first message's file is downloaded.
        var original = try #require(try rig.repo.attachment(id: "att-1"))
        original.state = "local"
        original.downloaded = 10
        original.localPath = "/media/att-1"
        try rig.repo.upsertAttachment(original)

        let result = try receive(rig, photo("m2", attachment: "att-1"), cursor: 2)
        guard case .stored(let record) = result else { Issue.record("not stored: \(result)"); return }
        #expect(ContentEnvelope.decode(record.envelope).body == .unsupported(kind: "attachment"))
        #expect(try rig.repo.attachment(id: "att-1") == original)
    }

    @Test func processingTheSameMessageAgainChangesNothing() async throws {
        let rig = try await rig()
        _ = try receive(rig, photo("m1", attachment: "att-1"), cursor: 1)
        var original = try #require(try rig.repo.attachment(id: "att-1"))
        #expect(original.messageID == "m1" && original.state == "remote")
        original.state = "local"
        original.downloaded = 10
        original.localPath = "/media/att-1"
        try rig.repo.upsertAttachment(original)

        #expect(try receive(rig, photo("m1", attachment: "att-1"), cursor: 2) == .ignored)
        #expect(try rig.repo.attachment(id: "att-1") == original)
        #expect(try rig.repo.message(id: "m1") != nil)
    }
}
