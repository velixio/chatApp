import AppCore
import Foundation
import LocalStore
import SecureMessagingCore
import Testing
@testable import Messaging
import MessagingTestKit

// Lane A's IncomingHandler and InboxProcessor are not merged yet: these tests use a small
// handler and inbox that follow the same contract (see the D2 report).

private struct TestHandler: IncomingApplying {
    var ownDeviceIDs: [String] = []

    var keysSeen: KeysSeen?
    func applyIncoming(_ incoming: Incoming, raw: RawInboxRecord, db: Repository, memberKeys: [MemberKey]?) throws -> AppliedIncoming {
        keysSeen?.record(incoming, memberKeys)
        switch incoming {
        case .application(let group, let sender, let plaintext, _):
            let account = String(sender.split(separator: "/").first ?? "")
            let env = ContentEnvelope.decode(plaintext)
            switch env.body {
            case .text, .photo, .voice, .file, .unsupported:
                let chatID = try db.conversation(groupID: group.raw)?.chatID ?? account
                if try db.chat(id: chatID) == nil {
                    try db.upsertChat(ChatRecord(id: chatID, isRequest: false, unread: 0, muted: false, lastActivity: testEpochDate))
                }
                let message = MessageRecord(
                    id: env.id, chatID: chatID, conversationID: nil, senderAccount: account, senderDevice: nil,
                    sentAt: testEpochDate, receivedAt: testEpochDate, envelope: plaintext, status: "delivered",
                    replyTo: nil, editedAt: nil, deleted: false, undecryptable: false, folded: "")
                try db.insertMessage(message)
                return .stored(message)
            case .callSignal(let payload): return .callSignal(payload, sender: sender)
            default: return .ignored
            }
        case .commit: return ownDeviceIDs.isEmpty ? .ignored : .ownDeviceAdded(deviceIDs: ownDeviceIDs)
        case .joined: return .ignored
        }
    }
}

private final class KeysSeen: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [[MemberKey]?] = []
    func record(_ incoming: Incoming, _ keys: [MemberKey]?) {
        if case .commit = incoming { lock.withLock { values.append(keys) } }
    }
    var commits: [[MemberKey]?] { lock.withLock { values } }
}

private struct ApplyFailure: Error {}

/// Writes the message row, then fails: the row must not survive.
private struct FailingHandler: IncomingApplying {
    func applyIncoming(_ incoming: Incoming, raw: RawInboxRecord, db: Repository, memberKeys: [MemberKey]?) throws -> AppliedIncoming {
        _ = try TestHandler().applyIncoming(incoming, raw: raw, db: db, memberKeys: memberKeys)
        throw ApplyFailure()
    }
}

private final class FakeInbox: InboxSyncing, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [Int] = []
    var onSync: (@Sendable () throws -> Void)?
    var recorded: [Int] { lock.withLock { calls } }
    func syncOnce(maxItems: Int) async throws -> Int {
        lock.withLock { calls.append(maxItems) }
        try onSync?()
        return 1
    }
}

private struct NoConversations: ConversationManaging {
    func preferredConversation(with peer: String) async throws -> ConversationRecord { throw MLSError.unknownGroup }
    func handleStaleEpoch(_ conversation: ConversationRecord) async throws {}
}

private func padded(_ payload: Data, bucket: Int = 256) -> Data {
    var out = Data([UInt8(payload.count >> 8), UInt8(payload.count & 0xff)]) + payload
    if out.count < bucket { out += Data(repeating: 0, count: bucket - out.count) }
    return out
}

private func envelope(_ id: String, _ body: ContentEnvelope.Body) -> Data {
    ContentEnvelope(id: id, at: 1_700_000_000_000, body: body).encoded()
}

private struct NSEPair {
    let ana: TestDevice
    let bob: TestDevice
    let group: GroupID
    let inbox = FakeInbox()

