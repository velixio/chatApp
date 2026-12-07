import Foundation

public struct Contact: Identifiable, Hashable, Codable, Sendable {
    public var id: String
    public var displayName: String
    public var username: String

    public init(id: String, displayName: String, username: String) {
        self.id = id
        self.displayName = displayName
        self.username = username
    }

    /// "@name" for display, or `nil` when no username is known (never a bare "@").
    public var handle: String? {
        let name = username.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : "@" + name
    }

    /// The name to show: the display name, else the username, else `unknown` (the caller's localized word).
    public func shownName(unknown: String) -> String {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        return handle.map { String($0.dropFirst()) } ?? unknown
    }
}

/// Shown only on the chat info page (UI design §5).
public enum ChatEncryption: Hashable, Codable, Sendable {
    case endToEnd, serverReadable

    public var infoText: String {
        switch self {
        case .endToEnd: "End-to-end encrypted"
        case .serverReadable: "The server admin can read this chat"
        }
    }
}

public enum CallSummary: Hashable, Codable, Sendable {
    case missedAudio, missedVideo
    case audio(duration: TimeInterval)
    case video(duration: TimeInterval)
}

public enum MessageContent: Hashable, Codable, Sendable {
    case text(String)
    case voice(duration: TimeInterval)
    case photo(bytes: Int64)
    case file(name: String, bytes: Int64)
    case call(CallSummary)
    /// A poll with the votes known for it.
    case poll(PollContent)
    /// The sender deleted it (Design: content table `delete`).
    case deleted
    /// Unknown kind or newer format: "Update [App] to see this message".
    case unsupported
    /// A line in the chat, not a bubble (Design 19, 20).
    case system(SystemEvent)
}

/// Chat lines for device and safety changes. `name == nil` means "You".
public enum SystemEvent: Hashable, Codable, Sendable {
    case deviceAdded(name: String?)
    case deviceRemoved(name: String?)
    case safetyNumberChanged
    case messagesPaused
    /// Disappearing messages were set to `seconds` (0 = turned off) by `name` (`nil` = "You").
    case timer(seconds: Int, name: String?)
    /// "%@ added you" when this device joined a group; `by` is the adder's account ID, or a name once shown.
    case addedYou(by: String?)
    /// A change to a group's members, roles, name or photo. Names are account IDs when stored, display names once shown.
    case group(GroupSystemLine)

    private static func timerText(seconds: Int, name: String?) -> String {
        let who = name ?? "You"
        guard seconds > 0 else { return "\(who) turned off disappearing messages" }
        let days = seconds / 86_400
        return "\(who) set messages to disappear after \(days) \(days == 1 ? "day" : "days")"
    }

    private static func groupText(_ line: GroupSystemLine) -> String {
        switch line {
        case .added(let by?, let who): "\(by) added \(who)"
        case .added(nil, let who): "\(who) was added"
        case .removed(let by?, let who): "\(by) removed \(who)"
        case .removed(nil, let who): "\(who) was removed"
        case .left(let who): "\(who) left"
        case .youWereRemoved: "You were removed"
        case .madeAdmin(let who): "\(who) is now an admin"
        case .noLongerAdmin(let who): "\(who) is no longer an admin"
        case .nameChanged(let by?, let name): "\(by) changed the group name to “\(name)”"
        case .nameChanged(nil, let name): "The group name was changed to “\(name)”"
        case .photoChanged(let by?): "\(by) changed the group photo"
        case .photoChanged(nil): "The group photo was changed"
        case .youAdded(let who): "You added \(who)"
        case .youRemoved(let who): "You removed \(who)"
        case .youLeft: "You left"
        case .youChangedName(let name): "You changed the group name to “\(name)”"
        case .youChangedPhoto: "You changed the group photo"
        }
    }

    public var text: String {
        switch self {
        case .timer(let seconds, let name): Self.timerText(seconds: seconds, name: name)
        case .addedYou(let name?): "\(name) added you"
        case .addedYou(nil): "You were added"
        case .group(let line): Self.groupText(line)
        case .deviceAdded(let name?): "\(name) added a new device"
        case .deviceAdded(nil): "You added a new device"
        case .deviceRemoved(let name?): "\(name) removed a device"
        case .deviceRemoved(nil): "You removed a device"
        case .safetyNumberChanged: "Safety number changed"
        case .messagesPaused: "Messages paused. See chat info."
        }
    }
}

/// Download state of a photo, voice message or file.
public struct MediaState: Hashable, Codable, Sendable {
    public var attachmentID: String
    public var phase: Phase

    public enum Phase: Hashable, Codable, Sendable {
        case remote, downloading(Double), local(URL), failed
    }

    public init(attachmentID: String, phase: Phase) {
        self.attachmentID = attachmentID
        self.phase = phase
    }
}

public struct MessageHit: Hashable, Sendable {
    public var chatID: String
    public var messageID: String
    public var preview: String
    public var sentAt: Date

    public init(chatID: String, messageID: String, preview: String, sentAt: Date = .distantPast) {
        self.sentAt = sentAt
        self.chatID = chatID
        self.messageID = messageID
        self.preview = preview
    }
}

/// 12 groups of 5 digits, shown 3 per row in the Verify sheet (Design 20).
public struct SafetyNumber: Hashable, Sendable {
    public var groups: [String]
    public var isVerified: Bool

    public init(groups: [String], isVerified: Bool) {
        self.groups = groups
        self.isVerified = isVerified
    }
}

public enum DeliveryStatus: Hashable, Codable, Sendable {
    case sending, sent, delivered, read
    /// Gave up sending (the chat bubble shows "Not sent" and offers a retry).
    case failed
}

