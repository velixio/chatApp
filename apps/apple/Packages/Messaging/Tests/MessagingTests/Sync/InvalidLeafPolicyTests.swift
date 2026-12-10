import AppCore
import Foundation
import LocalStore
import SecureMessagingCore
import ServerKit
import Testing
@testable import Messaging
import MessagingTestKit

/// A leaf whose identity is not `<account>/<device>` is skipped, never trusted: no account, no line, no rights; it still
/// feeds the safety number; clean-up removes it; an add never uses a KeyPackage that is not the account's.
@Suite("TestInvalidLeafPolicy") struct TestInvalidLeafPolicy {
    private let group = GroupID(raw: Data(repeating: 0xA, count: 16))

    private func rig() async throws -> (repo: Repository, handler: IncomingHandler, me: (accountID: String, deviceID: String)) {
        let server = FakeServer()
        let me = await makeDevice(server, account: "acc-me", username: "me")
        let repo = me.deps.repo
        try repo.upsertChat(ChatRecord(id: "acc-ana", isRequest: false, unread: 0, muted: false, lastActivity: testEpochDate))
        try repo.upsertConversation(ConversationRecord(
            serverID: "conv-a", chatID: "acc-ana", groupID: group.raw, mode: "e2ee", innerMode: "e2ee",
            modeMismatch: false, epoch: 5, active: true, createdAt: testEpochDate))
        let mine = "acc-me/\(me.deps.me.deviceID)"
        try repo.replaceMembers(conversationID: "conv-a", [
            (mine, Data(repeating: 2, count: 32)), ("acc-ana/d1", Data(repeating: 1, count: 32))])
        return (repo, IncomingHandler(me: me.deps.me, now: me.deps.now, log: { _ in }), me.deps.me)
    }

    private func key(_ identity: String, _ byte: UInt8) -> MemberKey { MemberKey(identity: identity, signatureKey: Data(repeating: byte, count: 32)) }

    private func commit(_ rig: (repo: Repository, handler: IncomingHandler, me: (accountID: String, deviceID: String)), keys: [MemberKey]) throws -> AppliedResult {
        let raw = RawInboxRecord(cursor: 1, kind: "commit", conversationID: "conv-a", seq: nil, epoch: 5, senderAccount: "acc-ana",
                                 senderDevice: "d1", payload: Data(), sentAt: testEpochDate)
        return try rig.handler.apply(.commit(group: group, newEpoch: 6, removedMe: false), raw: raw, db: rig.repo, memberKeys: keys)
    }

    @Test func anInvalidLeafAddedWithAnOwnDeviceDoesNotHideTheNewDeviceNotice() async throws {
        let rig = try await rig()
        let mine = "acc-me/\(rig.me.deviceID)"
        let keys = [key(mine, 2), key("acc-ana/d1", 1), key("x", 7), key("acc-me/evil", 8)]
        let result = try commit(rig, keys: keys)
        // The own-device notice and the device line are there, the bad leaf is stored but shown as nothing.
        #expect(result == .ownDeviceAdded(deviceIDs: ["evil"]))
        let lines = try rig.repo.messages(chatID: "acc-ana", before: nil, limit: 20).filter { $0.senderAccount == "system" }
        #expect(lines.count == 1)   // the device line for "acc-me/evil" (none for "x")
        #expect(try JSONDecoder().decode(SystemEvent.self, from: lines[0].envelope) == .deviceAdded(name: nil))
        #expect(try rig.repo.members(conversationID: "conv-a").map(\.identity).contains("x"))
        #expect(!(try Membership.isUnreadable(conversationID: "conv-a", db: rig.repo)))
    }

    @Test func theSafetyNumberKeepsThePinnedAccountRuleForABadLeaf() throws {
        let keys = [key("acc-me/d1", 2), key("acc-ana/d1", 1)]
        let clean = try SafetyNumberCalc.compute(accountA: "acc-me", accountB: "acc-ana", members: keys)
        // The pinned rule (same on Android): the part before the first "/" decides the side.
        for other in ["x", "/acc-me", "mallory/x/y"] {
            #expect(try SafetyNumberCalc.compute(accountA: "acc-me", accountB: "acc-ana", members: keys + [key(other, 7)]) == clean, "\(other)")
        }
        for counted in ["acc-me/a/b", "acc-ana/"] {
            #expect(try SafetyNumberCalc.compute(accountA: "acc-me", accountB: "acc-ana", members: keys + [key(counted, 7)]) != clean, "\(counted)")
        }
    }

