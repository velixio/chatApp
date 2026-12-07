import AppCore
import Foundation
import LocalStore
import ServerKit
import Testing
@testable import Messaging
import MessagingTestKit

@MainActor
private struct Rig {
    let server: FakeServer
    let device: TestDevice
    let store: LiveChatStore

    static func make() async -> Rig {
        let server = FakeServer()
        let device = await makeDevice(server, account: "acc-ana", username: "ana")
        _ = await makeDevice(server, account: "acc-bob", username: "bob")
        let deps = device.deps
        let conversations = ConversationManager(deps: deps, escrowKey: { Data(repeating: 7, count: 32) })
        let outbox = Outbox(deps: deps, conversations: conversations, readReceiptsEnabled: { true })
        let inbox = InboxProcessor(
            deps: deps, conversations: conversations, handler: IncomingHandler(me: deps.me, now: deps.now, log: { _ in }),
            controls: outbox)
        let store = LiveChatStore(deps: deps, outbox: outbox, inbox: inbox, conversations: conversations, attachments: nil)
        return Rig(server: server, device: device, store: store)
    }

    func profileRequests() async -> Int {
        await server.requests().filter { $0.hasPrefix("GET /v1/accounts/") }.count
    }

    /// Waits until the stored username is no longer empty, or gives up after about two seconds.
    func waitForUsername(_ id: String) async -> String {
        for _ in 0..<200 {
            if let row = try? device.deps.repo.contact(id: id), !row.username.isEmpty { return row.username }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return ""
    }
}

@MainActor
@Suite struct PeerProfileFillTests {
    @Test func newStrangerRowIsFilled() async throws {
        let rig = await Rig.make()
        _ = rig.store.ensureChat(with: "acc-bob")
        rig.store.refresh()
        #expect(await rig.waitForUsername("acc-bob") == "bob")
        let row = try #require(try rig.device.deps.repo.contact(id: "acc-bob"))
        #expect(row.displayName == "Bob")
        #expect(rig.store.contact(id: "acc-bob")?.handle == "@bob")
        #expect(await rig.profileRequests() == 1)
    }

    @Test func notFoundLeavesRowEmptyAndIsNotRetriedInThisRun() async throws {
        let rig = await Rig.make()
        await rig.server.hideProfile("acc-bob")
        _ = rig.store.ensureChat(with: "acc-bob")
        rig.store.refresh()
        #expect(await rig.waitForUsername("acc-bob") == "")
        for _ in 0..<3 { rig.store.refresh(); _ = rig.store.contact(id: "acc-bob") }
        try? await Task.sleep(nanoseconds: 100_000_000)
        let row = try #require(try rig.device.deps.repo.contact(id: "acc-bob"))
        #expect(row.username.isEmpty && row.displayName.isEmpty)
        #expect(await rig.profileRequests() == 1)
    }

    @Test func savedNameIsNotOverwritten() async throws {
        let rig = await Rig.make()
        let repo = rig.device.deps.repo
        try repo.upsertContact(ContactRecord(
            accountID: "acc-bob", username: "", displayName: "Robert at work", isContact: true, addedAt: testEpochDate))
        _ = rig.store.ensureChat(with: "acc-bob")
        rig.store.refresh()
        #expect(await rig.waitForUsername("acc-bob") == "bob")
        let row = try #require(try repo.contact(id: "acc-bob"))
        #expect(row.displayName == "Robert at work")
    }
}
