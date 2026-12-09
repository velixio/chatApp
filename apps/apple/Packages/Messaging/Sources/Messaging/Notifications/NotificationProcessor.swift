import AppCore
import Foundation
import LocalStore
import SecureMessagingCore

/// What the notification extension shows for one push.
public enum NotificationOutcome: Equatable, Sendable {
    /// `messageID` is the stored message, so a later sweep can remove this notification; `nil` for a reaction or a device notice.
    case show(title: String, body: String, threadID: String, messageID: String? = nil)
    /// Only honored when `NSE_FILTERING` is on; otherwise the extension shows `fallback`.
    case drop
    /// The generic "Yapp" / "New message".
    case fallback
    /// Plan 8's CALL branch decides what to show.
    case incomingCall(CallSignalPayload, from: Contact)
}

/// The result of applying one processed MLS message. Lane A's `IncomingHandler` produces these
/// (its `AppliedResult`); this is the narrowest shape the notification processor needs.
public enum AppliedIncoming: Sendable, Equatable {
    case stored(MessageRecord)
    case callSignal(CallSignalPayload, sender: String)
    case ownDeviceAdded(deviceIDs: [String])
    case ignored
}

/// `IncomingHandler` conforms (below). `memberKeys` is the group's members after a commit, read under the
/// process lock before the transaction.
public protocol IncomingApplying: Sendable {
    func applyIncoming(_ incoming: Incoming, raw: RawInboxRecord, db: Repository, memberKeys: [MemberKey]?) throws -> AppliedIncoming
}

extension IncomingHandler: IncomingApplying {
    public func applyIncoming(
        _ incoming: Incoming, raw: RawInboxRecord, db: Repository, memberKeys: [MemberKey]?
    ) throws -> AppliedIncoming {
        let result: AppliedResult = try apply(incoming, raw: raw, db: db, memberKeys: memberKeys)
        switch result {
        case .stored(let message): return .stored(message)
        case .callSignal(let payload, let sender): return .callSignal(payload, sender: sender)
        case .ownDeviceAdded(let ids): return .ownDeviceAdded(deviceIDs: ids)
        case .joined, .commit, .removedMe, .ignored: return .ignored
        }
    }
}

/// `InboxProcessor` conforms (below).
public protocol InboxSyncing: Sendable {
    func syncOnce(maxItems: Int) async throws -> Int
    /// Report-only: tells the server which stored messages this device holds. Processes, stores, acks and sends nothing.
    func reportStored() async
}

extension InboxSyncing {
    public func reportStored() async {}
}

/// Every user-visible string the processor produces. The extension builds this from its String
/// Catalog; the defaults are the English text.
public struct NotificationStrings: Sendable, Equatable {
    public var requestTitle: String
    public var requestBody: String
    public var reactedFormat: String        // "Reacted %@"
    public var newDeviceTitle: String
    public var newDeviceBodyFormat: String  // "%@ can now read ..."
    public var unknownDevice: String
    public var unknownCaller: String
    public var photo: String
    public var voiceMessage: String
    public var file: String
    public var unsupported: String
    public var fallbackTitle: String        // the generic notice when nothing could be decrypted
    public var fallbackBody: String
    public var groupBodyFormat: String      // "%1$@: %2$@": the sender's name, then the text
    public var unknownMember: String        // a group member with no known name

    public init(brand: String = "Yapp") {
        requestTitle = "Message request"
        requestBody = "Open \(brand) to see it"
        reactedFormat = "Reacted %@"
        newDeviceTitle = "New device added"
        newDeviceBodyFormat = "%@ can now read your new messages. If this wasn't you, remove it in Settings > Linked devices."
        unknownDevice = "A new device"
        unknownCaller = "Unknown"
        photo = "Photo"
        voiceMessage = "Voice message"
        file = "File"
        unsupported = "Update \(brand) to see this message"
        fallbackTitle = brand
        fallbackBody = "New message"
        groupBodyFormat = "%1$@: %2$@"
        unknownMember = "Someone"
    }
}

