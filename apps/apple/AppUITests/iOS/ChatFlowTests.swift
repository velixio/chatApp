import XCTest

@MainActor
final class ChatFlowTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    func testFoldersFilterAndStrip() {
        let app = XCUIApplication.launched(network: "mobile")
        // Sample mode always reports a connection, so no banner (and no server address) shows.
        XCTAssertTrue(app.element("chatlist.chip.all").waitToExist())
        XCTAssertFalse(app.element("chatlist.strip").exists)
        XCTAssertFalse(app.element("chatlist.requests").exists)

        app.element("chatlist.chip.unread").tap()
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'chatlist.row.'"))
        // Riya, the muted chat with Dev and the muted Family group have unread messages in the sample.
        XCTAssertEqual(rows.count, 3)
        XCTAssertTrue(app.element("chatlist.row.chat-riya").exists)
    }

    func testSendMessage() {
        let app = XCUIApplication.launched()
        app.element("chatlist.row.chat-riya").tap()
        let field = app.textFields["chat.composer.field"].exists ? app.textFields["chat.composer.field"] : app.textViews["chat.composer.field"]
        XCTAssertTrue(field.waitToExist())
        field.tap()
        field.typeText("Hello")
        app.element("chat.composer.send").tap()
        XCTAssertTrue(app.staticTexts["Hello"].waitToExist())
        XCTAssertFalse(app.element("chat.composer.send").exists, "Send turns back into the mic when the field is empty")
    }

    /// Sample photos are a drawn picture that is already on the device, so on any network the bubble shows it (labelled
    /// with the size) and never offers a Download button. When a photo is fetched by itself is decided by the
    /// auto-download rules, which the package tests cover.
    func testSamplePhotoShowsItsSizeAndNoDownloadButtonOnMobile() {
        let mobile = XCUIApplication.launched(network: "mobile")
        let row = mobile.element("chatlist.row.chat-meera")
        XCTAssertTrue(row.scrollToExist(in: mobile))
        row.tap()
        XCTAssertTrue(mobile.element("chat.header").waitToExist())
        let photo = mobile.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Photo · 240 KB")).firstMatch
        XCTAssertTrue(photo.waitToExist())
        XCTAssertFalse(mobile.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'chat.media.download.'")).firstMatch.exists)
    }

    func testEncryptionOnlyInInfo() {
        let app = XCUIApplication.launched()
        app.element("chatlist.chip.all").tap()
        app.element("chatlist.row.chat-sam").tap()
        XCTAssertTrue(app.element("chat.header").waitToExist())
        let encryptedText = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'encrypted'"))
        XCTAssertEqual(encryptedText.count, 0)
        app.element("chat.header").tap()
        let info = app.element("chatinfo.encryption")
        XCTAssertTrue(info.waitToExist())
        XCTAssertEqual(info.label, "The server admin can read this chat")
    }

    func testVerifyShowsSafetyNumber() {
        let app = XCUIApplication.launched()
        app.element("chatlist.chip.all").tap()
        app.element("chatlist.row.chat-sam").tap()
        XCTAssertTrue(app.element("chat.header").waitToExist())
        app.element("chat.header").tap()
        XCTAssertTrue(app.element("chatinfo.encryption").waitToExist())
        app.buttons["Verify"].tap()
        let groups = app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH 'verify.group.'"))
        XCTAssertTrue(app.element("verify.group.0").waitToExist())
        XCTAssertEqual(groups.count, 12)

        let toggle = app.switches["verify.toggle"]
        XCTAssertTrue(toggle.waitToExist())
        XCTAssertEqual(toggle.value as? String, "0")
        // The switch sits at the trailing edge of its row.
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(app.switches["verify.toggle"].value as? String, "1")

        app.buttons["Done"].tap()
        XCTAssertTrue(app.element("chatinfo.verified").waitToExist())
        app.buttons["Verify"].tap()
        XCTAssertTrue(app.switches["verify.toggle"].waitToExist())
        XCTAssertEqual(app.switches["verify.toggle"].value as? String, "1")
    }

    func testAddRequestFromBar() {
        let app = XCUIApplication.launched()
        app.element("chatlist.row.chat-stranger1").tap()
        XCTAssertTrue(app.element("request.bar").waitToExist())
        app.element("request.add").tap()
        XCTAssertTrue(app.element("chat.composer.field").waitToExist())
        XCTAssertFalse(app.element("request.bar").exists)
    }

    func testAddContactByUsername() {
        let app = XCUIApplication.launched()
        app.tab("Contacts").tap()
        app.element("contacts.add").tap()
        let field = app.textFields["addcontact.field"]
        XCTAssertTrue(field.waitToExist())
        field.tap()
        field.typeText("neha")
        app.element("addcontact.submit").tap()
        XCTAssertTrue(app.element("contacts.row.neha").scrollToExist(in: app))
    }

    /// The Family sample group opens with an "Unread messages" marker; scrolling up through its poll, file and picture
    /// rows must leave the app answering.
    func testScrollingUpInAGroupWithUnreadMarkerKeepsTheAppResponsive() {
        scrollUpInGroup("g:sample-family")
    }

    /// The Book club sample group has the same kinds of rows and no unread marker. Together with the test above it
    /// tells a freeze that needs the marker from one that only needs the rows.
    func testScrollingUpInAGroupWithoutUnreadMarkerKeepsTheAppResponsive() {
        scrollUpInGroup("g:sample-members")
    }

    /// The most each chat counter (`ChatDebug` in the app, debug builds) may reach while a sample group is opened and
    /// scrolled up twice, and the most it may still move once the screen is at rest. A redraw, scroll or layout loop
    /// passes these within a second.
    private static let counterLimits: [(name: String, most: Int, atRest: Int)] = [
        ("listBody", 60, 3), ("rowAppear", 200, 3), ("rowDisappear", 200, 3),
        ("newestAppear", 8, 0), ("newestDisappear", 8, 0), ("atBottomChange", 8, 0),
        ("loadOlder", 4, 0), ("syncHistory", 12, 3),
        ("scrollBottom", 6, 0), ("scrollMarker", 2, 0), ("scrollKeep", 4, 0), ("scrollJump", 0, 0), ("listRebuild", 0, 0),
        ("layoutSize", 100_000, 1_000), ("layoutPlace", 100_000, 1_000), ("listMoves", 5_000, 30),
    ]

    private func scrollUpInGroup(_ chatID: String) {
        // `-chatScrollProbe` also traces where the list is, for the hang report of scripts/test-ios.sh.
        let app = XCUIApplication.launched(extra: ["-sampleMemberGroup", "-chatScrollProbe"])
        let row = app.element("chatlist.row.\(chatID)")
        if !row.waitForExistence(timeout: 10) { XCTAssertTrue(row.scrollToExist(in: app), "No chat list row for \(chatID)") }
        row.tap()
        XCTAssertTrue(app.element("chat.composer.field").waitForExistence(timeout: 8))
        app.swipeDown()
        app.swipeDown()
        let header = app.element("chat.header")
        XCTAssertTrue(header.waitForExistence(timeout: 10),
                      "The app stopped answering after scrolling up in \(chatID); its counters are in the hang report of test-ios.sh")

        // The counters reach the screen a moment late: read once things are at rest, then again to see them stand still.
        Thread.sleep(forTimeInterval: 1)
        let rested = chatCounters(app)
        Thread.sleep(forTimeInterval: 1.5)
        let later = chatCounters(app)
        print("Chat counters after scrolling up in \(chatID): \(later.text)")
        XCTAssertFalse(later.values.isEmpty, "No chat counters to read in \(chatID): '\(later.text)'")
        var problems: [String] = []
        for limit in Self.counterLimits {
            let value = later.values[limit.name] ?? 0
            let moved = value - (rested.values[limit.name] ?? 0)
            if value > limit.most { problems.append("\(limit.name) is \(value), over \(limit.most)") }
            if moved > limit.atRest { problems.append("\(limit.name) still moved by \(moved) at rest, over \(limit.atRest)") }
        }
        if !problems.isEmpty {
            XCTFail("Chat counters after scrolling up in \(chatID): \(problems.joined(separator: "; ")). All: \(later.text)")
        }

        header.tap()
        XCTAssertTrue(app.element("groupinfo.name").waitForExistence(timeout: 10), "Chat counters: \(later.text)")
    }

    /// The app's chat counters ("name=number ..."), as text and as numbers. Empty when the element is not there.
    private func chatCounters(_ app: XCUIApplication) -> (text: String, values: [String: Int]) {
        let element = app.element("chat.debug.counters")
        guard element.waitForExistence(timeout: 5), let text = element.value as? String else { return ("", [:]) }
        var values: [String: Int] = [:]
        for word in text.split(separator: " ") {
            let pair = word.split(separator: "=")
            if pair.count == 2, let number = Int(pair[1]) { values[String(pair[0])] = number }
        }
        return (text, values)
    }
}
