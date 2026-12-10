import AppCore
import Foundation
import LocalStore
import SecureMessagingCore
import ServerKit

/// What `IncomingHandler.apply` did with one processed item.
public enum AppliedResult: Sendable, Equatable {
    /// A new message row (also a message shown as "Update Yapp to see this message").
    case stored(MessageRecord)
    /// A call signal. It is never stored; `sender` is the MLS sender `"<accountID>/<deviceID>"`.
    case callSignal(CallSignalPayload, sender: String)
    /// A Welcome. The inbox processor stores the conversation itself (`ConversationManager.joined`).
    case joined(group: GroupID, epoch: UInt64)
    /// A commit by another device was applied to the conversation.
    case commit(conversationID: String, newEpoch: UInt64)
    /// A commit (or a re-sent Welcome) added devices of my own account. The device lines and the safety number
    /// are already written; the caller shows the "New device added" notice once per device ID, after the
    /// process lock is released.
    case ownDeviceAdded(deviceIDs: [String])
    /// A commit removed this device; the conversation is now inactive.
    case removedMe(conversationID: String)
    /// Applied without a new message (edit, delete, reaction, receipt, mode) or dropped.
    case ignored
}

/// Applies one processed MLS result to the database. Shared by the inbox processor (app) and the
/// notification processor (NSE, D2). Everything is synchronous and database-only, so the caller can run
/// it in the same transaction as `markProcessed` and `deleteRaw`. It never logs message content.
public struct IncomingHandler: Sendable {
    public let me: (accountID: String, deviceID: String)
    let now: @Sendable () -> Date
    let log: @Sendable (String) -> Void
    private let membership: Membership
    /// Where downloaded media lives; a delete for everyone removes the message's files from it. `nil`: files are left.
    let mediaDirectory: URL?

