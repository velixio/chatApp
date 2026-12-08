import XCTest

@MainActor
final class MacInspectorTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    /// The Info toolbar button opens the chat's info page.
    func testInfoButtonOpensChatInfo() {
        let app = XCUIApplication.launched()
        XCTAssertTrue(app.element("mac.sidebar.chats").waitToExist())
        app.element("chatlist.row.chat-riya").click()
        XCTAssertTrue(app.element("chat.composer.field").waitToExist())
        app.element("chat.menu.info").click()
        XCTAssertTrue(app.element("chatinfo.media").waitToExist())
    }
}
