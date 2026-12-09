import AppCore
import Foundation
import LocalStore
import SecureMessagingCore
import ServerKit
import Testing
@testable import Messaging
import MessagingTestKit

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = testEpochDate
    var now: Date { lock.withLock { date } }
    func advance(_ seconds: TimeInterval) { lock.withLock { date = date.addingTimeInterval(seconds) } }
}

/// Clean-up of leaves whose identity is not `<account>/<device>`, and the add paths that must not take a package of another
/// identity.
@Suite("TestInvalidLeafCleanup") struct TestInvalidLeafCleanup {
    private struct Rig {
        let server: FakeServer
        let ana1: TestDevice, ana2: TestDevice, bob: TestDevice
        let record: ConversationRecord
        let clock: Clock
        var group: GroupID { GroupID(raw: record.groupID) }
    }

    private func rig() async throws -> Rig {
        let server = FakeServer()
        let clock = Clock()
        let ana1 = await makeDevice(server, account: "acc-ana", username: "ana", now: { clock.now })
        let ana2 = await makeDevice(server, account: "acc-ana", username: "ana", now: { clock.now })
        let bob = await makeDevice(server, account: "acc-bob", username: "bob", now: { clock.now })
        for device in [ana1, ana2, bob] {
            _ = try await device.deps.server.uploadKeyPackages(try await device.deps.mls.makeKeyPackages(count: 5))
        }
        let record = try await ConversationManager(deps: ana1.deps, escrowKey: { Data(repeating: 7, count: 32) }).create(with: "acc-bob")
        return Rig(server: server, ana1: ana1, ana2: ana2, bob: bob, record: record, clock: clock)
    }

    /// Adds a leaf with this identity to ana1's group, as a member's commit would.
    private func addLeaf(_ rig: Rig, identity: String) async throws {
        let package = try await FakeMLSEngine(identity: identity).makeKeyPackages(count: 1)
        let manager = ConversationManager(deps: rig.ana1.deps)
        _ = try await manager.postCommitWithRetry(serverID: rig.record.serverID, group: rig.group) {
            (try await rig.ana1.deps.mls.add(keyPackages: package, to: rig.group), [], [])
        }
    }

    private func members(_ rig: Rig) async throws -> [String] {
        try await rig.ana1.deps.mls.members(of: rig.group)
    }

    @Test func deviceSyncRemovesABadLeafAfterTheTenMinuteRuleAndOnlyOnce() async throws {
        let rig = try await rig()
        try await addLeaf(rig, identity: "x")
        try await addLeaf(rig, identity: "acc-ana/not a device")
        #expect(try await members(rig).contains("x"))
        let sync = DeviceSync(deps: rig.ana1.deps, conversations: ConversationManager(deps: rig.ana1.deps), wipeMLS: {})
        // First sight only marks it; nothing is removed before ten minutes have passed.
        try await sync.reconcileOwnDevices()
        #expect(try await members(rig).contains("x"))
        rig.clock.advance(9 * 60)
        try await sync.reconcileOwnDevices()
        #expect(try await members(rig).contains("x"))
        rig.clock.advance(2 * 60)
        try await sync.reconcileOwnDevices()
        let after = try await members(rig)
        #expect(!after.contains("x") && !after.contains("acc-ana/not a device"))
        // Good leaves stay, and a later run does nothing more.
        #expect(after.contains("acc-bob/\(rig.bob.deviceID)"))
        let epoch = try await rig.ana1.deps.mls.epoch(of: rig.group)
        rig.clock.advance(3600)
        try await sync.reconcileOwnDevices()
        #expect(try await rig.ana1.deps.mls.epoch(of: rig.group) == epoch)
    }

    @Test func theContactReconcilerRemovesABadLeafAtOnce() async throws {
        let rig = try await rig()
        try await addLeaf(rig, identity: "bob/with/slashes")
        let reconciler = ContactDeviceReconciler(
            deps: rig.ana1.deps, conversations: ConversationManager(deps: rig.ana1.deps), delay: { .zero }, sleep: { _ in })
        try await reconciler.reconcile(serverID: rig.record.serverID, randomWait: false)
        #expect(try await !members(rig).contains("bob/with/slashes"))
        // Nothing left to do: a second run commits nothing.
        let epoch = try await rig.ana1.deps.mls.epoch(of: rig.group)
        try await reconciler.reconcile(serverID: rig.record.serverID, randomWait: false)
        #expect(try await rig.ana1.deps.mls.epoch(of: rig.group) == epoch)
    }
}