    // MARK: groups

    @Test func aGroupWithBadLeavesIsJoinedAndUsableAndTheLeavesHaveNoRights() async throws {
        let server = FakeServer()
        let bob = await makeDevice(server, account: "acc-bob", username: "bob")
        let ana = await makeDevice(server, account: "acc-ana", username: "ana")
        // "mallory" creates the group and adds ana, bob and a second leaf "mallory/x/y".
        let mallory = FakeMLSEngine(identity: "mallory")
        let second = FakeMLSEngine(identity: "mallory/x/y")
        let groupID = try await mallory.createGroup()
        var packages = try await bob.deps.mls.makeKeyPackages(count: 1)
        packages += try await ana.deps.mls.makeKeyPackages(count: 1)
        packages += try await second.makeKeyPackages(count: 1)
        let bundle = try await mallory.add(keyPackages: packages, to: groupID)
        try await mallory.commitAccepted(groupID)
        guard case .joined(let joined, _) = try await bob.deps.mls.process(try #require(bundle.welcome)) else {
            Issue.record("not a Welcome"); return
        }
        let info = NewConversation(
            conversationID: "cg", mode: "e2ee", epoch: 1, kind: "group",
            members: [GroupMemberInfo(account: "acc-ana", role: .owner), GroupMemberInfo(account: "acc-bob", role: .member)],
            membersVersion: 1)
        let plan = try await ConversationManager(deps: bob.deps).planJoin(
            group: joined, serverConversationID: "cg", serverMode: "e2ee", info: info, adder: "acc-ana")
        let repo = bob.deps.repo
        try plan.store(in: repo)
        let handler = IncomingHandler(me: bob.deps.me, now: bob.deps.now, log: { _ in })
        let raw = RawInboxRecord(cursor: 1, kind: "welcome", conversationID: "cg", seq: nil, epoch: 1, senderAccount: "acc-ana",
                                 senderDevice: "d", payload: Data(), sentAt: testEpochDate)
        _ = try handler.apply(.joined(group: joined, epoch: 1), raw: raw, db: repo, memberKeys: plan.keys)
        #expect(!(try Membership.isUnreadable(conversationID: "cg", db: repo)))
        #expect(try repo.members(conversationID: "cg").map(\.identity).contains("mallory/x/y"))
        // Usable: a message of the owner is stored.
        func message(_ sender: String, _ id: String) throws -> AppliedResult {
            let plaintext = ContentEnvelope(id: id, at: 1_700_000_000_000, body: .text("hi", replyTo: nil)).encoded()
            return try handler.apply(.application(group: joined, sender: sender, plaintext: plaintext, epoch: 1), raw: raw, db: repo)
        }
        guard case .stored = try message("acc-ana/d1", "ok1") else { Issue.record("member message dropped"); return }
        // The bad leaves have no rights and are not any account (neither "mallory" nor a member).
        #expect(try message("mallory", "bad1") == .ignored)
        #expect(try message("mallory/x/y", "bad2") == .ignored)
        #expect(try repo.message(id: "bad1") == nil && repo.message(id: "bad2") == nil)
    }

    @Test func theGroupSyncPlanRemovesBadLeavesOnceAndNeverReAddsThem() {
        let identities = ["acc-ana/d1", "acc-bob/d1", "mallory", "mallory/x/y"]
        let first = GroupSyncPlan.plan(listed: ["acc-ana", "acc-bob"], mlsIdentities: identities, me: "acc-ana")
        #expect(first.removeIdentities == ["mallory", "mallory/x/y"] && first.addAccounts.isEmpty)
        // After the removal commit the plan is empty: nothing is removed or added again (no storm).
        let second = GroupSyncPlan.plan(listed: ["acc-ana", "acc-bob"], mlsIdentities: ["acc-ana/d1", "acc-bob/d1"], me: "acc-ana")
        #expect(second.removeIdentities.isEmpty && second.addAccounts.isEmpty)
        // Planning twice from the same state gives the same answer.
        #expect(first == GroupSyncPlan.plan(listed: ["acc-ana", "acc-bob"], mlsIdentities: identities, me: "acc-ana"))
    }

