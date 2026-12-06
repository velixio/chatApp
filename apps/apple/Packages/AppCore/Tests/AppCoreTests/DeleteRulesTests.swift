import XCTest
@testable import AppCore

final class DeleteRulesTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 10_000_000)
    private func message(sentAgo: TimeInterval, status: DeliveryStatus = .sent, media: MediaState? = nil) -> Message {
        Message(id: "m1", senderID: "x", sentAt: now.addingTimeInterval(-sentAgo), content: .text("hi"), status: status,
                replyToID: nil, reactions: [], media: media)
    }

    func testOthersMessagesOfAnyKindOfferDeleteForMeOnly() {
        for content: MessageContent in [.text("a"), .photo(bytes: 1), .voice(duration: 3), .file(name: "a", bytes: 1)] {
            let m = Message(id: "m", senderID: "o", sentAt: now, content: content, status: .sent, replyToID: nil, reactions: [])
            XCTAssertTrue(MessageActions.available(for: m, isMine: false).contains(.delete))
            XCTAssertFalse(DeleteRules.canDeleteForEveryone(m, isMine: false, now: now))
        }
    }

    func testEveryoneWindow() {
        XCTAssertEqual(DeleteRules.everyoneWindow, 172_800)
        XCTAssertTrue(DeleteRules.canDeleteForEveryone(message(sentAgo: 0), isMine: true, now: now))
        XCTAssertTrue(DeleteRules.canDeleteForEveryone(message(sentAgo: 172_799), isMine: true, now: now))
        XCTAssertFalse(DeleteRules.canDeleteForEveryone(message(sentAgo: 172_801), isMine: true, now: now))
        XCTAssertTrue(MessageActions.available(for: message(sentAgo: 172_801), isMine: true).contains(.delete))
    }

    func testNeverQueuedOffersOnlyForMe() {
        XCTAssertFalse(DeleteRules.canDeleteForEveryone(message(sentAgo: 1, status: .failed), isMine: true, now: now))
        let pending = MediaState(attachmentID: "pending-m1", phase: .remote)
        XCTAssertFalse(DeleteRules.canDeleteForEveryone(message(sentAgo: 1, status: .sending, media: pending), isMine: true, now: now))
        XCTAssertTrue(DeleteRules.canDeleteForEveryone(message(sentAgo: 1, status: .sending), isMine: true, now: now))
    }

    func testReceiverCheck() {
        let sent = now.addingTimeInterval(-100_000)
        func ok(at: TimeInterval, received: TimeInterval = 100_000) -> Bool {
            DeleteRules.receiverAccepts(deleteAt: sent.addingTimeInterval(at), targetSentAt: sent,
                                        targetReceivedAt: now.addingTimeInterval(-received), now: now)
        }
        XCTAssertTrue(ok(at: 60))
        XCTAssertTrue(ok(at: 0))
        XCTAssertTrue(ok(at: 172_800 + 300))
        XCTAssertFalse(ok(at: 172_800 + 301))
        XCTAssertFalse(ok(at: -1))
        XCTAssertTrue(ok(at: 60, received: 172_800 + 30 * 86_400))
        XCTAssertFalse(ok(at: 60, received: 33 * 86_400))
    }
}