/// Turns one push into an outcome: stores the message so the app never processes it again.
/// Never logs payloads, message text or names.
public struct NotificationProcessor: Sendable {
    /// The thread ID for the "New device added" notice.
    public static let devicesThreadID = "devices"
    static let lockTimeout: Duration = .seconds(2)
    /// `receipt.pending.<messageID>` = chat ID: a message the extension stored whose delivered receipt the app sends.
    public static let receiptPendingPrefix = "receipt.pending."
    static let previewLimit = 140

    private let deps: MessagingDeps
    private let handler: any IncomingApplying
    private let inbox: any InboxSyncing
    private let conversations: ConversationManaging
    private let strings: NotificationStrings

    public init(
        deps: MessagingDeps, handler: any IncomingApplying, inbox: any InboxSyncing,
        conversations: ConversationManaging, strings: NotificationStrings = NotificationStrings()
    ) {
        self.deps = deps
        self.handler = handler
        self.inbox = inbox
        self.conversations = conversations
        self.strings = strings
    }

    public func process(pushData: Data, deadline: Date) async -> NotificationOutcome {
        guard deps.now() < deadline else {
            AppEvent.log(.push, "extension_timeout", .fail, .reason("before_start"))
            return .fallback
        }
        do {
            let outcome = try await run(pushData: pushData)
            AppEvent.log(.push, "extension_decrypt", .ok)
            // Past the deadline the state is stored, but the extension has no time to show more.
            return deps.now() < deadline ? outcome : .fallback
        } catch {
            AppEvent.log(.push, "extension_decrypt", .fail, .err(error))
            return .fallback
        }
    }

    private struct LeaveForApp: Error {}

    /// The push body is only the padded inbox payload: it has no `kind` and no conversation ID
    /// (server `fanout.go` passes `item.Payload` as `PushPayload`). The server's `kind` is known
    /// only for inbox items already fetched into `inbox_raw` (same payload bytes), so look it up
    /// there and trust it. Only when the item has not been fetched yet (the usual first push)
    /// fall back to sniffing the bytes: MLSMessage framing (version 1, wire format 3), or the
    /// fake engine's `{"fake":"welcome"}`.
    private func isWelcome(_ payload: Data) throws -> Bool {
        if let known = try deps.repo.rawItems(limit: 500).first(where: { $0.payload == payload }) {
            return known.kind == "welcome"
        }
        return Self.sniffsAsWelcome(payload)
    }

    /// A payload already fetched into the raw inbox names its conversation and sender (the server's word): in a group the sender
    /// must be in the stored list. A payload not fetched yet is placed by the group ID in its framing: a group chat's is left to the app.
    private func mustLeaveToApp(_ payload: Data) throws -> Bool {
        if let known = try deps.repo.rawItems(limit: 500).first(where: { $0.payload == payload }) {
            guard known.kind == "message", let conversation = try deps.repo.conversation(serverID: known.conversationID),
                  ChatID.isGroup(conversation.chatID) else { return false }
            return try !deps.repo.groupMembers(chatID: conversation.chatID).contains { $0.accountID == known.senderAccount }
        }
        // Not fetched yet: read the MLS group ID from the framing, before anything is decrypted.
        guard let raw = Self.groupID(in: payload), let conversation = try deps.repo.conversation(groupID: raw) else { return false }
        return ChatID.isGroup(conversation.chatID)
    }

    /// The group ID of an MLS PrivateMessage without decrypting it: version 1 (`00 01`), wire format private_message
    /// (`00 02`), then the group ID with a varint length (RFC 9420 section 2.1.2). Also the fake engine's JSON `group`
    /// (hex). Hostile input: every length is bounds-checked, anything else gives nil.
    static func groupID(in payload: Data) -> Data? {
        let b = [UInt8](payload.prefix(4096))
        if b.count >= 5, b[0] == 0, b[1] == 1, b[2] == 0, b[3] == 2 {
            let first = b[4], kind = first >> 6
            guard kind < 3 else { return nil }
            let width = 1 << Int(kind)
            guard b.count >= 4 + width else { return nil }
            var length = Int(first & 0x3f)
            for i in 1..<width { length = length << 8 | Int(b[4 + i]) }
            let start = 4 + width
            guard length > 0, start + length <= b.count else { return nil }
            return Data(b[start..<start + length])
        }
        guard let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              object["fake"] as? String == "app", let hex = object["group"] as? String, hex.count % 2 == 0, !hex.isEmpty else { return nil }
        var out = Data(), index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        return out
    }

