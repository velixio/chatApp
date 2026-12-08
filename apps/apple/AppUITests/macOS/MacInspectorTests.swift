import XCTest

@MainActor
final class MacInspectorTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    /// The info toggle opens the trailing inspector, and it stays open when another chat is selected.
    func testInfoInspectorStaysOpenAcrossChats() {
        let app = XCUIApplication.launched()
        XCTAssertTrue(app.element("mac.sidebar.chats").waitToExist())
        app.element("chatlist.row.chat-riya").click()
        XCTAssertTrue(app.element("chat.composer.field").waitToExist())
        app.element("chat.menu.info").click()
        XCTAssertTrue(app.element("chatinfo.media").waitToExist())
        let other = app.element("chatlist.row.chat-arjun")
        if other.exists {
            other.click()
            XCTAssertTrue(app.element("chatinfo.media").waitToExist())
        }
    }
}
