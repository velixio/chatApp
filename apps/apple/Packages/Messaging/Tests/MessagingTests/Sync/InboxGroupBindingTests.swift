import AppCore
import Foundation
import LocalStore
import SecureMessagingCore
import Testing
@testable import Messaging
import MessagingTestKit

/// A decrypted item belongs to the conversation of the MLS group it was decrypted in, never to the one the server named,
/// and its sender is read from the MLS identity only, strictly.
@Suite("TestInboxGroupBinding") struct TestInboxGroupBinding {
    private let groupA = GroupID(raw: Data(repeating: 0xA, count: 16))
    private let groupB = GroupID(raw: Data(repeating: 0xB, count: 16))
    private let groupC = GroupID(raw: Data(repeating: 0xC, count: 16))

    private struct Rig {
        let repo: Repository
        let handler: IncomingHandler
        let logs: LogBox
    }

    private final class LogBox: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ line: String) { lock.withLock { lines.append(line) } }
        var all: [String] { lock.withLock { lines } }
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
        // My device list as the app has it from the server: this device and two others.
        try OwnDevices.store(["d1", "d2", me.deps.me.deviceID], repo: repo, now: testEpochDate)
        let logs = LogBox()
        return Rig(repo: repo, handler: IncomingHandler(me: me.deps.me, now: me.deps.now, log: { logs.add($0) }), logs: logs)
    }

    private func raw(_ conversation: String, kind: String = "message") -> RawInboxRecord {
        RawInboxRecord(cursor: 1, kind: kind, conversationID: conversation, seq: nil, epoch: 5, senderAccount: "acc-ana",
                       senderDevice: "d1", payload: Data(), sentAt: testEpochDate)
    }

    private func text(_ id: String) -> Data {
        ContentEnvelope(id: id, at: 1_700_000_000_000, body: .text("hi", replyTo: nil)).encoded()
    }

    private let otherKeys = [MemberKey(identity: "acc-x/d9", signatureKey: Data(repeating: 9, count: 32))]

    private func message(_ rig: Rig, from sender: String, group: GroupID? = nil, label: String = "conv-a", id: String = "m1") throws -> AppliedResult {
        try rig.handler.apply(
            .application(group: group ?? groupA, sender: sender, plaintext: text(id), epoch: 5), raw: raw(label), db: rig.repo)
    }

    // MARK: labels

    @Test func aCorrectlyLabelledMessageIsStored() async throws {
        let rig = try await rig()
        guard case .stored = try message(rig, from: "acc-ana/d1") else { Issue.record("not stored"); return }
        #expect(try rig.repo.message(id: "m1")?.chatID == "acc-ana")
        #expect(rig.logs.all.isEmpty)
    }

    @Test func aRelabelledMessageLandsInItsTrueConversationAndLeavesTheLabelledOneAlone() async throws {
        let rig = try await rig()
        // Decrypted in group A (Ana's chat), but the server calls it conversation B (Carol's chat).
        guard case .stored(let record) = try message(rig, from: "acc-ana/d1", label: "conv-b") else { Issue.record("not stored"); return }
        #expect(record.chatID == "acc-ana" && record.conversationID == "conv-a")
        #expect(try rig.repo.chat(id: "acc-carol")?.unread == 0)
        #expect(try rig.repo.messages(chatID: "acc-carol", before: nil, limit: 10).isEmpty)
        #expect(rig.logs.all.contains { $0.hasPrefix("label_mismatch labelled=conv-b actual=conv-a") })
        // The sender is judged against the true chat: Carol's own message labelled as B is not Ana's chat's peer.
        #expect(try message(rig, from: "acc-carol/d1", label: "conv-b", id: "m2") == .ignored)
    }

    @Test func aMessageLabelledWithAnUnknownConversationLandsInItsTrueConversation() async throws {
        let rig = try await rig()
        guard case .stored(let record) = try message(rig, from: "acc-ana/d1", label: "conv-nope") else { Issue.record("not stored"); return }
        #expect(record.conversationID == "conv-a")
    }

    @Test func anItemOfAnUnknownGroupChangesNothing() async throws {
        let rig = try await rig()
        // No conversation has group C: nothing to bind to. With a label that names another group's conversation it is parked.
        #expect(try message(rig, from: "acc-carol/d1", group: groupC, label: "conv-b") == .ignored)
        #expect(try rig.repo.get(ParkedItem.key(cursor: 1)) != nil)
        #expect(try message(rig, from: "acc-carol/d1", group: groupC, label: "conv-nope", id: "m2") == .ignored)
        #expect(try rig.repo.messages(chatID: "acc-carol", before: nil, limit: 10).isEmpty)
    }

    @Test func aRelabelledCommitIsAppliedToItsTrueConversation() async throws {
        let rig = try await rig()
        let before = try #require(try rig.repo.conversation(serverID: "conv-b"))
        let membersB = try rig.repo.members(conversationID: "conv-b").map(\.identity)
        let result = try rig.handler.apply(
            .commit(group: groupA, newEpoch: 9, removedMe: false), raw: raw("conv-b", kind: "commit"), db: rig.repo, memberKeys: otherKeys)
        #expect(result == .commit(conversationID: "conv-a", newEpoch: 9))
        #expect(try rig.repo.conversation(serverID: "conv-a")?.epoch == 9)
        #expect(try rig.repo.members(conversationID: "conv-a").map(\.identity) == ["acc-x/d9"])
        #expect(try rig.repo.conversation(serverID: "conv-b") == before)
        #expect(try rig.repo.members(conversationID: "conv-b").map(\.identity) == membersB)
    }

    @Test func aRelabelledRemovalDeactivatesTheTrueConversationOnly() async throws {
        let rig = try await rig()
        let result = try rig.handler.apply(
            .commit(group: groupA, newEpoch: 9, removedMe: true), raw: raw("conv-b", kind: "commit"), db: rig.repo)
        #expect(result == .removedMe(conversationID: "conv-a"))
        #expect(try rig.repo.conversation(serverID: "conv-a")?.active == false)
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

    // MARK: 1:1 senders

    @Test func aOneToOneMessageFromAThirdAccountIsDropped() async throws {
        let rig = try await rig()
        #expect(try message(rig, from: "acc-eve/d1") == .ignored)
        #expect(try rig.repo.message(id: "m1") == nil)
    }

    @Test func aOneToOneMessageFromMyOwnOtherDeviceIsAccepted() async throws {
        let rig = try await rig()
        guard case .stored(let record) = try message(rig, from: "acc-me/d2") else { Issue.record("not stored"); return }
        #expect(record.senderAccount == "acc-me" && record.status == "sent")
    }

    @Test func aOneToOneMessageFromThePeersNewDeviceIsAccepted() async throws {
        let rig = try await rig()
        // Not among the stored members yet: the sender is judged by account.
        guard case .stored(let record) = try message(rig, from: "acc-ana/d-new") else { Issue.record("not stored"); return }
        #expect(record.senderAccount == "acc-ana" && record.senderDevice == "d-new")
    }

    // MARK: identities

    @Test func aMalformedSenderIdentityIsDroppedWithoutSideEffects() async throws {
        let rig = try await rig()
        for (index, sender) in ["/", "/acc-ana", "/acc-me", "acc-ana/", "acc-ana", "acc-ana/d1/x", "", "acc-ana/d 1", "acc-ana\u{0}/d1"].enumerated() {
            #expect(try message(rig, from: sender, id: "bad\(index)") == .ignored, "sender \(sender.debugDescription)")
            #expect(try rig.repo.message(id: "bad\(index)") == nil)
        }
        #expect(try rig.repo.chat(id: "acc-ana")?.unread == 0)
    }

    @Test func aLeafNamedAfterMyAccountCannotActAsMe() async throws {
        let rig = try await rig()
        // The peer's added leaf "/acc-me" used to read as my account: it could edit or delete my messages.
        let mine = ContentEnvelope(id: "mine", at: 1_700_000_000_000, body: .text("secret", replyTo: nil))
        _ = try rig.handler.apply(
            .application(group: groupA, sender: "acc-me/d1", plaintext: mine.encoded(), epoch: 5), raw: raw("conv-a"), db: rig.repo)
        let edit = ContentEnvelope(id: "e1", at: 1_700_000_001_000, body: .edit(target: "mine", text: "changed"))
        #expect(try rig.handler.apply(
            .application(group: groupA, sender: "/acc-me", plaintext: edit.encoded(), epoch: 5), raw: raw("conv-a"), db: rig.repo) == .ignored)
        let delete = ContentEnvelope(id: "d1", at: 1_700_000_001_000, body: .delete(target: "mine"))
        #expect(try rig.handler.apply(
            .application(group: groupA, sender: "/acc-me", plaintext: delete.encoded(), epoch: 5), raw: raw("conv-a"), db: rig.repo) == .ignored)
        let stored = try #require(try rig.repo.message(id: "mine"))
        #expect(!stored.deleted && ContentEnvelope.decode(stored.envelope).body == .text("secret", replyTo: nil))
    }

    @Test func aLeafNamedAfterAnAdminGetsNoRightsInAGroup() async throws {
        let rig = try await rig()
        let chatID = try #require(try rig.repo.upsertGroup(conversationID: "cg", title: "Old", photo: nil, at: testEpochDate))
        try rig.repo.setGroupMembers(chatID: chatID, [GroupMemberRecord(accountID: "acc-admin", role: "admin"),
                                                      GroupMemberRecord(accountID: "acc-me", role: "member")], version: 1)
        try rig.repo.upsertConversation(ConversationRecord(
            serverID: "cg", chatID: chatID, groupID: groupC.raw, mode: "e2ee", innerMode: "e2ee",
            modeMismatch: false, epoch: 5, active: true, createdAt: testEpochDate))
        let rename = ContentEnvelope(id: "g1", at: 1_700_000_000_000, body: .group(name: "Hijacked", photo: nil, ver: 5)).encoded()
        let hijack = try rig.handler.apply(
            .application(group: groupC, sender: "/acc-admin", plaintext: rename, epoch: 5), raw: raw("cg"), db: rig.repo)
        #expect(hijack == .ignored)
        #expect(try rig.repo.chat(id: chatID)?.title == "Old")
        // The same envelope from the real admin device is applied.
        _ = try rig.handler.apply(
            .application(group: groupC, sender: "acc-admin/d1", plaintext: rename, epoch: 5), raw: raw("cg"), db: rig.repo)
        #expect(try rig.repo.chat(id: chatID)?.title == "Hijacked")
        // And a message from the invalid leaf is not stored in the group.
        #expect(try rig.handler.apply(
            .application(group: groupC, sender: "/acc-admin", plaintext: text("gm"), epoch: 5), raw: raw("cg"), db: rig.repo) == .ignored)
        #expect(try rig.repo.message(id: "gm") == nil)
    }

    @Test func aCommitListingAMalformedIdentityIsProcessedAndTheBadLeafIsOnlyStored() async throws {
        let rig = try await rig()
        let keys = [MemberKey(identity: "/acc-me", signatureKey: Data(repeating: 7, count: 32)),
                    MemberKey(identity: "acc-ana/d1", signatureKey: Data(repeating: 1, count: 32))]
        let result = try rig.handler.apply(
            .commit(group: groupA, newEpoch: 6, removedMe: false), raw: raw("conv-a", kind: "commit"), db: rig.repo, memberKeys: keys)
        #expect(result == .commit(conversationID: "conv-a", newEpoch: 6))
        #expect(try rig.repo.conversation(serverID: "conv-a")?.epoch == 6)
        #expect(try rig.repo.members(conversationID: "conv-a").map(\.identity).sorted() == ["/acc-me", "acc-ana/d1"])
        #expect(!(try Membership.isUnreadable(conversationID: "conv-a", db: rig.repo)))
        #expect(rig.logs.all.contains { $0.hasPrefix("invalid_member_identity count=1") })
    }
}