    /// Ana and bob share a group; bob knows ana as a contact (unless `contact` is false).
    init(contact: Bool = true) async throws {
        let server = FakeServer()
        ana = await makeDevice(server, account: "acc-ana", username: "ana")
        bob = await makeDevice(server, account: "acc-bob", username: "bob")
        let packages = try await bob.deps.mls.makeKeyPackages(count: 1)
        group = try await ana.deps.mls.createGroup()
        let bundle = try await ana.deps.mls.add(keyPackages: packages, to: group)
        try await ana.deps.mls.commitAccepted(group)
        _ = try await bob.deps.mls.process(try #require(bundle.welcome))
        try bob.deps.repo.upsertChat(ChatRecord(id: "acc-ana", isRequest: !contact, unread: 0, muted: false, lastActivity: testEpochDate))
        try bob.deps.repo.upsertConversation(ConversationRecord(
            serverID: "conv-1", chatID: "acc-ana", groupID: group.raw, mode: "e2ee", innerMode: "e2ee",
            modeMismatch: false, epoch: 1, active: true, createdAt: testEpochDate))
        if contact {
            try bob.deps.repo.upsertContact(ContactRecord(
                accountID: "acc-ana", username: "ana", displayName: "Ana", isContact: true, addedAt: testEpochDate))
        }
    }

    func push(_ body: ContentEnvelope.Body, id: String = "m1") async throws -> Data {
        padded(try await ana.deps.mls.encrypt(envelope(id, body), in: group).ciphertext)
    }

    func processor(_ device: TestDevice? = nil, handler: TestHandler = TestHandler()) -> NotificationProcessor {
        NotificationProcessor(deps: (device ?? bob).deps, handler: handler, inbox: inbox, conversations: NoConversations())
    }

    static let deadline = testEpochDate.addingTimeInterval(20)
}

@Suite("TestNotificationProcessor") struct TestNotificationProcessor {
    @Test func testShowsSenderAndPreview() async throws {
        let pair = try await NSEPair()
        let outcome = await pair.processor().process(pushData: try await pair.push(.text("Lunch?", replyTo: nil)), deadline: NSEPair.deadline)
        #expect(outcome == .show(title: "Ana", body: "Lunch?", threadID: "acc-ana", messageID: "m1"))
        #expect(try pair.bob.deps.repo.message(id: "m1") != nil)
    }

    @Test func testPreviewDropsMarkersBeforeTheCut() async throws {
        let pair = try await NSEPair()
        let text = "*" + String(repeating: "a", count: 150) + "*"
        let outcome = await pair.processor().process(pushData: try await pair.push(.text(text, replyTo: nil)), deadline: NSEPair.deadline)
        #expect(outcome == .show(title: "Ana", body: String(repeating: "a", count: 140), threadID: "acc-ana", messageID: "m1"))
    }

    @Test func testDuplicatePushDropsAndStoresOnce() async throws {
        // The "app syncs afterwards" half needs lane A's InboxProcessor; it is checked at merge.
        let pair = try await NSEPair()
        let data = try await pair.push(.text("Lunch?", replyTo: nil))
        let processor = pair.processor()
        _ = await processor.process(pushData: data, deadline: NSEPair.deadline)
        let again = await processor.process(pushData: data, deadline: NSEPair.deadline)
        #expect(again == .drop)
        #expect(try pair.bob.deps.repo.messages(chatID: "acc-ana", before: nil, limit: 10).count == 1)
        let payload = try Padding.unpad(data)
        #expect(try pair.bob.deps.repo.isProcessed(hash: PortableSHA256.hash(payload)))
    }

    @Test func testStrangerShowsRequest() async throws {
        let pair = try await NSEPair(contact: false)
        let outcome = await pair.processor().process(pushData: try await pair.push(.text("hi", replyTo: nil)), deadline: NSEPair.deadline)
        #expect(outcome == .show(title: "Message request", body: "Open Yapp to see it", threadID: "acc-ana", messageID: "m1"))
    }

    @Test func testMutedStillShowsSoItCanBeSilent() async throws {
        let pair = try await NSEPair()
        // An existing row is muted with its own write (`upsertChat` no longer writes `muted` for an existing row).
        try pair.bob.deps.repo.upsertChat(ChatRecord(id: "acc-ana", isRequest: false, unread: 0, muted: false, lastActivity: testEpochDate))
        try pair.bob.deps.repo.setMuted(chatID: "acc-ana", true)
        let outcome = await pair.processor().process(pushData: try await pair.push(.text("hi", replyTo: nil)), deadline: NSEPair.deadline)
        #expect(outcome == .show(title: "Ana", body: "hi", threadID: "acc-ana", messageID: "m1"))
        #expect(try pair.bob.deps.repo.message(id: "m1") != nil)   // still stored
    }