    /// The group ID, the epoch a message was made in, and whether it is a commit, read from its MLS framing without
    /// decrypting (`MLSFraming`: PublicMessage and PrivateMessage). Also the fake engine's JSON (`group` hex; a commit's
    /// `epoch` is the one it leads to, so one less). `nil` when it cannot be read.
    static func framing(in payload: Data) -> (group: Data, epoch: UInt64, isCommit: Bool)? {
        if let framing = MLSFraming.read(payload) { return (framing.group, framing.epoch, framing.isCommit) }
        guard let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let kind = object["fake"] as? String, kind == "app" || kind == "commit",
              let hex = object["group"] as? String, hex.count % 2 == 0, !hex.isEmpty,
              let wireEpoch = (object["epoch"] as? NSNumber)?.uint64Value else { return nil }
        let epoch = kind == "commit" ? (wireEpoch >= 1 ? wireEpoch - 1 : nil) : wireEpoch
        var out = Data(), index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        guard let epoch else { return nil }
        return (out, epoch, kind == "commit")
    }

    static func sniffsAsWelcome(_ payload: Data) -> Bool {
        let b = [UInt8](payload.prefix(4))
        if b == [0, 1, 0, 3] { return true }
        guard let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { return false }
        return object["fake"] as? String == "welcome"
    }

    // MARK: - Steps

    private func run(pushData: Data) async throws -> NotificationOutcome {
        let payload = try Padding.unpad(pushData)
        if payload.isEmpty { return try await syncAndShowNewest() }

        // A Welcome needs the inbox item's server conversation ID to register the conversation,
        // and the push does not carry it. Leave it for the full sync (never mark it processed here).
        if try isWelcome(payload) { return try await syncAndShowNewest() }

        // Group messages are never decrypted here unless the stored member list holds the sender the server reported: decrypting
        // and then dropping would lose the message. The app's own sync looks at the server's list.
        if try mustLeaveToApp(payload) { return try await syncAndShowNewest() }

        let hash = PortableSHA256.hash(payload)
        if try deps.repo.isProcessed(hash: hash) { return .drop }

        let repo = deps.repo
        let applied: (Incoming, AppliedIncoming)? = try await deps.lock.withAsyncLock(timeout: Self.lockTimeout) {
            // Re-check under the lock: the app may have processed it while we waited.
            if try deps.repo.isProcessed(hash: hash) { return nil }
            // A message from a device of my own account that my cached device list does not hold is the app's to handle: the
            // app reads the list from the server first, and this process never does. The sender is only known after decrypting,
            // so the message is staged and discarded here, which persists nothing and leaves its key unused; only then is it
            // processed for real. (Staging, not `process`, so leaving it loses nothing.)
            if let framing = Self.framing(in: payload), !framing.isCommit,
               let staged = try? await deps.mls.stageProcess(GroupID(raw: framing.group), payload) {
                defer { deps.mls.discard(staged) }
                if case .application(_, let sender, _, _) = staged.incoming, let parsed = MLSIdentity.parse(sender),
                   parsed.account == deps.me.accountID, parsed.device != deps.me.deviceID,
                   !OwnDevices.isListed(parsed.device, repo: deps.repo) {
                    throw LeaveForApp()
                }
            }
            let incoming = try await deps.mls.process(payload)
            // No local conversation row: the app has not joined this group yet. Do not consume it.
            if case .application(let group, _, _, _) = incoming,
               try deps.repo.conversation(groupID: group.raw) == nil {
                throw LeaveForApp()
            }
            let raw = try rawRecord(for: incoming, payload: payload)
            // The group's members after a commit, read before the transaction. The MLS state has advanced, so the
            // payload must not be processed again: a failure flags the conversation instead.
            var keys: [MemberKey]?, unreadable = false
            if case .commit(let group, _, false) = incoming {
                do { keys = try await Membership(deps: deps).keys(of: group) } catch { unreadable = true }
            }
            // The rows and the processed mark are written together or not at all.
            let result = try repo.transaction { () throws -> AppliedIncoming in
                if unreadable { try Membership.markUnreadable(conversationID: raw.conversationID, db: repo) }
                let result = try handler.applyIncoming(incoming, raw: raw, db: repo, memberKeys: keys)
                try repo.markProcessed(hash: hash)
                // The app sends the delivered receipt on its next sync (the extension never sends).
                if case .stored(let message) = result, message.senderAccount != deps.me.accountID, !message.undecryptable {
                    try repo.set(Self.receiptPendingPrefix + message.id, Data(message.chatID.utf8))
                }
                return result
            }
            return (incoming, result) as (Incoming, AppliedIncoming)?
        }
        guard let (incoming, result) = applied else { return .drop }
        // The push carries no conversation or seq: a report-only read of the inbox names the stored message to the server.
        // It never decrypts, stores, acks or sends (the extension sends no MLS message).
        if case .stored(let message) = result, message.senderAccount != deps.me.accountID, !message.undecryptable {
            await inbox.reportStored()
        }
        return try decide(incoming: incoming, result: result)
    }

