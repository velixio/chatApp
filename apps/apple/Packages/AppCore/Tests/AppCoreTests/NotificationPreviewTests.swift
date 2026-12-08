import Foundation
import Testing
@testable import AppCore

@Suite struct NotificationPreviewTests {
    @Test func storedValues() {
        #expect(NotificationPreview.defaultsKey == "notificationPreview")
        #expect(NotificationPreview(stored: "full") == .full)
        #expect(NotificationPreview(stored: "nameOnly") == .nameOnly)
        #expect(NotificationPreview(stored: "none") == .none)
        #expect(NotificationPreview(stored: nil) == .full)
        #expect(NotificationPreview(stored: "bogus") == .full)
    }

    private func plan(_ preview: NotificationPreview, lock: Bool = false, request: Bool = false, missed: Bool = false)
        -> PlannedNotification
    {
        NotificationPlan.content(
            chatID: "c1", sender: "Ana", text: "lunch?", muted: false, appLockOn: lock, missedCall: missed,
            isRequest: request, preview: preview)
    }

    @Test func fullIsAsBefore() {
        let p = plan(.full)
        #expect(p.title == "Ana" && p.body == "lunch?" && !p.hidesContent && !p.bodyNeedsTranslation)
        #expect(p.category == NotificationPlan.messageCategory)
        #expect(p.allowsReply && p.allowsThumbnail)
    }

    @Test func nameOnlyShowsNameAndGenericBody() {
        let p = plan(.nameOnly)
        #expect(p.title == "Ana" && p.body == "New message" && p.bodyNeedsTranslation && !p.hidesContent)
        #expect(p.category == NotificationPlan.lockedCategory)
        #expect(!p.allowsReply && !p.allowsThumbnail)
        #expect(p.threadIdentifier == "c1")
    }

    @Test func noneShowsNothing() {
        let p = plan(.none)
        #expect(p.title == "" && p.body == "New message" && p.bodyNeedsTranslation && p.hidesContent)
        #expect(p.category == NotificationPlan.lockedCategory)
        #expect(!p.allowsReply && !p.allowsThumbnail)
    }

    @Test func settingCanOnlyHideMore() {
        // App lock beats every choice.
        for preview in [NotificationPreview.full, .nameOnly, .none] {
            let p = plan(preview, lock: true)
            #expect(p.title == "" && p.hidesContent && !p.allowsReply && !p.allowsThumbnail)
        }
        // A request shows content but has no Reply under full; the other choices still hide more.
        let r = plan(.full, request: true)
        #expect(r.body == "lunch?" && !r.allowsReply)
        #expect(plan(.nameOnly, request: true).body == "New message")
        #expect(plan(.none, request: true).title == "")
    }

    @Test func missedCallsKeepTheirText() {
        #expect(plan(.nameOnly, missed: true).body == "Missed call")
        #expect(plan(.none, missed: true).body == "Missed call")
        #expect(plan(.none, missed: true).title == "")
    }

    @Test func mutedStaysSilent() {
        let p = NotificationPlan.content(
            chatID: "c", sender: "A", text: "t", muted: true, appLockOn: false, preview: .none)
        #expect(p.silent)
    }
}
