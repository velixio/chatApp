import XCTest

@MainActor
extension XCUIApplication {
    /// Launches the app with UI-test launch arguments (see `LaunchOptions` in the app).
    static func launched(skipOnboarding: Bool = true, network: String = "mobile", extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        var args = ["-ApplePersistenceIgnoreState", "YES", "-uiTesting", "-sampleData", "-network", network] + extra
        if skipOnboarding { args.append("-skipOnboarding") }
        app.launchArguments = args
        app.launch()
        #if os(macOS)
        // A freshly launched Mac app on a CI runner may not be frontmost; make sure its window is up.
        app.activate()
        if !app.windows.firstMatch.waitForExistence(timeout: 10) {
            // SwiftUI did not open the main window on this runner: ask for one through File > New Window.
            print("No window after launch; using File > New Window")
            app.menuBars.menuBarItems["File"].click()
            app.menuBars.menuItems["New Window"].click()
            if !app.windows.firstMatch.waitForExistence(timeout: 10) {
                print("Still no window: \(app.debugDescription)")
            }
        }
        #endif
        return app
    }

    func element(_ identifier: String) -> XCUIElement {
        descendants(matching: .any)[identifier].firstMatch
    }

    /// Hierarchy text for a failure message: `debugDescription` trimmed to about 4 KB around the first line that
    /// mentions `focus` (or its start when nothing matches), so the CI annotation shows what was on screen.
    func hierarchy(around focus: String? = nil) -> String {
        let lines = debugDescription.components(separatedBy: "\n")
        var start = 0
        if let focus, let hit = lines.firstIndex(where: { $0.localizedCaseInsensitiveContains(focus) }) { start = max(0, hit - 10) }
        var out = ""
        for line in lines[start...] {
            if out.utf8.count + line.utf8.count > 4000 { break }
            out += line + "\n"
        }
        return out
    }

    /// Fails with the hierarchy in the message when `element` does not show up.
    @discardableResult
    func expect(_ element: XCUIElement, _ what: String, timeout: TimeInterval = 5, focus: String? = nil,
                file: StaticString = #filePath, line: UInt = #line) -> Bool {
        let found = element.waitForExistence(timeout: timeout)
        if !found { XCTFail("\(what) not found. Hierarchy:\n\(hierarchy(around: focus))", file: file, line: line) }
        return found
    }

    /// Closes a confirmation dialog or action sheet. On iOS 26 and later it may be a popover without a Cancel
    /// button, closed by tapping outside it.
    func dismissDialog(cancelIdentifier: String) {
        let cancel = buttons[cancelIdentifier].exists ? buttons[cancelIdentifier] : buttons["Cancel"]
        if cancel.waitForExistence(timeout: 1.5) { cancel.tap(); return }
        #if os(macOS)
        typeKey(.escape, modifierFlags: [])
        #else
        // A popover without Cancel: the system's dismiss region, else a tap on the window outside the dialog.
        let region = otherElements["PopoverDismissRegion"]
        if region.exists { region.tap(); return }
        let window = windows.firstMatch
        for point in [CGVector(dx: 0.5, dy: 0.04), CGVector(dx: 0.05, dy: 0.5), CGVector(dx: 0.95, dy: 0.5)] {
            window.coordinate(withNormalizedOffset: point).tap()
            if buttons["Delete for Me"].waitForNonExistence(timeout: 1.5) { return }
        }
        #endif
    }

    /// Tab bar button by its visible title ("Chats", "Calls", ...).
    func tab(_ title: String) -> XCUIElement {
        tabBars.buttons[title].firstMatch
    }
}

@MainActor
extension XCUIElement {
    @discardableResult
    func waitToExist(_ timeout: TimeInterval = 5) -> Bool {
        let found = waitForExistence(timeout: timeout)
        // Put the accessibility tree in the CI log when an element is missing.
        if !found { print("Element missing: \(debugDescription)") }
        return found
    }

    /// Swipes up (at most `maxSwipes` times) until the element exists; for rows in lazy lists.
    func scrollToExist(in app: XCUIApplication, maxSwipes: Int = 6) -> Bool {
        if waitForExistence(timeout: 2) { return true }
        for _ in 0..<maxSwipes {
            app.swipeUp()
            if exists { return true }
        }
        return waitToExist(2)
    }

    /// Waits until the element stops moving (the chat list is still scrolling to its start position for a moment
    /// after it opens, and a press that starts during that scroll is cancelled).
    @discardableResult
    func waitUntilStill(timeout: TimeInterval = 6, for still: TimeInterval = 0.8) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var last = frame
        var since = Date()
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.2)
            let now = frame
            if now != last { last = now; since = Date() }
            if Date().timeIntervalSince(since) >= still { return true }
        }
        return false
    }

    /// Scrolls until the element is also clear of the tab bar. `scrollToExist` stops as soon as the element is in
    /// the tree, which can be under the bar, and a tap there lands on the bar and leaves the screen.
    func scrollToTap(in app: XCUIApplication, maxSwipes: Int = 4) -> Bool {
        guard scrollToExist(in: app) else { return false }
        let bar = app.tabBars.firstMatch
        for _ in 0..<maxSwipes {
            let limit = bar.exists ? bar.frame.minY : app.frame.maxY
            if frame.maxY <= limit - 8 { return true }
            app.swipeUp()
        }
        return exists
    }
}
