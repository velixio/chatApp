import XCTest

/// Multi-select delete on the Mac: Select from the bubble's menu, click more bubbles, Delete, Escape.
@MainActor
final class MacMultiSelectTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    func testSelectTwoMessagesAndDeleteOffersDeleteForMe() {
        let app = XCUIApplication.launched()
        let chats = app.element("mac.sidebar.chats")
        XCTAssertTrue(chats.waitToExist())
        chats.click()
        app.element("chatlist.row.chat-riya").click()
        let theirs = app.staticTexts["See you at 6, call me when you leave"]
        XCTAssertTrue(theirs.waitToExist())
        theirs.rightClick()
        XCTAssertTrue(app.menuItems["Select"].waitToExist())
        app.menuItems["Select"].click()
        XCTAssertTrue(app.element("chat.select.count").waitToExist())
        XCTAssertEqual(app.element("chat.select.count").label, "1 selected")
        app.staticTexts["Yes! Around 6 🙂"].click()
        XCTAssertEqual(app.element("chat.select.count").label, "2 selected")
        app.element("chat.select.delete").click()
        // Someone else's message in the selection: only Delete for Me.
        XCTAssertTrue(app.buttons["Delete for Me"].waitToExist())
        XCTAssertFalse(app.buttons["Delete for Everyone"].exists)
        app.buttons["Cancel"].click()
        // Escape leaves selection mode.
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.element("chat.composer.field").waitToExist())
        XCTAssertFalse(app.element("chat.select.count").exists)
    }
}