public enum SendFailure: Hashable, Codable, Sendable {
    /// The server refused the attachment for its size.
    case tooBig
}

/// A link preview as a message carries it: shown from the message only, never fetched by the reader.
public struct LinkPreviewCard: Hashable, Codable, Sendable {
    public var url: String
    public var title: String
    public var desc: String?
    /// A small JPEG.
    public var image: Data?

    public init(url: String, title: String, desc: String? = nil, image: Data? = nil) {
        self.url = url
        self.title = title
        self.desc = desc
        self.image = image
    }
}

public struct Message: Identifiable, Hashable, Codable, Sendable {
    public var id: String
    public var senderID: String
    public var sentAt: Date
    public var content: MessageContent
    public var status: DeliveryStatus
    public var replyToID: String?
    public var reactions: [String]
    public var editedAt: Date?
    public var media: MediaState?
    public var undecryptable: Bool
    /// How much of an outgoing attachment has been prepared and uploaded (0...1); `nil` when nothing is uploading.
    public var uploadProgress: Double?
    /// Why a failed send will not work again as it is (kept while the app runs; a restart shows plain "Not sent").
    public var sendFailure: SendFailure?
    /// The caption of a photo or file, as sent.
    public var caption: String?
    /// The preview of the first link of a text.
    public var linkPreview: LinkPreviewCard?
    /// When the message disappears (`sentAt + ttl`); `nil` when it never does.
    public var expiresAt: Date?
    /// A group message from an account this device has blocked: shown collapsed ("Message from a blocked contact").
    public var fromBlockedSender = false

    /// True while a timer applies to this message: the bubble shows the timer glyph.
    public var disappears: Bool { expiresAt != nil }

    public init(id: String, senderID: String, sentAt: Date, content: MessageContent, status: DeliveryStatus, replyToID: String?, reactions: [String],
                editedAt: Date? = nil, media: MediaState? = nil, undecryptable: Bool = false, uploadProgress: Double? = nil,
                sendFailure: SendFailure? = nil, expiresAt: Date? = nil, caption: String? = nil, linkPreview: LinkPreviewCard? = nil) {
        self.caption = caption
        self.linkPreview = linkPreview
        self.expiresAt = expiresAt
        self.uploadProgress = uploadProgress
        self.sendFailure = sendFailure
        self.id = id
        self.senderID = senderID
        self.sentAt = sentAt
        self.content = content
        self.status = status
        self.replyToID = replyToID
        self.reactions = reactions
        self.editedAt = editedAt
        self.media = media
        self.undecryptable = undecryptable
    }

    /// One-line summary for the chat list.
    public var previewText: String {
        switch content {
        case .text(let text): MessageFormat.plain(text)
        case .voice(let duration): "Voice message \(Self.clock(duration))"
        case .photo: "Photo"
        case .file(let name, _): MediaFileName.clean(name)
        case .call(.missedAudio): "Missed audio call"
        case .call(.missedVideo): "Missed video call"
        case .call(.audio(let duration)): "Audio call · \(Self.minutes(duration)) min"
        case .call(.video(let duration)): "Video call · \(Self.minutes(duration)) min"
        case .poll(let content): "Poll: \(content.poll.question)"
        case .deleted: "This message was deleted"
        case .unsupported: "Update [App] to see this message"
        case .system(let event): event.text
        }
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded())
        let rest = s % 60
        return "\(s / 60):\(rest < 10 ? "0" : "")\(rest)"
    }

    static func minutes(_ seconds: TimeInterval) -> Int {
        max(1, Int((seconds / 60).rounded()))
    }
}

public struct Chat: Identifiable, Hashable, Codable, Sendable {
    public var id: String
    /// The other person of a one-to-one chat (its ID); `nil` for a group chat.
    public var contactID: String?
    public var encryption: ChatEncryption
    public var folderIDs: Set<String>
    public var unreadCount: Int
    public var messages: [Message]
    public var isRequest: Bool
    /// The server and the conversation disagree about the chat's mode; sending is paused (Design 18).
    public var modeMismatch: Bool
    /// When the chat was pinned on this device; `nil` when it is not pinned. Local to the device.
    public var pinnedAt: Date?
    /// Local to the device: a muted chat notifies silently and its unread count is neutral.
    public var muted: Bool
    /// Local to the device: an archived chat is left out of the main list.
    public var archived: Bool
    /// The unsent text saved for this chat; `nil` when there is none.
    public var draft: String?
    /// A group's name; `nil` for a one-to-one chat (it is called by its contact).
    public var title: String?
    /// Whether I am still in this group. A chat I was removed from or left stays, read-only. Always `.member` for a one-to-one chat.
    public var myGroupState: GroupMyState

    public init(id: String, contactID: String?, encryption: ChatEncryption, folderIDs: Set<String>, unreadCount: Int, messages: [Message], isRequest: Bool,
                modeMismatch: Bool = false, pinnedAt: Date? = nil, muted: Bool = false, archived: Bool = false, draft: String? = nil,
                title: String? = nil, myGroupState: GroupMyState = .member) {
        self.myGroupState = myGroupState
        self.title = title
        self.id = id
        self.contactID = contactID
        self.encryption = encryption
        self.folderIDs = folderIDs
        self.unreadCount = unreadCount
        self.messages = messages
        self.isRequest = isRequest
        self.modeMismatch = modeMismatch
        self.pinnedAt = pinnedAt
        self.muted = muted
        self.archived = archived
        self.draft = draft
    }

    public var lastMessage: Message? { messages.last }
}
