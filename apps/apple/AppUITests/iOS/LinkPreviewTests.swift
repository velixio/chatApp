import XCTest

/// Link previews (spec 6.3) in sample mode: a canned page answers every https link, so no network is used.
@MainActor
final class LinkPreviewTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func openPrivacy(_ app: XCUIApplication) -> XCUIElement {
        app.tab("Settings").tap()
        XCTAssertTrue(app.element("settings.privacy").waitToExist())
        app.element("settings.privacy").tap()
        let toggle = app.element("privacy.linkpreviews")
        XCTAssertTrue(toggle.scrollToExist(in: app))
        return toggle
    }

    private func turnOn(_ app: XCUIApplication) {
        let toggle = openPrivacy(app)
        // On iOS 27 a tap on the row's edge may not flip it: tap the switch element itself when there is one.
        let sw = app.switches["privacy.linkpreviews"]
        if sw.exists { sw.tap() } else if toggle.switches.firstMatch.exists { toggle.switches.firstMatch.tap() } else {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        }
        let target = sw.exists ? sw : toggle
        let done = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '1'"), object: target)
        if XCTWaiter().wait(for: [done], timeout: 4) != .completed {
            XCTFail("Link previews switch did not turn on (value \(String(describing: target.value))). Hierarchy:\n\(app.hierarchy(around: "linkpreviews"))")
        }
        app.tab("Chats").tap()
    }

    private func field(_ app: XCUIApplication) -> XCUIElement {
        let field = app.textFields["chat.composer.field"].exists ? app.textFields["chat.composer.field"] : app.textViews["chat.composer.field"]
        XCTAssertTrue(field.waitToExist())
        return field
    }

    func testPrivacySwitchExistsAndIsOff() {
        let app = XCUIApplication.launched()
        let toggle = openPrivacy(app)
        XCTAssertTrue(toggle.label.contains("Link previews"))
        XCTAssertEqual(toggle.value as? String, "0")
        XCTAssertTrue(app.staticTexts["Websites you preview see your IP address."].exists)
    }

    func testNothingIsOfferedWhileTheSwitchIsOff() {
        let app = XCUIApplication.launched()
        app.element("chatlist.row.chat-riya").tap()
        let field = field(app)
        field.tap()
        field.typeText("look https://example.com/page ")
        XCTAssertFalse(app.element("chat.linkpreview.card").waitForExistence(timeout: 3))
    }

    func testTheSampleMessageShowsThePreviewCard() {
        let app = XCUIApplication.launched()
        turnOn(app)
        app.element("chatlist.row.chat-riya").tap()
        let field = field(app)
        field.tap()
        field.typeText("look https://example.com/page ")
        let card = app.element("chat.linkpreview.card")
        XCTAssertTrue(card.waitToExist(10), "the composer shows the canned preview")
        XCTAssertTrue(app.element("chat.linkpreview.remove").exists)
        app.element("chat.composer.send").tap()
        XCTAssertFalse(app.element("chat.linkpreview.composer").waitForExistence(timeout: 2), "the composer card is gone after Send")
        let bubbleCard = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Link preview")).firstMatch
        XCTAssertTrue(bubbleCard.waitToExist(), "the sent message shows the card")
        XCTAssertEqual(bubbleCard.value as? String, "Example Page")
    }

    func testRemovedPreviewStaysRemoved() {
        let app = XCUIApplication.launched()
        turnOn(app)
        app.element("chatlist.row.chat-riya").tap()
        let field = field(app)
        field.tap()
        field.typeText("look https://example.com/page ")
        XCTAssertTrue(app.element("chat.linkpreview.card").waitToExist(10))
        app.element("chat.linkpreview.remove").tap()
        XCTAssertFalse(app.element("chat.linkpreview.composer").exists)
        field.typeText("and more")
        XCTAssertFalse(app.element("chat.linkpreview.card").waitForExistence(timeout: 3), "removed stays removed for this draft")
        app.element("chat.composer.send").tap()
        XCTAssertFalse(app.element("chat.linkpreview.card").waitForExistence(timeout: 2), "a message sent without the preview has none")
    }
}
