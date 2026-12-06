import Foundation

/// Items in a message's context menu (spec 5.2).
public enum MessageAction: Equatable, Sendable { case reply, react, copy, forward, edit, delete }

public enum MessageActions {
    /// The six quick reactions, in menu order.
    public static let reactionEmoji = ["👍", "❤️", "😂", "😮", "😢", "🙏"]

    /// Which menu items apply to `message`, in the spec 5.2 order.
    public static func available(for message: Message, isMine: Bool) -> [MessageAction] {
        let isText: Bool
        var canEdit = false
        switch message.content {
        case .deleted, .system, .call, .unsupported: return []
        case .text: isText = true; canEdit = true
        case .photo, .file: isText = false; canEdit = true   // the sender may add, change or remove the caption
        case .voice, .poll: isText = false
        }
        // A caption can be copied like a text.
        let hasCaption = message.caption != nil
        if isMine, message.status == .failed {
            return isText || hasCaption ? [.copy, .delete] : [.delete]
        }
        var actions: [MessageAction] = [.reply, .react]
        if isText { actions += [.copy, .forward] } else if hasCaption { actions.append(.copy) }
        if isMine, canEdit { actions.append(.edit) }
        actions.append(.delete)   // mine: for everyone and/or for me; someone else's: for me only (`DeleteRules`)
        return actions
    }

    /// Whether `action`, picked from a menu built earlier, may still run against the message as it is now.
    /// `current` is nil when the message vanished. Guards against remote deletes and failed sends.
    public static func isStillApplicable(_ action: MessageAction, current: Message?, isMine: Bool) -> Bool {
        guard let current else { return false }
        return available(for: current, isMine: isMine).contains(action)
    }
}

/// Who may be asked to delete what, and when a received delete counts (spec 2026-12-06).
public enum DeleteRules {
    /// How long after sending the sender may still delete for everyone: 2 days.
    public static let everyoneWindow: TimeInterval = 172_800
    /// Clock difference allowed between the sender's delete and the message's own time: 5 minutes.
    public static let clockSkew: TimeInterval = 300
    /// How long the server keeps an undelivered item: a delete may arrive this much after the window.
    public static let inboxRetention: TimeInterval = 30 * 86_400

    /// Whether "Delete for Everyone" is offered: my own message that was queued to the server, sent at most
    /// `everyoneWindow` ago. A failed or still-uploading message was never queued, so only "Delete for Me" applies.
    public static func canDeleteForEveryone(_ message: Message, isMine: Bool, now: Date) -> Bool {
        guard isMine, message.status != .failed else { return false }
        switch message.content {
        case .deleted, .system, .call, .unsupported: return false
        default: break
        }
        if let id = message.media?.attachmentID, id.hasPrefix("pending-") { return false }
        return now.timeIntervalSince(message.sentAt) <= everyoneWindow
    }

    /// Whether a received delete may remove its target (the caller has checked chat and sender):
    /// `deleteAt - targetSentAt` in 0...window+skew, and the target arrived at most window+retention ago.
    public static func receiverAccepts(deleteAt: Date, targetSentAt: Date, targetReceivedAt: Date, now: Date) -> Bool {
        let gap = deleteAt.timeIntervalSince(targetSentAt)
        guard gap >= 0, gap <= everyoneWindow + clockSkew else { return false }
        return now.timeIntervalSince(targetReceivedAt) <= everyoneWindow + inboxRetention
    }
}

extension DeleteRules {
    /// Whether the multi-select delete dialog offers "Delete for Everyone": every selected message passes the
    /// single-message rule. An empty selection offers nothing.
    public static func canDeleteForEveryone(all messages: [Message], isMine: (Message) -> Bool, now: Date) -> Bool {
        !messages.isEmpty && messages.allSatisfy { canDeleteForEveryone($0, isMine: isMine($0), now: now) }
    }
}

/// The messages picked in selection mode (spec 2026-12-06, F3). `isActive` stays true at zero picked, so the person
/// can pick again; Cancel, Back or Escape clears it.
public struct MessageSelection: Equatable, Sendable {
    public private(set) var isActive = false
    public private(set) var ids: Set<String> = []

    public init() {}

    public var count: Int { ids.count }
    /// The Delete button is disabled at zero.
    public var canDelete: Bool { isActive && !ids.isEmpty }
    public func contains(_ id: String) -> Bool { ids.contains(id) }

    /// System, call, deleted and unsupported rows can't be selected.
    public static func canSelect(_ message: Message) -> Bool {
        !MessageActions.available(for: message, isMine: false).isEmpty
    }

    public mutating func begin(with id: String) { isActive = true; ids = [id] }

    /// Removing always works; adding only when `allowed` (the row can be selected).
    public mutating func toggle(_ id: String, allowed: Bool = true) {
        guard isActive else { return }
        if ids.contains(id) { ids.remove(id) } else if allowed { ids.insert(id) }
    }

    public mutating func clear() { isActive = false; ids = [] }
}

/// Drops a repeat of the same reaction on the same message within a short window, so a double tap
/// does not add and then remove it.
public struct ReactionGate: Sendable {
    public static let window: TimeInterval = 0.6
    private var lastMessageID: String?
    private var lastEmoji: String?
    private var lastAt: Date?

    public init() {}

    public mutating func allow(messageID: String, emoji: String, at now: Date) -> Bool {
        if lastMessageID == messageID, lastEmoji == emoji, let lastAt, now.timeIntervalSince(lastAt) < Self.window {
            return false
        }
        lastMessageID = messageID
        lastEmoji = emoji
        lastAt = now
        return true
    }
}