    // MARK: echo of my own commit

    private func fakeCommit(group: GroupID, epoch: UInt64) -> Data {
        let hex = group.raw.map { String(format: "%02x", $0) }.joined()
        return Data("{\"fake\":\"commit\",\"group\":\"\(hex)\",\"epoch\":\(epoch)}".utf8)
    }

    @Test func aForeignCommitLabelledAsMyEchoIsStillAppliedAndARealEchoIsSkipped() async throws {
        let rig = try await rig()
        // conv-b is a conversation whose stored epoch is far ahead, which is what a lying label would point at.
        let otherGroup = GroupID(raw: Data(repeating: 0xB, count: 16))
        try rig.repo.upsertChat(ChatRecord(id: "acc-carol", isRequest: false, unread: 0, muted: false, lastActivity: testEpochDate))
        try rig.repo.upsertConversation(ConversationRecord(
            serverID: "conv-b", chatID: "acc-carol", groupID: otherGroup.raw, mode: "e2ee", innerMode: "e2ee",
            modeMismatch: false, epoch: 50, active: true, createdAt: testEpochDate))
        func item(label: String, payload: Data, epoch: Int64) -> RawInboxRecord {
            RawInboxRecord(cursor: 1, kind: "commit", conversationID: label, seq: nil, epoch: epoch, senderAccount: rig.me.accountID,
                           senderDevice: rig.me.deviceID, payload: payload, sentAt: testEpochDate)
        }
        // Someone else's commit for group A (stored epoch 5, commit leads to 6), labelled as conv-b with a made-up epoch.
        #expect(try !rig.handler.isEchoedOwnCommit(item(label: "conv-b", payload: fakeCommit(group: group, epoch: 6), epoch: 0), db: rig.repo))
        // A real PublicMessage commit (what the engine sends): group, epoch and content type come from its framing.
        func publicCommit(epoch: UInt8, content: UInt8 = 3) -> Data {
            var bytes: [UInt8] = [0, 1, 0, 1, UInt8(group.raw.count)]
            bytes += [UInt8](group.raw)
            bytes += [0, 0, 0, 0, 0, 0, 0, epoch]
            bytes += [1, 0, 0, 0, 0, 0, content, 0xFF]   // member leaf 0, empty authenticated data, content type
            return Data(bytes)
        }
        #expect(try rig.handler.isEchoedOwnCommit(item(label: "conv-b", payload: publicCommit(epoch: 4), epoch: 99), db: rig.repo))
        #expect(try !rig.handler.isEchoedOwnCommit(item(label: "conv-b", payload: publicCommit(epoch: 5), epoch: 0), db: rig.repo))
        // Not a commit (a proposal framed as public): never an echo.
        #expect(try !rig.handler.isEchoedOwnCommit(item(label: "conv-b", payload: publicCommit(epoch: 4, content: 2), epoch: 99), db: rig.repo))
        // Framing this build cannot read falls back to the server's label, as before: conv-a is at epoch 5.
        #expect(try rig.handler.isEchoedOwnCommit(item(label: "conv-a", payload: Data([1, 2, 3]), epoch: 4), db: rig.repo))
        #expect(try !rig.handler.isEchoedOwnCommit(item(label: "conv-a", payload: Data([1, 2, 3]), epoch: 5), db: rig.repo))
        // A real echo: the stored epoch of its own group is already past the commit.
        #expect(try rig.handler.isEchoedOwnCommit(item(label: "conv-b", payload: fakeCommit(group: group, epoch: 5), epoch: 99), db: rig.repo))
        // The same commit before the epoch moved is applied, whatever the server's fields say.
        try rig.repo.setEpoch(serverID: "conv-a", 4)
        #expect(try !rig.handler.isEchoedOwnCommit(item(label: "conv-a", payload: fakeCommit(group: group, epoch: 5), epoch: 0), db: rig.repo))
    }
}
