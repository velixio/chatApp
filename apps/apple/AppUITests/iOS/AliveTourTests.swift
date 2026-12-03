import XCTest

/// The screens that gained motion still work: send, the long-press menu, a reaction, a quoted reply, a photo and a
/// call. Animations are off under UI tests, so the pictures are still (`tour-alive-<nn>-<screen>`). A missing stop
/// is skipped, not failed.
@MainActor
final class AliveTourTests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    func testAliveTour() {
        var count = 0
        func shot(_ screen: String) {
            count += 1
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = String(format: "tour-alive-%02d-%@", count, screen)
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        let app = XCUIApplication.launched()
        guard tourTap(app.element("chatlist.row.chat-riya")) else { return }
        _ = app.element("chat.composer.field").waitForExistence(timeout: 8)

        // Send a message.
        let field = app.textFields["chat.composer.field"].exists ? app.textFields["chat.composer.field"] : app.textViews["chat.composer.field"]
        if field.exists {
            field.tap()
            field.typeText("On my way")
            shot("composer-text")
            if tourTap(app.element("chat.composer.send")) { shot("sent") }
        }

        // Long-press menu, then a reaction.
        let bubble = app.staticTexts["See you at 6, call me when you leave"]
        if bubble.waitForExistence(timeout: 8) {
            bubble.waitUntilStill()
            bubble.press(forDuration: 1.0)
            shot("menu")
            if tourTap(app.buttons["React 👍"], timeout: 4) { shot("reaction") }
        }

        // A quoted reply: tapping the quote jumps to the original.
        let quote = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'chat.quote.'")).firstMatch
        // The menu is closed and the list still before the quote is tapped; a quote under the composer scrolls clear first.
        _ = app.buttons["Reply"].waitForNonExistence(timeout: 3)
        if quote.waitForExistence(timeout: 4) {
            quote.waitUntilStill()
            // Under the composer or the menu's dimming: drag the list down a little, then tap only a reachable quote.
            if !quote.isHittable { app.swipeDown(); quote.waitUntilStill() }
            if quote.isHittable { quote.tap(); shot("quote-jump") } else { print("Tour: skipped, quote not reachable") }
        }

        // A photo opens and closes.
        let photo = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'chat.media.open.'")).firstMatch
        var swipes = 0
        while !photo.exists, swipes < 6 {
            app.swipeDown()
            swipes += 1
        }
        if tourTap(photo, timeout: 4) {
            shot("photo-open")
            let close = app.buttons["Close"].exists ? app.buttons["Close"] : app.buttons["Done"]
            if close.exists { close.tap() } else { app.swipeDown() }
            shot("photo-closed")
        }

        // The call screen.
        if tourTap(app.element("chat.call.audio"), timeout: 4), app.element("call.mode").waitForExistence(timeout: 8) {
            shot("call")
            _ = tourTap(app.element("call.ctrl.mute"), timeout: 4)
            shot("call-muted")
        }
    }

    /// The typing bubble shows while Riya types, the scroll button comes and goes, and the app stays responsive.
    /// Only that things exist and answer; the animations themselves are off under UI tests.
    func testTypingBubbleAndScrollButton() {
        let app = XCUIApplication.launched(extra: ["-scriptedTyping"])
        guard tourTap(app.element("chatlist.row.chat-riya")) else { return }
        _ = app.element("chat.composer.field").waitForExistence(timeout: 8)
        XCTAssertTrue(app.element("chat.typingBubble").waitForExistence(timeout: 8), "the typing bubble shows while she types")

        var swipes = 0
        while !app.element("chat.scrollToNewest").exists, swipes < 6 {
            app.swipeDown()
            swipes += 1
        }
        if tourTap(app.element("chat.scrollToNewest"), timeout: 4) {
            XCTAssertTrue(app.element("chat.composer.field").waitForExistence(timeout: 4), "still responsive after the jump to the end")
        }
    }
}
