import XCTest

/// Walks the Mac window in sample mode and attaches `tour-<nn>-<screen>` pictures of the app window. Nothing here
/// asserts: a missing element only skips that stop.
@MainActor
final class MacScreenshotTourTests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    func testTour() {
        let tour = TourRecorder(self)
        let app = XCUIApplication.launched(extra: ["-sampleMemberGroup"])
        func shot(_ screen: String) { tour.attach(app.windows.firstMatch.screenshot(), as: screen) }

        if app.element("chatlist.row.chat-riya").waitForExistence(timeout: 10) { shot("chat-list") }
        if tourTap(app.element("chatlist.row.chat-riya")) {
            if app.element("chat.composer.field").waitForExistence(timeout: 8) { shot("chat-1to1") }
            shot("window-chat-open")
            if tourTap(app.element("chat.header")), app.element("chatinfo.media").waitForExistence(timeout: 8) { shot("chat-info") }
        }
        // A group chat with messages, and its info page.
        if tourTap(app.element("mac.sidebar.chats")), tourTap(app.element("chatlist.row.g:sample-family"), timeout: 4) {
            if app.element("chat.composer.field").waitForExistence(timeout: 8) { shot("chat-group") }
            if tourTap(app.element("chat.header")), app.element("groupinfo.name").waitForExistence(timeout: 8) { shot("group-info") }
        }
        if tourTap(app.element("mac.sidebar.calls")) {
            let rows = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'calls.row.'"))
            _ = rows.firstMatch.waitForExistence(timeout: 8)
            shot("calls-empty-detail")
        }
        if tourTap(app.element("mac.sidebar.contacts")) {
            _ = app.element("contacts.invite").waitForExistence(timeout: 8)
            shot("contacts-empty-detail")
        }
        // Settings is its own window (⌘,): take that window alone, then two of its pages.
        app.typeKey(",", modifierFlags: .command)
        let settings = app.windows.containing(.any, identifier: "settings.profile").firstMatch
        if settings.waitForExistence(timeout: 8) {
            tour.attach(settings.screenshot(), as: "settings-window")
            if tourTap(app.element("settings.profile"), timeout: 4) { tour.attach(settings.screenshot(), as: "settings-account") }
            if tourTap(app.element("settings.data"), timeout: 4) { tour.attach(settings.screenshot(), as: "settings-storage") }
            if tourTap(app.element("settings.privacy"), timeout: 4) { tour.attach(settings.screenshot(), as: "settings-privacy") }
        }
        tour.finish()
    }

    /// Onboarding: every screen of the two-pane window, light. Welcome and Name again in dark.
    func testOnboardingTour() {
        let tour = TourRecorder(self, first: 100)
        var app = XCUIApplication.launched(skipOnboarding: false)
        func shot(_ screen: String) { tour.attach(app.windows.firstMatch.screenshot(), as: screen) }
        if app.element("welcome.start").waitForExistence(timeout: 10) { shot("onboarding-welcome") }
        if tourTap(app.element("welcome.haveaccount")), app.element("link.qr").waitForExistence(timeout: 8) {
            shot("onboarding-sign-in")
            if tourTap(app.element("link.nodevice")), app.element("lost.passkey").waitForExistence(timeout: 8) {
                shot("onboarding-sign-in-no-device")
                app.buttons["onboarding.back"].click()
            }
            app.buttons["onboarding.back"].click()
        }
        if tourTap(app.element("welcome.otherserver")), app.element("invite.field").waitForExistence(timeout: 8) {
            shot("onboarding-other-server")
            app.buttons["onboarding.back"].click()
        }
        if tourTap(app.element("welcome.start")), app.element("invite.field").waitForExistence(timeout: 8) {
            shot("onboarding-invite")
            app.textFields["invite.field"].click()
            app.textFields["invite.field"].typeText("BETA-2026")
            if tourTap(app.element("invite.submit")), app.textFields["account.name"].waitForExistence(timeout: 8) {
                app.textFields["account.name"].click()
                app.textFields["account.name"].typeText("Maya")
                _ = app.element("name.chip").waitForExistence(timeout: 8)
                shot("onboarding-name")
                if tourTap(app.element("name.continue")), app.textFields["account.email"].waitForExistence(timeout: 8) {
                    shot("onboarding-email")
                    app.textFields["account.email"].click()
                    app.textFields["account.email"].typeText("maya@example.com")
                    if tourTap(app.element("email.continue")), app.textFields["verify.field"].waitForExistence(timeout: 8) {
                        shot("onboarding-code")
                        app.textFields["verify.field"].click()
                        app.textFields["verify.field"].typeText("123456")
                        if app.element("passkey.create").waitForExistence(timeout: 8) { shot("onboarding-passkey") }
                    }
                }
            }
        }
        // Dark: a fresh launch, welcome and the invite screen.
        app = XCUIApplication.launched(skipOnboarding: false, extra: ["-appearance", "dark"])
        if app.element("welcome.start").waitForExistence(timeout: 10) { shot("dark-onboarding-welcome") }
        if tourTap(app.element("welcome.start")), app.element("invite.field").waitForExistence(timeout: 8) { shot("dark-onboarding-invite") }
        tour.finish()
    }

    /// Dark mode: a fresh launch (a relaunch inside one test lost its window), then wait for the window before the pictures.
    func testDarkTour() {
        let tour = TourRecorder(self, first: 60)
        let app = XCUIApplication.launched(extra: ["-appearance", "dark", "-sampleMemberGroup"])
        guard app.windows.firstMatch.waitForExistence(timeout: 20) else { print("Tour: no window in dark mode"); tour.finish(); return }
        func shot(_ screen: String) { tour.attach(app.windows.firstMatch.screenshot(), as: screen) }
        if app.element("chatlist.row.chat-riya").waitForExistence(timeout: 15) { shot("dark-chat-list") }
        if tourTap(app.element("chatlist.row.g:sample-family"), timeout: 6) {
            if app.element("chat.composer.field").waitForExistence(timeout: 8) { shot("dark-chat-group") }
            if tourTap(app.element("chat.header")), app.element("groupinfo.name").waitForExistence(timeout: 8) { shot("dark-group-info") }
        }
        if tourTap(app.element("chatlist.row.chat-riya"), timeout: 4), tourTap(app.element("chat.header")),
           app.element("chatinfo.media").waitForExistence(timeout: 8) { shot("dark-chat-info") }
        app.typeKey(",", modifierFlags: .command)
        let settings = app.windows.containing(.any, identifier: "settings.profile").firstMatch
        if settings.waitForExistence(timeout: 8) { tour.attach(settings.screenshot(), as: "dark-settings-window") }
        tour.finish()
    }

    /// The notice shown when the server has suspended the account.
    func testSuspendedTour() {
        let tour = TourRecorder(self, first: 90)
        let app = XCUIApplication.launched(extra: ["-sampleSuspended"])
        if app.element("chatlist.suspended").waitForExistence(timeout: 10) { tour.attach(app.windows.firstMatch.screenshot(), as: "suspended-chat-list") }
        tour.finish()
    }
}