    @Test func testBlockedDrops() async throws {
        let pair = try await NSEPair()
        try pair.bob.deps.repo.block("acc-ana")
        let outcome = await pair.processor().process(pushData: try await pair.push(.text("hi", replyTo: nil)), deadline: NSEPair.deadline)
        #expect(outcome == .drop)
    }

    @Test func testReceiptEditDeleteModeDrop() async throws {
        let pair = try await NSEPair()
        let bodies: [ContentEnvelope.Body] = [
            .receipt(.read, ids: ["x"]), .edit(target: "x", text: "y"), .delete(target: "x"), .mode("e2ee"),
        ]
        for (i, body) in bodies.enumerated() {
            let outcome = await pair.processor().process(
                pushData: try await pair.push(body, id: "r\(i)"), deadline: NSEPair.deadline)
            #expect(outcome == .drop)
        }
    }

    /// The real handler: a reaction is only shown when it was applied (the stand-in `TestHandler` applies none).
    private func realProcessor(_ pair: NSEPair) -> NotificationProcessor {
        let deps = pair.bob.deps
        return NotificationProcessor(
            deps: deps, handler: IncomingHandler(me: deps.me, now: deps.now, log: { _ in }), inbox: pair.inbox, conversations: NoConversations())
    }

    @Test func testReactionShowsEmoji() async throws {
        let pair = try await NSEPair()
        _ = await realProcessor(pair).process(pushData: try await pair.push(.text("hi", replyTo: nil), id: "t1"), deadline: NSEPair.deadline)
        let outcome = await realProcessor(pair).process(
            pushData: try await pair.push(.react(target: "t1", emoji: "👍"), id: "r1"), deadline: NSEPair.deadline)
        #expect(outcome == .show(title: "Ana", body: "Reacted 👍", threadID: "acc-ana"))
        let removed = await realProcessor(pair).process(
            pushData: try await pair.push(.react(target: "t1", emoji: ""), id: "m2"), deadline: NSEPair.deadline)
        #expect(removed == .drop)
    }

    @Test func testAReactionThatWasNotAppliedShowsNothing() async throws {
        let pair = try await NSEPair()
        // The target is not a message of this chat, so the reaction is dropped and must not notify.
        let outcome = await realProcessor(pair).process(
            pushData: try await pair.push(.react(target: "x", emoji: "👍")), deadline: NSEPair.deadline)
        #expect(outcome == .drop)
    }

    @Test func testLockBusyFallsBack() async throws {
        let pair = try await NSEPair()
        let data = try await pair.push(.text("hi", replyTo: nil))
        let lock = pair.bob.deps.lock
        // The app side holds the lock until the test says so, never for a fixed time: a fixed sleep can end before
        // a loaded runner schedules the processor, and then the processor gets the lock and the test proves nothing.
        // The processor can only finish by giving up after its own lock timeout.
        let release = DispatchSemaphore(value: 0)
        await withCheckedContinuation { (acquired: CheckedContinuation<Void, Never>) in
            let holder = Thread {
                try? lock.withLock(timeout: .seconds(5)) { acquired.resume(); release.wait() }
            }
            holder.start()
        }
        let started = ContinuousClock.now
        let outcome = await pair.processor().process(pushData: data, deadline: NSEPair.deadline)
        release.signal()
        #expect(outcome == .fallback)
        #expect(ContinuousClock.now - started >= NotificationProcessor.lockTimeout - .milliseconds(100))
        #expect(try pair.bob.deps.repo.message(id: "m1") == nil)
    }

    @Test func testEmptyPayloadSyncs() async throws {
        let pair = try await NSEPair()
        let repo = pair.bob.deps.repo
        pair.inbox.onSync = {
            try repo.upsertChat(ChatRecord(id: "acc-ana", isRequest: false, unread: 1, muted: false, lastActivity: testEpochDate))
            try repo.insertMessage(MessageRecord(
                id: "n1", chatID: "acc-ana", conversationID: nil, senderAccount: "acc-ana", senderDevice: nil,
                sentAt: testEpochDate, receivedAt: testEpochDate, envelope: envelope("n1", .text("Newest", replyTo: nil)),
                status: "delivered", replyTo: nil, editedAt: nil, deleted: false, undecryptable: false, folded: ""))
        }
        let outcome = await pair.processor().process(pushData: padded(Data()), deadline: NSEPair.deadline)
        #expect(pair.inbox.recorded == [20])
        #expect(outcome == .show(title: "Ana", body: "Newest", threadID: "acc-ana", messageID: "n1"))
    }