    private func syncAndShowNewest() async throws -> NotificationOutcome {
        let started = deps.now()
        _ = try await inbox.syncOnce(maxItems: 20)
        var newest: MessageRecord?
        for chat in try deps.repo.chats() {
            let recent = try deps.repo.messages(chatID: chat.id, before: nil, limit: 5).filter {
                $0.senderAccount != "system" && $0.senderAccount != deps.me.accountID && !$0.deleted
            }
            guard let last = recent.max(by: { $0.sentAt < $1.sentAt }) else { continue }
            if last.receivedAt >= started, newest == nil || last.receivedAt > newest!.receivedAt { newest = last }
        }
        guard let newest else { return .fallback }
        return try outcome(forStored: newest)
    }

    private func rawRecord(for incoming: Incoming, payload: Data) throws -> RawInboxRecord {
        let kind: String, group: GroupID, epoch: UInt64, sender: String
        switch incoming {
        case .application(let g, let s, _, let e): kind = "message"; group = g; epoch = e; sender = s
        case .commit(let g, let e, _): kind = "commit"; group = g; epoch = e; sender = ""
        case .joined(let g, let e): kind = "welcome"; group = g; epoch = e; sender = ""
        }
        // An invalid sender identity gives empty IDs here; `IncomingHandler` drops such a message.
        let parsed = MLSIdentity.parse(sender)
        return RawInboxRecord(
            cursor: 0, kind: kind, conversationID: try deps.repo.conversation(groupID: group.raw)?.serverID ?? "",
            seq: nil, epoch: Int64(epoch), senderAccount: parsed?.account ?? "", senderDevice: parsed?.device ?? "",
            payload: payload, sentAt: deps.now())
    }

    // MARK: - Decision

