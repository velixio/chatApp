import AppCore
import Foundation
import LocalStore
import SecureMessagingCore
import Testing
@testable import Messaging
import MessagingTestKit

/// A decrypted item belongs to the conversation of the MLS group it was decrypted in, never to the one the server named.
@Suite("TestInboxGroupBinding") struct TestInboxGroupBinding {
    private let groupA = GroupID(raw: Data(repeating: 0xA, count: 16))
    private let groupB = GroupID(raw: Data(repeating: 0xB, count: 16))

    private struct Rig {
        let repo: Repository
        let handler: IncomingHandler
    }

    private func rig() async throws -> Rig {
        let server = FakeServer()
        let me = await makeDevice(server, account: "acc-me", username: "me")
        let repo = me.deps.repo
        for (chat, conv, group) in [("acc-ana", "conv-a", groupA), ("acc-carol", "conv-b", groupB)] {
            try repo.upsertChat(ChatRecord(id: chat, isRequest: false, unread: 0, muted: false, lastActivity: testEpochDate))
            try repo.upsertConversation(ConversationRecord(
                serverID: conv, chatID: chat, groupID: group.raw, mode: "e2ee", innerMode: "e2ee",
                modeMismatch: false, epoch: 5, active: true, createdAt: testEpochDate))
            try repo.replaceMembers(conversationID: conv, [("\(chat)/d1", Data(repeating: 1, count: 32)), ("acc-me/d1", Data(repeating: 2, count: 32))])
        }
        return Rig(repo: repo, handler: IncomingHandler(me: me.deps.me, now: me.deps.now, log: { _ in }))
    }

    private func raw(_ conversation: String, kind: String = "message") -> RawInboxRecord {
        RawInboxRecord(cursor: 1, kind: kind, conversationID: conversation, seq: nil, epoch: 5, senderAccount: "acc-ana",
                       senderDevice: "d1", payload: Data(), sentAt: testEpochDate)
    }

    private func text(_ id: String) -> Data {
        ContentEnvelope(id: id, at: 1_700_000_000_000, body: .text("hi", replyTo: nil)).encoded()
    }

    private let otherKeys = [MemberKey(identity: "acc-x/d9", signatureKey: Data(repeating: 9, count: 32))]

    @Test func aCorrectlyLabelledMessageIsStored() async throws {
        let rig = try await rig()
        let result = try rig.handler.apply(
            .application(group: groupA, sender: "acc-ana/d1", plaintext: text("m1"), epoch: 5), raw: raw("conv-a"), db: rig.repo)
        guard case .stored = result else { Issue.record("not stored: \(result)"); return }
        #expect(try rig.repo.message(id: "m1")?.chatID == "acc-ana")
    }

    @Test func aRelabelledMessageIsNotStoredInTheWrongChat() async throws {
        let rig = try await rig()
        // Decrypted in group A (a genuine message of Ana's), but the server calls it conversation B (Carol's chat).
        let result = try rig.handler.apply(
            .application(group: groupA, sender: "acc-carol/d1", plaintext: text("m1"), epoch: 5), raw: raw("conv-b"), db: rig.repo)
        #expect(result == .ignored)
        #expect(try rig.repo.message(id: "m1") == nil)
        #expect(try rig.repo.chat(id: "acc-carol")?.unread == 0)
        #expect(try rig.repo.get(ParkedItem.key(cursor: 1)) != nil)
    }

    @Test func aRelabelledCommitChangesNothingOfTheWrongConversation() async throws {
        let rig = try await rig()
        let before = try #require(try rig.repo.conversation(serverID: "conv-b"))
        let membersBefore = try rig.repo.members(conversationID: "conv-b").map(\.identity)
        let result = try rig.handler.apply(
            .commit(group: groupA, newEpoch: 9, removedMe: false), raw: raw("conv-b", kind: "commit"), db: rig.repo, memberKeys: otherKeys)
        #expect(result == .ignored)
        #expect(try rig.repo.conversation(serverID: "conv-b") == before)
        #expect(try rig.repo.members(conversationID: "conv-b").map(\.identity) == membersBefore)
    }

    @Test func aRelabelledRemovalDoesNotDeactivateTheWrongConversation() async throws {
        let rig = try await rig()
        let result = try rig.handler.apply(
            .commit(group: groupA, newEpoch: 9, removedMe: true), raw: raw("conv-b", kind: "commit"), db: rig.repo)
        #expect(result == .ignored)
        #expect(try rig.repo.conversation(serverID: "conv-b")?.active == true)
    }

    @Test func aCorrectlyLabelledCommitStillApplies() async throws {
        let rig = try await rig()
        let result = try rig.handler.apply(
            .commit(group: groupB, newEpoch: 9, removedMe: false), raw: raw("conv-b", kind: "commit"), db: rig.repo, memberKeys: otherKeys)
        #expect(result == .commit(conversationID: "conv-b", newEpoch: 9))
        #expect(try rig.repo.conversation(serverID: "conv-b")?.epoch == 9)
        #expect(try rig.repo.members(conversationID: "conv-b").map(\.identity) == ["acc-x/d9"])
        let removed = try rig.handler.apply(
            .commit(group: groupB, newEpoch: 10, removedMe: true), raw: raw("conv-b", kind: "commit"), db: rig.repo)
        #expect(removed == .removedMe(conversationID: "conv-b"))
        #expect(try rig.repo.conversation(serverID: "conv-b")?.active == false)
    }

    @Test func aWelcomeLabelledWithAnotherGroupsConversationChangesNothing() async throws {
        let rig = try await rig()
        let membersBefore = try rig.repo.members(conversationID: "conv-b").map(\.identity)
        let result = try rig.handler.apply(
            .joined(group: groupA, epoch: 5), raw: raw("conv-b", kind: "welcome"), db: rig.repo, memberKeys: otherKeys)
        #expect(result == .ignored)
        #expect(try rig.repo.members(conversationID: "conv-b").map(\.identity) == membersBefore)
    }

    @Test func aOneToOneMessageFromAThirdAccountIsDropped() async throws {
        let rig = try await rig()
        // Right group and label, but the MLS sender is neither the peer (acc-ana) nor me.
        let result = try rig.handler.apply(
            .application(group: groupA, sender: "acc-eve/d1", plaintext: text("m1"), epoch: 5), raw: raw("conv-a"), db: rig.repo)
        #expect(result == .ignored)
        #expect(try rig.repo.message(id: "m1") == nil)
        // My own other device is accepted.
        let own = try rig.handler.apply(
            .application(group: groupA, sender: "acc-me/d2", plaintext: text("m2"), epoch: 5), raw: raw("conv-a"), db: rig.repo)
        guard case .stored = own else { Issue.record("own device message not stored"); return }
    }
}