    @Test func testEmptyPayloadWithNothingNewFallsBack() async throws {
        let pair = try await NSEPair()
        let outcome = await pair.processor().process(pushData: padded(Data()), deadline: NSEPair.deadline)
        #expect(outcome == .fallback)
    }

    @Test func testApplyAndMarkProcessedAreOneTransaction() async throws {
        let pair = try await NSEPair()
        let data = try await pair.push(.text("hi", replyTo: nil))
        let processor = NotificationProcessor(
            deps: pair.bob.deps, handler: FailingHandler(), inbox: pair.inbox, conversations: NoConversations())
        let outcome = await processor.process(pushData: data, deadline: NSEPair.deadline)
        #expect(outcome == .fallback)
        #expect(try pair.bob.deps.repo.message(id: "m1") == nil)   // rolled back with the failed apply
    }

    @Test func testStoredMessageLeavesAReceiptMarkerForTheApp() async throws {
        let pair = try await NSEPair()
        _ = await pair.processor().process(pushData: try await pair.push(.text("hi", replyTo: nil)), deadline: NSEPair.deadline)
        #expect(try pair.bob.deps.repo.get("receipt.pending.m1") == Data("acc-ana".utf8))
    }

    @Test func testCommitIsAppliedWithTheGroupsMemberKeys() async throws {
        let pair = try await NSEPair()
        let carol = await makeDevice(FakeServer(), account: "acc-carol", username: "carol")
        let bundle = try await pair.ana.deps.mls.add(keyPackages: try await carol.deps.mls.makeKeyPackages(count: 1), to: pair.group)
        let seen = KeysSeen()
        var handler = TestHandler()
        handler.keysSeen = seen
        _ = await pair.processor(handler: handler).process(pushData: padded(bundle.commit), deadline: NSEPair.deadline)
        let firstCommit = seen.commits.first
        let keys = try #require(firstCommit.flatMap { $0 })
        #expect(keys.contains { $0.identity == "acc-carol/\(carol.deviceID)" })
    }

    @Test func testDeadlinePassed() async throws {
        let pair = try await NSEPair()
        let data = try await pair.push(.text("hi", replyTo: nil))
        let outcome = await pair.processor().process(pushData: data, deadline: testEpochDate.addingTimeInterval(-1))
        #expect(outcome == .fallback)
        #expect(try pair.bob.deps.repo.message(id: "m1") == nil)
    }

    @Test func testMalformedAndUndecryptableFallBack() async throws {
        let pair = try await NSEPair()
        #expect(await pair.processor().process(pushData: Data([1]), deadline: NSEPair.deadline) == .fallback)
        let garbage = padded(Data("not an mls message".utf8))
        #expect(await pair.processor().process(pushData: garbage, deadline: NSEPair.deadline) == .fallback)
        // Nothing is marked processed, so the app still handles it from the inbox.
        let hash = PortableSHA256.hash(Data("not an mls message".utf8))
        #expect(try pair.bob.deps.repo.isProcessed(hash: hash) == false)
    }

    @Test func testCallSignalOutcome() async throws {
        let pair = try await NSEPair()
        let signal = CallSignalPayload(kind: .ring, callID: "call-1", video: false)
        let outcome = await pair.processor().process(pushData: try await pair.push(.callSignal(signal)), deadline: NSEPair.deadline)
        #expect(outcome == .incomingCall(signal, from: Contact(id: "acc-ana", displayName: "Ana", username: "ana")))

        let stranger = try await NSEPair(contact: false)
        let other = await stranger.processor().process(pushData: try await stranger.push(.callSignal(signal)), deadline: NSEPair.deadline)
        #expect(other == .incomingCall(signal, from: Contact(id: "acc-ana", displayName: "Unknown", username: "")))
    }