    private func decide(incoming: Incoming, result: AppliedIncoming) throws -> NotificationOutcome {
        switch result {
        case .stored(let message):
            return try outcome(forStored: message)
        case .callSignal(let payload, let sender):
            guard let account = MLSIdentity.account(of: sender) else { return .drop }
            let contact = try deps.repo.contact(id: account).map {
                // The same display rule as every other screen (profile name once a contact, else the cleaned lookup name).
                let name = ContactNames.display($0, repo: deps.repo)
                return Contact(id: $0.accountID, displayName: name.isEmpty ? strings.unknownCaller : name, username: $0.username)
            } ?? Contact(id: account, displayName: strings.unknownCaller, username: "")
            return .incomingCall(payload, from: contact)
        case .ownDeviceAdded(let ids):
            return try ownDeviceOutcome(ids)
        case .ignored:
            guard case .application(let group, let sender, let plaintext, _) = incoming,
                  case .react(let target, let emoji) = ContentEnvelope.decode(plaintext).body, !emoji.isEmpty,
                  let account = MLSIdentity.account(of: sender)
            else { return .drop }
            guard account != deps.me.accountID else { return .drop }
            // Only a reaction that was applied (a dropped one, say from a third account in a 1:1 chat, shows nothing).
            guard try deps.repo.reactions(messageID: target).contains(where: { $0.accountID == account && $0.emoji == emoji })
            else { return .drop }
            let chatID = try deps.repo.conversation(groupID: group.raw)?.chatID ?? account
            guard try shouldNotify(chatID: chatID, sender: account) else { return .drop }
            if ChatID.isGroup(chatID) {
                return try groupOutcome(chatID: chatID, sender: account, body: String(format: strings.reactedFormat, emoji))
            }
            let name = try deps.repo.contact(id: account).flatMap { $0.isContact ? ContactNames.display($0, repo: deps.repo) : nil }
            guard let name else { return requestOutcome(chatID: chatID) }
            return .show(title: name, body: String(format: strings.reactedFormat, emoji), threadID: chatID)
        }
    }

    private func outcome(forStored message: MessageRecord) throws -> NotificationOutcome {
        guard message.senderAccount != deps.me.accountID, message.senderAccount != "system", !message.deleted
        else { return .drop }
        guard try shouldNotify(chatID: message.chatID, sender: message.senderAccount) else { return .drop }
        if ChatID.isGroup(message.chatID) {
            return try groupOutcome(chatID: message.chatID, sender: message.senderAccount, body: preview(message), messageID: message.id)
        }
        guard let contact = try deps.repo.contact(id: message.senderAccount), contact.isContact else {
            return requestOutcome(chatID: message.chatID, messageID: message.id)
        }
        return .show(title: ContactNames.display(contact, repo: deps.repo), body: preview(message), threadID: message.chatID, messageID: message.id)
    }

    /// A group's notification: the group's name as the title, "Name: text" as the body. A member who is not a contact is
    /// still a member (never a message request); a name this device does not know is "Someone".
    private func groupOutcome(chatID: String, sender: String, body: String, messageID: String? = nil) throws -> NotificationOutcome {
        let title = ((try deps.repo.chat(id: chatID))?.title).map { DisplayNameRule.forDisplay($0, fallback: "") } ?? ""
        let name = try ContactNames.groupMember(account: sender, repo: deps.repo, unknown: strings.unknownMember)
        return .show(
            title: title.isEmpty ? strings.fallbackTitle : title, body: String(format: strings.groupBodyFormat, name, body),
            threadID: chatID, messageID: messageID)
    }

    private func requestOutcome(chatID: String, messageID: String? = nil) -> NotificationOutcome {
        .show(title: strings.requestTitle, body: strings.requestBody, threadID: chatID, messageID: messageID)
    }

    /// False for a blocked sender. A muted chat still notifies; whoever shows the notification makes it silent.
    private func shouldNotify(chatID: String, sender: String) throws -> Bool {
        if try deps.repo.isBlocked(sender) { return false }
        return true
    }

    private func ownDeviceOutcome(_ ids: [String]) throws -> NotificationOutcome {
        var fresh: [String] = []
        for id in ids where try deps.repo.get("notified.device.\(id)") == nil {
            try deps.repo.set("notified.device.\(id)", Data([1]))
            fresh.append(id)
        }
        guard !fresh.isEmpty else { return .drop }
        return .show(
            title: strings.newDeviceTitle, body: String(format: strings.newDeviceBodyFormat, strings.unknownDevice),
            threadID: Self.devicesThreadID)
    }

    private func preview(_ message: MessageRecord) -> String {
        switch ContentEnvelope.decode(message.envelope).body {
        case .text(let text, _): return String(MessageFormat.plain(text).prefix(Self.previewLimit))
        case .photo: return strings.photo
        case .voice: return strings.voiceMessage
        case .file(_, let name, _, _): return name.isEmpty ? strings.file : String(name.prefix(Self.previewLimit))
        default: return strings.unsupported
        }
    }
}
