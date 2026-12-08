import AppCore
import Foundation
import Messaging

/// What the notifications need from the chat list (mute, drafts) and from app lock.
@MainActor
enum NotificationHooks {
    /// Chats this device has muted.
    static func mutedChatIDs() -> Set<String> {
        NotificationActions.shared.model?.chatStore.mutedChatIDs ?? []
    }

    /// True when app lock is on. Unknown (no model yet) counts as on, like the extension's unreadable settings file.
    static func appLockOn() -> Bool {
        NotificationActions.shared.model?.appLockOn ?? true
    }

    /// "Show in notifications", from the shared app-group defaults. Missing or unknown means full.
    static func preview() -> NotificationPreview {
        guard let group = MessagingLocations.appGroupID else { return .full }
        return NotificationPreview(stored: UserDefaults(suiteName: group)?.string(forKey: NotificationPreview.defaultsKey))
    }

    /// Appends `text` on a new line to the chat's saved draft, and writes it at once (the app may be suspended next).
    static func saveReplyDraft(chatID: String, text: String) {
        guard let model = NotificationActions.shared.model else { return }
        model.chatStore.setDraft(chatID, ReplyDraft.appending(text, to: model.chatStore.draft(for: chatID)))
        model.chatStore.flushDrafts()
    }
}