    @Test func testOwnDeviceAddedShows() async throws {
        let server = FakeServer()
        let ana1 = await makeDevice(server, account: "acc-ana", username: "ana")
        let ana2 = await makeDevice(server, account: "acc-ana", username: "ana")
        let ana3 = await makeDevice(server, account: "acc-ana", username: "ana")
        let group = try await ana1.deps.mls.createGroup()
        let first = try await ana1.deps.mls.add(keyPackages: try await ana2.deps.mls.makeKeyPackages(count: 1), to: group)
        try await ana1.deps.mls.commitAccepted(group)
        _ = try await ana2.deps.mls.process(try #require(first.welcome))
        let second = try await ana1.deps.mls.add(keyPackages: try await ana3.deps.mls.makeKeyPackages(count: 1), to: group)
        try await ana1.deps.mls.commitAccepted(group)

        let inbox = FakeInbox()
        let processor = NotificationProcessor(
            deps: ana2.deps, handler: TestHandler(ownDeviceIDs: [ana3.deviceID]), inbox: inbox, conversations: NoConversations())
        let outcome = await processor.process(pushData: padded(second.commit), deadline: NSEPair.deadline)
        #expect(outcome == .show(
            title: "New device added",
            body: "A new device can now read your new messages. If this wasn't you, remove it in Settings > Linked devices.",
            threadID: "devices"))
        #expect(try ana2.deps.repo.get("notified.device.\(ana3.deviceID)") != nil)
        // The processor shows the notice itself: it never calls the notifier.
        #expect(await ana2.notifier.added.isEmpty)

    }

    @Test func testOwnDeviceAlreadyNotifiedDrops() async throws {
        let pair = try await NSEPair()
        try pair.bob.deps.repo.set("notified.device.d9", Data([1]))
        let carol = await makeDevice(FakeServer(), account: "acc-bob", username: "bob")
        let packages = try await carol.deps.mls.makeKeyPackages(count: 1)
        let bundle = try await pair.ana.deps.mls.add(keyPackages: packages, to: pair.group)
        let outcome = await pair.processor(handler: TestHandler(ownDeviceIDs: ["d9"])).process(
            pushData: padded(bundle.commit), deadline: NSEPair.deadline)
        #expect(outcome == .drop)
    }

    @Test func testWelcomeAndFollowingMessageAreLeftForTheApp() async throws {
        let server = FakeServer()
        let ana = await makeDevice(server, account: "acc-ana", username: "ana")
        let bob = await makeDevice(server, account: "acc-bob", username: "bob")
        let group = try await ana.deps.mls.createGroup()
        let bundle = try await ana.deps.mls.add(keyPackages: try await bob.deps.mls.makeKeyPackages(count: 1), to: group)
        try await ana.deps.mls.commitAccepted(group)
        let welcome = try #require(bundle.welcome)
        let message = try await ana.deps.mls.encrypt(envelope("m1", .text("hi", replyTo: nil)), in: group).ciphertext

        let inbox = FakeInbox()
        let processor = NotificationProcessor(deps: bob.deps, handler: TestHandler(), inbox: inbox, conversations: NoConversations())
        let first = await processor.process(pushData: padded(welcome), deadline: NSEPair.deadline)
        let second = await processor.process(pushData: padded(message), deadline: NSEPair.deadline)
        #expect(first == .fallback && second == .fallback)
        #expect(try bob.deps.repo.isProcessed(hash: PortableSHA256.hash(welcome)) == false)
        #expect(try bob.deps.repo.isProcessed(hash: PortableSHA256.hash(message)) == false)
        #expect(inbox.recorded == [20])   // the welcome went to the inbox sync

        // The app path still sees both: the welcome joins, then the message decrypts.
        if case .joined = try await bob.deps.mls.process(welcome) {} else { Issue.record("expected joined") }
        if case .application = try await bob.deps.mls.process(message) {} else { Issue.record("expected application") }
    }

    @Test func testApplicationForGroupWithoutConversationIsNotMarkedProcessed() async throws {
        let pair = try await NSEPair()
        try pair.bob.deps.repo.deleteChat(id: "acc-ana")   // removes the conversation row too
        let data = try await pair.push(.text("hi", replyTo: nil))
        let outcome = await pair.processor().process(pushData: data, deadline: NSEPair.deadline)
        #expect(outcome == .fallback)
        #expect(try pair.bob.deps.repo.isProcessed(hash: PortableSHA256.hash(try Padding.unpad(data))) == false)
    }

