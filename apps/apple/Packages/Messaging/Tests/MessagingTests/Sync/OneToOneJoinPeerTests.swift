import Foundation
import LocalStore
import SecureMessagingCore
import Testing
@testable import Messaging
import MessagingTestKit

/// A one-to-one Welcome is joined only when the group holds exactly one other account and that account is the adder
/// (or the adder is me: another device of mine made the chat).
@Suite("TestOneToOneJoinPeer") struct TestOneToOneJoinPeer {
    /// `creator` builds a group with a device each of `members`; `joiner` (one of them) processes its Welcome.
    private func welcomed(creator: TestDevice, members: [TestDevice], joiner: TestDevice) async throws -> GroupID {
        let group = try await creator.deps.mls.createGroup()
        var packages: [Data] = []
        for member in members { packages += try await member.deps.mls.makeKeyPackages(count: 1) }
        let bundle = try await creator.deps.mls.add(keyPackages: packages, to: group)
        try await creator.deps.mls.commitAccepted(group)
        guard case .joined(let joined, _) = try await joiner.deps.mls.process(try #require(bundle.welcome)) else {
            Issue.record("not a Welcome")
            return group
        }
        return joined
    }

    private func plan(_ me: TestDevice, _ group: GroupID, adder: String) async throws -> ConversationManager.JoinPlan {
        try await ConversationManager(deps: me.deps).planJoin(group: group, serverConversationID: "conv-1", serverMode: "e2ee", adder: adder)
    }

    @Test func aNormalJoinMakesTheChatWithTheAdder() async throws {
        let server = FakeServer()
        let ana = await makeDevice(server, account: "acc-ana", username: "ana")
        let bob = await makeDevice(server, account: "acc-bob", username: "bob")
        let group = try await welcomed(creator: ana, members: [bob], joiner: bob)
        #expect(try await plan(bob, group, adder: "acc-ana").chat.id == "acc-ana")
    }

    @Test func aGroupOfThreeAccountsIsRefused() async throws {
        let server = FakeServer()
        let ana = await makeDevice(server, account: "acc-ana", username: "ana")
        let bob = await makeDevice(server, account: "acc-bob", username: "bob")
        let carol = await makeDevice(server, account: "acc-carol", username: "carol")
        let group = try await welcomed(creator: ana, members: [bob, carol], joiner: bob)
        await #expect(throws: SyncError.noPeer) { _ = try await plan(bob, group, adder: "acc-ana") }
    }

    @Test func aPeerWhoIsNotTheAdderIsRefused() async throws {
        let server = FakeServer()
        let ana = await makeDevice(server, account: "acc-ana", username: "ana")
        let bob = await makeDevice(server, account: "acc-bob", username: "bob")
        let group = try await welcomed(creator: ana, members: [bob], joiner: bob)
        await #expect(throws: SyncError.noPeer) { _ = try await plan(bob, group, adder: "acc-carol") }
    }

    @Test func aChatMadeByMyOtherDeviceIsAccepted() async throws {
        let server = FakeServer()
        let ana1 = await makeDevice(server, account: "acc-ana", username: "ana")
        let ana2 = await makeDevice(server, account: "acc-ana", username: "ana")
        let bob = await makeDevice(server, account: "acc-bob", username: "bob")
        let group = try await welcomed(creator: ana1, members: [ana2, bob], joiner: ana2)
        #expect(try await plan(ana2, group, adder: "acc-ana").chat.id == "acc-bob")
    }
}

/// The engine takes any 1 to 255 bytes as an identity, so a creator can name its leaf anything. Such a Welcome is refused
/// (a permanent failure the inbox parks), never a crash and never read as some account.
@Suite("TestMalformedIdentityJoin") struct TestMalformedIdentityJoin {
    private func joinOutcome(creatorIdentity: String, adder: String) async throws -> Result<String, SyncError> {
        let server = FakeServer()
        let bob = await makeDevice(server, account: "acc-bob", username: "bob")
        let creator = FakeMLSEngine(identity: creatorIdentity)
        let group = try await creator.createGroup()
        let packages = try await bob.deps.mls.makeKeyPackages(count: 1)
        let bundle = try await creator.add(keyPackages: packages, to: group)
        try await creator.commitAccepted(group)
        guard case .joined(let joined, _) = try await bob.deps.mls.process(try #require(bundle.welcome)) else {
            Issue.record("not a Welcome")
            return .failure(.noPeer)
        }
        do {
            let plan = try await ConversationManager(deps: bob.deps).planJoin(
                group: joined, serverConversationID: "conv-1", serverMode: "e2ee", adder: adder)
            return .success(plan.chat.id)
        } catch let error as SyncError {
            return .failure(error)
        }
    }

    @Test(arguments: ["/", "/X", "X/", "a/b/c", "X", "/acc-bob", "acc-ana/d 1"])
    func aMalformedCreatorIdentityIsRefusedWithoutACrash(identity: String) async throws {
        for adder in ["acc-ana", "X", "acc-bob", ""] {
            let outcome = try await joinOutcome(creatorIdentity: identity, adder: adder)
            #expect(outcome == .failure(.noPeer), "\(identity.debugDescription) by \(adder)")
        }
    }

    @Test func aWellFormedCreatorIsStillJoined() async throws {
        #expect(try await joinOutcome(creatorIdentity: "acc-ana/dev-9", adder: "acc-ana") == .success("acc-ana"))
    }
}