    public init(
        me: (accountID: String, deviceID: String), now: @escaping @Sendable () -> Date,
        log: @escaping @Sendable (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) },
        mediaDirectory: URL? = nil
    ) {
        self.mediaDirectory = mediaDirectory
        self.me = me
        self.now = now
        self.log = log
        self.membership = Membership(me: me, now: now)
    }

    // MARK: Echoed own commits (Design 17)

    /// An accepted commit of this device comes back as an inbox item. When the stored epoch is already
    /// past it, there is nothing left to merge and the item is skipped. Otherwise (a crash between the
    /// server's 200 and `commitAccepted`) it goes to `mls.process`, which merges the pending commit.
    public func isEchoedOwnCommit(_ raw: RawInboxRecord, db: Repository) throws -> Bool {
        guard raw.kind == "commit", raw.senderAccount == me.accountID, raw.senderDevice == me.deviceID else { return false }
        // The group and epoch come from the commit's own MLS framing, never from the server's fields: a server that labels
        // someone else's commit as my echo must not make this device skip it.
        if let framing = NotificationProcessor.framing(in: raw.payload) {
            guard framing.isCommit, let conversation = try db.conversation(groupID: framing.group) else { return false }
            return conversation.epoch >= Int64(clamping: framing.epoch) + 1
        }
        // Framing this build cannot read (a format it does not know): the server's label, exactly as before the framing check.
        guard let conversation = try db.conversation(serverID: raw.conversationID) else { return false }
        return conversation.epoch >= raw.epoch + 1
    }

    // MARK: Apply

    /// - Parameter memberKeys: the group's members after a `.commit` or `.joined` (`Membership.keys(of:)`, read
    ///   under the process lock before the transaction). `nil` skips the device lines and the safety number;
    ///   the next update catches up, because it compares the whole stored state.
    ///   - knownGroupAccounts: the accounts the server's own list named (fetched before the lock) for a group message
    ///   whose sender the stored list does not hold. Empty when there was no need to look.
    public func apply(
        _ incoming: Incoming, raw: RawInboxRecord, db: Repository, memberKeys: [MemberKey]? = nil,
        knownGroupAccounts: Set<String> = [], ownDeviceListUnreadable: Bool = false
    ) throws -> AppliedResult {
        switch incoming {
        case .joined(let group, let epoch):
            // The conversation row is written with the Welcome; it is found by group, whatever the server called it.
            let conversation = try boundConversation(group, raw: raw, db: db)
            if conversation == nil, try db.conversation(serverID: raw.conversationID) != nil { return try parkMislabelled(raw, db: db) }
            if let own = try updateMembership(memberKeys, conversation: conversation, raw: raw, db: db) { return own }
            return .joined(group: group, epoch: epoch)
        case .commit(let group, let newEpoch, let removedMe):
            // The MLS state of this group has already moved on, so the commit goes to the conversation of that group.
            guard var conversation = try boundConversation(group, raw: raw, db: db) else {
                return try db.conversation(serverID: raw.conversationID) == nil ? .ignored : try parkMislabelled(raw, db: db)
            }
            if removedMe, ChatID.isGroup(conversation.chatID) {
                // A group: the chat stays read-only and the conversation row goes (a later Welcome is a fresh join).
                try GroupLines.iAmOut(chatID: conversation.chatID, state: "removed", at: now(), db: db)
                return .removedMe(conversationID: conversation.serverID)
            }
            if removedMe {
                conversation.active = false
                try db.upsertConversation(conversation)
                return .removedMe(conversationID: conversation.serverID)
            }
            try db.setEpoch(serverID: conversation.serverID, Int64(newEpoch))
            // The echo of my own add commit for a conversation I created: it is settled, so it becomes usable
            // (before the members, so the safety number follows it as the preferred conversation).
            if try PendingCreate.isPending(serverID: conversation.serverID, db: db) {
                conversation.epoch = Int64(newEpoch)
                conversation.active = true
                try db.upsertConversation(conversation)
                try PendingCreate.clear(serverID: conversation.serverID, db: db)
            }
            if let own = try updateMembership(memberKeys, conversation: conversation, raw: raw, db: db) { return own }
            return .commit(conversationID: conversation.serverID, newEpoch: newEpoch)
        case .application(let group, let sender, let plaintext, _):
            guard let conversation = try boundConversation(group, raw: raw, db: db) else {
                return try db.conversation(serverID: raw.conversationID) == nil ? .ignored : try parkMislabelled(raw, db: db)
            }
            return try applyApplication(
                sender: sender, plaintext: plaintext, raw: raw, conversation: conversation, db: db, knownGroupAccounts: knownGroupAccounts,
                ownDeviceListUnreadable: ownDeviceListUnreadable)
        }
    }

    /// The conversation of the MLS group an item was processed in, never the one the server named: the group's state has
    /// already moved on, so that is the conversation the item belongs to. A different label is only logged (IDs, no content).
    /// `nil` when no conversation has this group.
    func boundConversation(_ group: GroupID, raw: RawInboxRecord, db: Repository) throws -> ConversationRecord? {
        guard let conversation = try db.conversation(groupID: group.raw) else { return nil }
        if conversation.serverID != raw.conversationID {
            log("label_mismatch labelled=\(raw.conversationID) actual=\(conversation.serverID) kind=\(raw.kind) cursor=\(raw.cursor)")
        }
        return conversation
    }

    /// The server's label names a conversation of another group and no conversation has this item's group. Nothing is
    /// changed. The item is kept parked (not shown, never retried) rather than only deleted, so it can still be looked at.
    private func parkMislabelled(_ raw: RawInboxRecord, db: Repository) throws -> AppliedResult {
        try park(raw, reason: "group_mismatch", db: db)
        return .ignored
    }

    /// In a group, a message counts only while this device is still in the group and its MLS sender's account is in the
    /// stored member list, or in the server's list fetched for this very item. Anything else is dropped whole.
    static func groupAccepts(account: String, chatID: String, known: Set<String>, db: Repository) throws -> Bool {
        guard let chat = try db.chat(id: chatID), chat.kind == "group", chat.myState == "member" else { return false }
        if known.contains(account) { return true }
        return try db.groupMembers(chatID: chatID).contains { $0.accountID == account }
    }

    static let pendingNoticePrefix = "notice.pending."
    static func pendingNoticeKey(_ deviceID: String) -> String { pendingNoticePrefix + deviceID }

    /// Device lines and the safety number for the conversation of `raw` (Design 19, 20), after its epoch is stored.
    private func updateMembership(
        _ keys: [MemberKey]?, conversation: ConversationRecord?, raw: RawInboxRecord, db: Repository
    ) throws -> AppliedResult? {
        guard let keys, let conversation else { return nil }
        // Members whose identity is not `"<account>/<device>"` are skipped by `Membership.apply` (no account, no line, no rights;
        // they still change the safety number and are removed by the clean-up). Logged by count only.
        let invalid = keys.filter { !MLSIdentity.isValid($0.identity) }.count
        if invalid > 0 { log("invalid_member_identity count=\(invalid) conversation=\(conversation.serverID) cursor=\(raw.cursor)") }
        let change = try membership.apply(keys: keys, conversation: conversation, db: db)
        // Written in the caller's transaction, with the new members and the deleted raw item: the notice
        // survives a kill before it is shown. `InboxProcessor` clears the marker after posting it.
        for id in change.ownDevicesAdded { try db.set(Self.pendingNoticeKey(id), Data([1])) }
        return change.ownDevicesAdded.isEmpty ? nil : .ownDeviceAdded(deviceIDs: change.ownDevicesAdded)
    }

    /// An MLS failure: one placeholder row (`undecryptable = 1`, ID `undecryptable-<cursor>`) in the chat the
    /// server named. Returns `false` when that conversation is not known; the caller then `park`s the item.
    @discardableResult
    public func storePlaceholder(for raw: RawInboxRecord, db: Repository) throws -> Bool {
        guard let conversation = try db.conversation(serverID: raw.conversationID) else { return false }
        try insertPlaceholder(
            id: "undecryptable-\(raw.cursor)", kind: "undecryptable", chatID: conversation.chatID,
            conversationID: conversation.serverID, raw: raw, db: db)
        return true
    }

    /// A Welcome whose chat could not be set up (a permanent failure): one placeholder row (`joinFailed`, ID
    /// `join-failed-<cursor>`, `undecryptable = 1`) in the chat of the account the server names as the sender,
    /// created as a request when it is not a contact. Nothing for a Welcome the server says I sent. The item
    /// itself is `park`ed by the caller. Not used for a group Welcome (the caller only parks it), nor for a refused
    /// lookup of the conversation (parked with nothing shown).
    public func storeJoinFailed(for raw: RawInboxRecord, db: Repository) throws {
        let chatID = raw.senderAccount
        guard chatID != me.accountID, !chatID.isEmpty else { return }
        if try db.chat(id: chatID) == nil {
            let isContact = try db.contact(id: chatID)?.isContact ?? false
            try db.upsertChat(ChatRecord(id: chatID, isRequest: !isContact, unread: 0, muted: false, lastActivity: now()))
        }
        try insertPlaceholder(id: "join-failed-\(raw.cursor)", kind: "joinFailed", chatID: chatID, conversationID: nil, raw: raw, db: db)
    }

    /// Keeps an item that cannot be applied (`ParkedItem`) and logs its IDs, never its content.
    public func park(_ raw: RawInboxRecord, reason: String, db: Repository) throws {
        try ParkedItem.save(raw, reason: reason, db: db)
        log("\(raw.kind == "welcome" ? "join_parked" : "item_parked") reason=\(reason) conversation=\(raw.conversationID) cursor=\(raw.cursor)")
    }

    private func insertPlaceholder(
        id: String, kind: String, chatID: String, conversationID: String?, raw: RawInboxRecord, db: Repository
    ) throws {
        let envelope = ContentEnvelope(id: id, at: Self.ms(raw.sentAt), body: .unsupported(kind: kind))
        let record = MessageRecord(
            id: id, chatID: chatID, conversationID: conversationID, senderAccount: raw.senderAccount,
            senderDevice: raw.senderDevice, sentAt: raw.sentAt, receivedAt: now(), envelope: envelope.encoded(),
            status: "delivered", replyTo: nil, editedAt: nil, deleted: false, undecryptable: true, folded: "")
        if try db.insertMessage(record) { try bumpChat(record, db: db) }
    }

    // MARK: Application messages

    private func applyApplication(
        sender: String, plaintext: Data, raw: RawInboxRecord, conversation: ConversationRecord, db: Repository,
        knownGroupAccounts: Set<String> = [], ownDeviceListUnreadable: Bool = false
    ) throws -> AppliedResult {
        // The account and device come from the MLS sender alone (never from the server's item); an identity that is not
        // `"<account>/<device>"` is dropped with no side effect.
        guard let (account, device) = MLSIdentity.parse(sender) else { return .ignored }
        let envelope = ContentEnvelope.decode(plaintext)
        let chatID = conversation.chatID
        if ChatID.isGroup(chatID), try !Self.groupAccepts(account: account, chatID: chatID, known: knownGroupAccounts, db: db) {
            return .ignored
        }
        // A one-to-one chat takes messages only from its peer (the chat ID is the peer's account) or from my own account.
        if !ChatID.isGroup(chatID), account != chatID, account != me.accountID { return .ignored }
        // A leaf of my own account counts as one of my devices only when its device ID is on the device list this app has
        // read from the server (`OwnDevices`). One the server's list does not hold is not mine (a peer can add
        // `<me>/<anything>`): everything from it is dropped, content included. Only when the list could not be read after the
        // retries (`ownDeviceListUnreadable`) is it kept as content (MLS has consumed the message, and it may be my new
        // device), still with nothing that acts on my data: no edit, delete, profile, receipt, reaction, vote, timer, group
        // info, mode or call.
        if account == me.accountID, device != me.deviceID, !OwnDevices.isListed(device, repo: db) {
            guard ownDeviceListUnreadable else {
                log("own_device_not_listed conversation=\(conversation.serverID) cursor=\(raw.cursor)")
                return .ignored
            }
            switch envelope.body {
            case .text, .photo, .voice, .file, .poll, .unsupported: break
            default:
                log("own_device_unverified conversation=\(conversation.serverID) cursor=\(raw.cursor)")
                return .ignored
            }
        }
        // From the send time, but a sender's `at` in the future never extends the life.
        let expiresAt = Expiry.expiresAt(atMs: min(envelope.at, Self.ms(now())), ttlSeconds: envelope.ttl)
            .map { Date(timeIntervalSince1970: Double($0) / 1000) }

        func store(_ status: String? = nil, replyTo: String? = nil, folded: String = "", id: String? = nil,
                   content: Data? = nil) throws -> AppliedResult {
            // A message whose time has already come (this device was offline) is never shown, counted or notified.
            if Expiry.isExpired(expiresAt.map(Self.ms), nowMs: Self.ms(now())) { return .ignored }
            let ownDevice = account == me.accountID
            let record = MessageRecord(
                id: id ?? (envelope.id.isEmpty ? "unsupported-\(raw.cursor)" : envelope.id), chatID: chatID,
                conversationID: conversation.serverID, senderAccount: account, senderDevice: device,
                sentAt: Date(timeIntervalSince1970: Double(envelope.at) / 1000), receivedAt: now(), envelope: content ?? plaintext,
                status: status ?? (ownDevice ? "sent" : "delivered"), replyTo: replyTo, editedAt: nil, deleted: false,
                undecryptable: false, folded: folded, expiresAt: expiresAt, caption: envelope.caption,
                linkPreview: envelope.preview?.json)
            guard try db.insertMessage(record) else { return .ignored }
            try bumpChat(record, db: db)
            return .stored(record)
        }

        func media(_ att: Att, kind: String, reply: String?, folded: String = "") throws -> AppliedResult {
            // Dropped before any attachment row exists, so nothing is ever downloaded for it.
            if Expiry.isExpired(expiresAt.map(Self.ms), nowMs: Self.ms(now())) { return .ignored }
            // The ID becomes part of a file path when it is downloaded: a message with an unusable one is kept as
            // a message this app cannot show, and no attachment row is made.
            // The same goes for an ID that already belongs to another message: the sender chooses it, and the new message
            // must not take over that row (or its file).
            let messageID = envelope.id.isEmpty ? "unsupported-\(raw.cursor)" : envelope.id
            if try !AttachmentID.isValid(att.id) || db.attachment(id: att.id).map({ $0.messageID != messageID }) == true {
                return try store(content: ContentEnvelope(id: envelope.id, at: envelope.at, body: .unsupported(kind: "attachment")).encoded())
            }
            let result = try store(replyTo: reply, folded: folded)
            if case .stored(let record) = result {
                try db.insertAttachmentIfAbsent(AttachmentRecord(
                    id: att.id, messageID: record.id, kind: kind, key: att.key, digest: att.dg, size: att.sz,
                    cipherSize: att.csz, state: "remote", downloaded: 0, localPath: nil))
            }
            return result
        }

        switch envelope.body {
        case .text(let text, let reply):
            return try store(replyTo: reply, folded: fold(text))
        case .photo(let att, _, _, _, let reply):
            return try media(att, kind: "photo", reply: reply, folded: fold(envelope.caption ?? ""))
        case .voice(let att, _, let reply):
            return try media(att, kind: "voice", reply: reply)
        case .file(let att, let name, _, let reply):
            return try media(att, kind: "file", reply: reply, folded: fold([name, envelope.caption].compactMap { $0 }.joined(separator: " ")))
        case .unsupported(let kind):
            // A signal, a profile or a timer with a bad field: not a message this app cannot show, so no row.
            if Self.silentKinds.contains(kind) { return .ignored }
            return try store()
        case .edit(let target, let text):
            guard let message = try db.message(id: target), message.chatID == chatID, !message.deleted,
                  let result = ContentEnvelope.decode(message.envelope).edited(text: text, fold: fold) else { return .ignored }
            // The sender check is in the SQL, so an edit by anyone else changes nothing.
            try db.applyEdit(
                id: target, sender: account, envelope: result.envelope.encoded(), folded: result.folded,
                at: Date(timeIntervalSince1970: Double(envelope.at) / 1000),
                caption: result.envelope.caption, linkPreview: result.envelope.preview?.json)
            return .ignored
        case .delete(let target):
            // Delete for Everyone, receiver side (owner review: spec R3). Applied only when the target is in this chat,
            // was sent by the delete's sender (also checked in SQL), the delete came within the window of its sending
            // (clock skew allowed), and the target arrived not longer ago than the window plus the server's retention.
            guard let message = try db.message(id: target), message.chatID == chatID, message.senderAccount == account,
                  DeleteRules.receiverAccepts(
                    deleteAt: Date(timeIntervalSince1970: Double(envelope.at) / 1000), targetSentAt: message.sentAt,
                    targetReceivedAt: message.receivedAt, now: now()) else { return .ignored }
            if let paths = try db.deleteForEveryone(id: target, sender: account), let mediaDirectory {
                for path in paths where MediaPathGuard.isInside(URL(fileURLWithPath: path), directory: mediaDirectory) {
                    try? FileManager.default.removeItem(at: URL(fileURLWithPath: path))
                }
                if let folder = PendingUpload.folder(in: mediaDirectory, messageID: target) { PendingUpload.removeFolder(folder) }
            }
            return .ignored
        case .react(let target, let emoji):
            guard let message = try db.message(id: target), message.chatID == chatID, !message.deleted else { return .ignored }
            try db.setReaction(messageID: message.id, accountID: account, emoji: emoji)
            return .ignored
        case .poll(let poll):
            return try store(folded: fold(poll.question))
        case .pollVote(let pollID, let optionIDs):
            // Kept even when the poll has not arrived yet; what it names is checked against the poll when it is shown.
            let ids = optionIDs.filter { (1...Poll.maxOptionID).contains($0.count) }.prefix(Poll.optionCount.upperBound)
            if let message = try db.message(id: pollID), message.chatID != chatID { return .ignored }
            try db.setPollVote(chatID: chatID, messageID: pollID, accountID: account, optionIDs: Array(ids),
                               at: Date(timeIntervalSince1970: Double(envelope.at) / 1000))
            return .ignored
        case .receipt(let kind, let ids):
            try applyReceipt(kind, ids: ids, from: account, chatID: chatID, db: db)
            return .ignored
        case .callSignal(let payload):
            return .callSignal(payload, sender: sender)
        case .mode(let mode):
            if try !db.pinInnerMode(serverID: conversation.serverID, mode: mode) {
                log("mode_mismatch conversation=\(conversation.serverID)")
                try addPausedLine(conversation, db: db)
            }
            return .ignored
        case .typing, .presence:
            // Signals travel as ephemeral frames; one that arrives as a stored message is dropped.
            return .ignored
        case .group(let name, let photo, let ver):
            // Never a message. The sender is the MLS sender's account, and counts only as an owner or admin of the stored list.
            try applyGroup(name: name, photo: photo, ver: ver, from: account, conversation: conversation, db: db)
            return .ignored
        case .timer(let seconds):
            try applyTimer(seconds, id: envelope.id, at: envelope.at, from: account, conversation: conversation, db: db)
            return .ignored
        case .profile(let name, let photo, let ver):
            // Only what a contact says about themselves; my own devices do not write a contact profile for me.
            if account == me.accountID {
                // Another device of mine changed the profile: adopt it when it is newer; this device sends nothing.
                try OwnProfile.adopt(name: name, photo: photo, ver: ver, full: envelope.full, repo: db, me: me.accountID)
                return .ignored
            }
            // Only the chat's own peer (in a group: a member, which `groupAccepts` has checked), never a blocked account.
            guard account == chatID || ChatID.isGroup(chatID), try !db.isBlocked(account) else { return .ignored }
            guard ProfileMerge.accept(current: try db.profile(for: account)?.ver, incoming: ver) else { return .ignored }
            if try db.saveProfile(accountID: account, name: name, photo: photo, ver: ver) {
                // The full-size copy belongs to this version only; a version without one clears the old pointer.
                try OwnProfile.setContactFull(photo == nil ? nil : envelope.full, ver: ver, account: account, repo: db)
            }
            return .ignored
        }
    }

    /// A `group` envelope sets the name and photo when an owner or admin of the stored member list sent it and its version
    /// is higher than the stored one (`GroupMerge`). Anything else, a bad name, or a photo that fails `ProfilePhotoRule`
    /// changes nothing. A chat that is not a group this account is still in is left alone.
    private func applyGroup(name: String, photo: Data?, ver: Int, from account: String, conversation: ConversationRecord, db: Repository) throws {
        guard ChatID.isGroup(conversation.chatID), let chat = try db.chat(id: conversation.chatID), chat.kind == "group",
              chat.myState == "member", GroupNameRule.clean(name) == name,
              photo.map({ ProfilePhotoRule.isAcceptable($0) }) ?? true else { return }
        let role = try db.groupMembers(chatID: chat.id).first { $0.accountID == account }.map { GroupRole(wire: $0.role) }
        let currentKey = chat.title.map { GroupLines.infoKey(name: $0, photo: chat.photo) }
        let incomingKey = GroupLines.infoKey(name: name, photo: photo)
        guard GroupMerge.accept(currentVer: chat.groupVer, incomingVer: ver, senderRole: role, current: currentKey, incoming: incomingKey) else { return }
        let before = (title: chat.title, photo: chat.photo, ver: chat.groupVer)
        // Two admins who changed the group at once both sent this version: the greater info won above, and its lines get an
        // ID of their own so they are not lost behind the loser's.
        let tie = ver == chat.groupVer
        let suffix = tie ? "-" + String(PortableSHA256.hash(Data((name + (incomingKey.photoHash ?? "")).utf8)).map { String(format: "%02x", $0) }.joined().prefix(10)) : ""
        guard try db.setGroupInfo(chatID: chat.id, title: name, photo: photo, ver: ver, orEqual: tie),
              before.ver != nil, let conversationID = ChatID.conversationID(chat.id) else { return }
        // The first name and photo a group gets say nothing; a later change is one line each, once (the ID carries the version).
        if let old = before.title, old != name {
            try GroupLines.insert(.nameChanged(by: account, name: name), id: "sys-group-name-\(conversationID)-\(ver)\(suffix)", chatID: chat.id,
                                  conversationID: conversationID, at: now(), db: db)
        }
        if before.photo != photo {
            try GroupLines.insert(.photoChanged(by: account), id: "sys-group-photo-\(conversationID)-\(ver)\(suffix)", chatID: chat.id,
                                  conversationID: conversationID, at: now().addingTimeInterval(0.001), db: db)
        }
    }

    static let timerSkewMs: Int64 = 5 * 60 * 1000

    /// `kv` key holding the effective `at` (ms) of the last `timer` applied in a chat.
    static func timerAtKey(_ chatID: String) -> String { "timer-at:" + chatID }
    /// `kv` key holding the envelope ID of that last `timer`: at the same millisecond the greater ID (as a string) wins.
    static func timerIDKey(_ chatID: String) -> String { "timer-id:" + chatID }

    /// Kinds that never become a message row, whether valid or not.
    static let silentKinds: Set<String> = ["typing", "presence", "profile", "timer", "group"]

    /// `timer`: the chat's timer changes and one system line says so. It is not a message, so nothing is counted as
    /// unread and nothing notifies. The line's ID comes from the envelope, so a repeat adds no second line.
    private func applyTimer(_ seconds: Int, id: String, at: Int64, from account: String, conversation: ConversationRecord, db: Repository) throws {
        let chatID = conversation.chatID
        // In a group only an owner or admin of the stored list sets the timer.
        if ChatID.isGroup(chatID) {
            let role = try db.groupMembers(chatID: chatID).first { $0.accountID == account }.map { GroupRole(wire: $0.role) }
            guard role?.canSetTimer == true else { return }
        }
        // A change older than the last one applied for this chat is ignored (messages can arrive out of order).
        // The comparison uses `min(at, now + 5 minutes)`, so a sender's clock far in the future cannot freeze the timer.
        let effectiveAt = min(at, Self.ms(now()) + Self.timerSkewMs)
        let key = Self.timerAtKey(chatID)
        if let last = try db.get(key).flatMap({ Int64(String(decoding: $0, as: UTF8.self)) }) {
            if effectiveAt < last { return }
            // The same millisecond: both sides keep the change with the greater envelope ID, so they end alike.
            if effectiveAt == last, let lastID = try db.get(Self.timerIDKey(chatID)).map({ String(decoding: $0, as: UTF8.self) }), id <= lastID {
                return
            }
        }
        let event = SystemEvent.timer(seconds: seconds, name: account == me.accountID ? nil : account)
        let envelope = (try? JSONEncoder().encode(event)) ?? Data()
        let sentAt = Date(timeIntervalSince1970: Double(effectiveAt) / 1000)
        let line = MessageRecord(
            id: "sys-timer-\(id)", chatID: chatID, conversationID: conversation.serverID, senderAccount: ChatMapping.systemSender,
            senderDevice: nil, sentAt: sentAt, receivedAt: now(), envelope: envelope, status: "sent", replyTo: nil,
            editedAt: nil, deleted: false, undecryptable: false, folded: "")
        try db.set(key, Data(String(effectiveAt).utf8))
        try db.set(Self.timerIDKey(chatID), Data(id.utf8))
        // The same value again (a repeat or a replay) changes nothing and adds no second line.
        guard try db.timerSeconds(chatID: chatID) != seconds else { return }
        guard try db.insertMessage(line) else { return }
        try db.setTimer(chatID: chatID, seconds: seconds)
    }

    /// A receipt counts when it is about my own messages (from the peer), or when it comes from one of my
    /// own devices (read state in step across my devices).
    private func applyReceipt(_ kind: ReceiptKind, ids: [String], from account: String, chatID: String, db: Repository) throws {
        let fromMe = account == me.accountID
        var valid: [String] = []
        var unreadCleared = 0
        for id in ids {
            guard let message = try db.message(id: id), message.chatID == chatID else { continue }
            guard message.senderAccount == me.accountID || fromMe else { continue }
            // In a group each member's receipt is kept on its own (the tick follows all of them); the stored status of my
            // message stays what it was.
            if ChatID.isGroup(chatID), !fromMe {
                try db.addReceipt(messageID: id, accountID: account, kind: kind.rawValue, at: now())
                continue
            }
            valid.append(id)
            if fromMe, kind == .read, message.senderAccount != me.accountID, message.status != "read" { unreadCleared += 1 }
        }
        try db.updateStatus(ids: valid, to: kind.rawValue)
        if unreadCleared > 0 { try db.reduceUnread(chatID: chatID, by: unreadCleared) }
    }

    /// One system line per conversation ("Messages in this chat are paused"), never stored twice.
    /// The ID has no epoch part, so a later mismatch cannot add a second line.
    func addPausedLine(_ conversation: ConversationRecord, db: Repository) throws {
        let envelope = (try? JSONEncoder().encode(SystemEvent.messagesPaused)) ?? Data()
        try db.insertMessage(MessageRecord(
            id: "sys-\(conversation.serverID)-messagesPaused", chatID: conversation.chatID,
            conversationID: conversation.serverID, senderAccount: "system", senderDevice: nil, sentAt: now(),
            receivedAt: now(), envelope: envelope, status: "sent", replyTo: nil, editedAt: nil, deleted: false,
            undecryptable: false, folded: ""))
    }

    /// An incoming message from someone else counts as unread and moves the chat up.
    private func bumpChat(_ message: MessageRecord, db: Repository) throws {
        // One statement: pin, mute and archive are never read and written back.
        // A group message from an account I have blocked is kept (collapsed) but never counted as unread.
        var counts = message.senderAccount != me.accountID
        if counts, ChatID.isGroup(message.chatID), try db.isBlocked(message.senderAccount) { counts = false }
        try db.bumpChat(chatID: message.chatID, unreadDelta: counts ? 1 : 0,
                        at: min(message.sentAt, now()))
    }

    static func ms(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
}
