import XCTest
@testable import AppCore

final class MessageSelectionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 10_000_000)
    private func msg(_ id: String, mine: Bool = true, ago: TimeInterval = 10, content: MessageContent = .text("hi"),
                     status: DeliveryStatus = .sent) -> Message {
        Message(id: id, senderID: mine ? "me" : "o", sentAt: now.addingTimeInterval(-ago), content: content, status: status,
                replyToID: nil, reactions: [])
    }
    private func isMine(_ m: Message) -> Bool { m.senderID == "me" }

    func testBeginToggleAndCancel() {
        var s = MessageSelection()
        XCTAssertFalse(s.isActive)
        s.begin(with: "a")
        XCTAssertTrue(s.isActive)
        XCTAssertEqual(s.count, 1)
        s.toggle("b")
        XCTAssertEqual(s.count, 2)
        XCTAssertTrue(s.contains("b"))
        s.toggle("a")
        XCTAssertFalse(s.contains("a"))
        s.toggle("b")
        // Zero selected: still in selection mode, Delete is disabled.
        XCTAssertTrue(s.isActive)
        XCTAssertEqual(s.count, 0)
        XCTAssertFalse(s.canDelete)
        s.clear()
        XCTAssertFalse(s.isActive)
    }

    func testOnlyOrdinaryMessagesAreSelectable() {
        XCTAssertTrue(MessageSelection.canSelect(msg("a")))
        XCTAssertTrue(MessageSelection.canSelect(msg("a", content: .voice(duration: 2))))
        XCTAssertTrue(MessageSelection.canSelect(msg("a", status: .failed)))
        XCTAssertFalse(MessageSelection.canSelect(msg("a", content: .deleted)))
        XCTAssertFalse(MessageSelection.canSelect(msg("a", content: .unsupported)))
    }

    func testToggleIgnoresUnselectableAndInactive() {
        var s = MessageSelection()
        s.toggle("z")
        XCTAssertFalse(s.isActive)
        s.begin(with: "a")
        s.toggle("x", allowed: false)
        XCTAssertFalse(s.contains("x"))
    }

    func testEveryoneOfferedOnlyWhenAllPass() {
        let mine = [msg("a"), msg("b", ago: 172_799)]
        XCTAssertTrue(DeleteRules.canDeleteForEveryone(all: mine, isMine: isMine, now: now))
        XCTAssertFalse(DeleteRules.canDeleteForEveryone(all: mine + [msg("c", mine: false)], isMine: isMine, now: now))
        XCTAssertFalse(DeleteRules.canDeleteForEveryone(all: mine + [msg("c", ago: 172_801)], isMine: isMine, now: now))
        XCTAssertFalse(DeleteRules.canDeleteForEveryone(all: mine + [msg("c", status: .failed)], isMine: isMine, now: now))
        XCTAssertFalse(DeleteRules.canDeleteForEveryone(all: [], isMine: isMine, now: now))
    }

    func testWindowClosingDuringTheDialog() {
        let m = msg("a", ago: 172_790)
        XCTAssertTrue(DeleteRules.canDeleteForEveryone(all: [m], isMine: isMine, now: now))
        XCTAssertFalse(DeleteRules.canDeleteForEveryone(all: [m], isMine: isMine, now: now.addingTimeInterval(20)))
    }
}