    @Test func testEmptyPayloadShowsNewestOfSeveral() async throws {
        let pair = try await NSEPair()
        let repo = pair.bob.deps.repo
        pair.inbox.onSync = {
            for (id, at) in [("old", 1_000.0), ("new", 2_000.0)] {
                let t = testEpochDate.addingTimeInterval(at)
                try repo.insertMessage(MessageRecord(
                    id: id, chatID: "acc-ana", conversationID: nil, senderAccount: "acc-ana", senderDevice: nil,
                    sentAt: t, receivedAt: testEpochDate, envelope: envelope(id, .text(id, replyTo: nil)),
                    status: "delivered", replyTo: nil, editedAt: nil, deleted: false, undecryptable: false, folded: ""))
            }
        }
        let outcome = await pair.processor().process(pushData: padded(Data()), deadline: NSEPair.deadline)
        #expect(outcome == .show(title: "Ana", body: "new", threadID: "acc-ana", messageID: "new"))
    }

    @Test func testWelcomeKindFromFetchedInboxItemBeatsSniffing() async throws {
        let server = FakeServer()
        let ana = await makeDevice(server, account: "acc-ana", username: "ana")
        let bob = await makeDevice(server, account: "acc-bob", username: "bob")
        _ = try await bob.deps.server.uploadKeyPackages(try await bob.deps.mls.makeKeyPackages(count: 1))
        _ = try await ana.deps.server.claimKeyPackages(accountID: bob.accountID)
        let conversation = try await ana.deps.server.createConversation(with: bob.accountID)
        let opaque = Data("opaque-bytes-that-do-not-look-like-a-welcome".utf8)
        #expect(!NotificationProcessor.sniffsAsWelcome(opaque))
        _ = try await ana.deps.server.postCommit(
            conversationID: conversation.conversationID, epoch: 0, commit: Data("c".utf8),
            welcome: opaque, addDevices: [bob.deviceID], removeDevices: [])
        // The app fetched the inbox earlier: the server's kind is now in inbox_raw.
        let page = try await bob.deps.server.inbox(after: nil)
        let item = try #require(page.items.first { $0.kind == "welcome" })
        #expect(item.payload == opaque)
        try bob.deps.repo.insertRaw([RawInboxRecord(
            cursor: item.cursor, kind: item.kind, conversationID: item.conversationID, seq: item.seq, epoch: item.epoch,
            senderAccount: item.senderAccountID, senderDevice: item.senderDeviceID, payload: item.payload, sentAt: testEpochDate)])

        let inbox = FakeInbox()
        let processor = NotificationProcessor(deps: bob.deps, handler: TestHandler(), inbox: inbox, conversations: NoConversations())
        let outcome = await processor.process(pushData: padded(opaque), deadline: NSEPair.deadline)
        #expect(outcome == .fallback)
        #expect(inbox.recorded == [20])   // routed to the sync, not to mls.process
        #expect(try bob.deps.repo.isProcessed(hash: PortableSHA256.hash(opaque)) == false)
    }

    @Test func testMessageKindFromInboxItemBeatsSniffing() async throws {
        // The server says "message" even though the bytes look like a Welcome: trust the server.
        let pair = try await NSEPair()
        let welcomeLooking = Data(#"{"fake":"welcome"}"#.utf8)
        try pair.bob.deps.repo.insertRaw([RawInboxRecord(
            cursor: 1, kind: "message", conversationID: "conv-1", seq: 1, epoch: 1, senderAccount: "acc-ana",
            senderDevice: "d", payload: welcomeLooking, sentAt: testEpochDate)])
        _ = await pair.processor().process(pushData: padded(welcomeLooking), deadline: NSEPair.deadline)
        #expect(pair.inbox.recorded.isEmpty)
    }
}

@Suite("TestNotificationMembersUnreadable") struct TestNotificationMembersUnreadable {
    @Test func commitWithUnreadableMembersFlagsTheChat() async throws {
        let pair = try await NSEPair()
        let carol = await makeDevice(FakeServer(), account: "acc-carol", username: "carol")
        let bundle = try await pair.ana.deps.mls.add(keyPackages: try await carol.deps.mls.makeKeyPackages(count: 1), to: pair.group)
        var deps = pair.bob.deps
        let spy = SpyMLSEngine(deps.mls)
        deps.mls = spy
        spy.failMembers(true)
        let processor = NotificationProcessor(deps: deps, handler: TestHandler(), inbox: pair.inbox, conversations: NoConversations())
        _ = await processor.process(pushData: padded(bundle.commit), deadline: NSEPair.deadline)
        #expect(try pair.bob.deps.repo.isProcessed(hash: PortableSHA256.hash(bundle.commit)))
        #expect(try Membership.membersUnreadable(chatID: "acc-ana", db: pair.bob.deps.repo))
    }
}
