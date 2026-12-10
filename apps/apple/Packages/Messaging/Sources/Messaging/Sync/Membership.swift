import AppCore
import Foundation
import LocalStore
import SecureMessagingCore

/// What a membership update changed, as full identities (`"<accountID>/<deviceID>"`) except
/// `ownDevicesAdded`, which holds the device IDs of my own account (never this device).
public struct MembershipChange: Equatable, Sendable {
    public var added: [String]
    public var removed: [String]
    public var ownDevicesAdded: [String]

    public init(added: [String] = [], removed: [String] = [], ownDevicesAdded: [String] = []) {
        self.added = added
        self.removed = removed
        self.ownDevicesAdded = ownDevicesAdded
    }
}

/// Device-change lines and safety numbers (Design 19, 20). After every processed commit, every
/// `commitAccepted` and every Welcome it compares the group's members with the stored `members` rows.
///
/// Reading the members is async (the MLS engine), writing them is database-only. The split lets the inbox
/// processor read under the process lock and write in the transaction that also marks the item processed:
/// `keys(of:)` first, then `apply`. `update` does both, for callers that are not in a transaction.
/// Callers hold the process lock around either.
struct Membership: Sendable {
    let me: (accountID: String, deviceID: String)
    let now: @Sendable () -> Date
    private let mls: MLSEngine?

    init(deps: MessagingDeps) {
        self.me = deps.me
        self.now = deps.now
        self.mls = deps.mls
    }

    /// Database-only use (`IncomingHandler.apply`): `keys(of:)` and `update` are not available.
    init(me: (accountID: String, deviceID: String), now: @escaping @Sendable () -> Date) {
        self.me = me
        self.now = now
        self.mls = nil
    }

    /// The group's members with their MLS signature keys (`MLSEngine.memberKeys(of:)`), sorted by identity.
    func keys(of group: GroupID) async throws -> [MemberKey] {
        guard let mls else { throw MLSError.internalError("Membership without an engine") }
        return try await mls.memberKeys(of: group)
            .sorted { Array($0.identity.utf8).lexicographicallyPrecedes(Array($1.identity.utf8)) }
    }

    /// The key stored for every member before the real keys: `"fake-sig:<identity>"`.
    static func isPlaceholder(_ identity: String, _ key: Data) -> Bool { key == Data("fake-sig:\(identity)".utf8) }

    /// Stored rows that all hold the old placeholder keys: the number stored with them covers no key, so it must not
    /// be shown or verified until it is re-baselined (`LiveChatStore.safetyNumber(for:)`).
    static func hasOnlyPlaceholderKeys(_ rows: [(identity: String, signatureKey: Data)]) -> Bool {
        !rows.isEmpty && rows.allSatisfy { isPlaceholder($0.identity, $0.signatureKey) }
    }

    /// A `kv` flag per conversation: the engine could not read its members (a member's credential it cannot read,
    /// or any other failure), so its device lines and safety number may be out of date. Set instead of skipping
    /// silently; cleared by the next `apply`. While set, the chat shows no safety number and says why.
    static let unreadablePrefix = "members.unreadable."

    static func markUnreadable(conversationID: String, db: Repository) throws {
        guard try db.conversation(serverID: conversationID) != nil else { return }
        try db.set(unreadablePrefix + conversationID, Data([1]))
    }

    /// The group's member identities (`MLSEngine.members(of:)`) for readers outside `update`; a failed read sets
    /// the flag, as `update` does, and is rethrown.
    static func members(
        of group: GroupID, conversationID: String, mls: MLSEngine, db: Repository
    ) async throws -> [String] {
        do {
            return try await mls.members(of: group)
        } catch {
            try markUnreadable(conversationID: conversationID, db: db)
            throw error
        }
    }

    static func isUnreadable(conversationID: String, db: Repository) throws -> Bool {
        try db.get(unreadablePrefix + conversationID) == Data([1])
    }

    /// True when the members of any active conversation of the chat could not be read.
    static func membersUnreadable(chatID: String, db: Repository) throws -> Bool {
        try db.conversations(chatID: chatID).contains { try $0.active && isUnreadable(conversationID: $0.serverID, db: db) }
    }

    func update(conversation: ConversationRecord, db: Repository) async throws -> MembershipChange {
        let read: [MemberKey]
        do {
            read = try await keys(of: GroupID(raw: conversation.groupID))
        } catch {
            try Self.markUnreadable(conversationID: conversation.serverID, db: db)
            throw error
        }
        return try db.transaction { try apply(keys: read, conversation: conversation, db: db) }
    }

    /// Database-only half. Run it inside the caller's transaction.
    func apply(keys: [MemberKey], conversation: ConversationRecord, db: Repository) throws -> MembershipChange {
        // The epoch in the line IDs is the stored one: callers store the new epoch first.
        let conversation = try db.conversation(serverID: conversation.serverID) ?? conversation
        // A member whose identity is not `"<account>/<device>"` is skipped here: it is no account, gets no device line and no
        // notice, and has no rights. It is still stored and still feeds the safety number (by its raw bytes), so the number
        // changes while it is in the group, and the clean-up (`DeviceSync`, `ContactDeviceReconciler`, group sync) removes it.
        let stored = try db.members(conversationID: conversation.serverID)
        if try Self.isUnreadable(conversationID: conversation.serverID, db: db) {
            try db.set(Self.unreadablePrefix + conversation.serverID, Data())
        }
        let myIdentity = "\(me.accountID)/\(me.deviceID)"
        // A group has no single peer: no device lines (the member lines come from the server's list) and no safety number.
        let isGroup = ChatID.isGroup(conversation.chatID)
        var change = MembershipChange()
        var lines: [(id: String, event: SystemEvent)] = []

        // No stored rows yet: the commit or Welcome that creates the conversation. Store, no lines.
        if !stored.isEmpty {
            let old = Set(stored.map(\.identity)), new = Set(keys.map(\.identity))
            func event(_ identity: String, added: Bool) -> SystemEvent {
                let account = String(SafetyNumberCalc.account(of: identity))
                // Others by account ID: the display name is resolved when the line is shown, never stored.
                let name: String? = SafetyNumberCalc.isAccount(identity, me.accountID) ? nil : account
                return added ? .deviceAdded(name: name) : .deviceRemoved(name: name)
            }
            for identity in new.subtracting(old).sorted() where identity != myIdentity && MLSIdentity.isValid(identity) {
                change.added.append(identity)
                if !isGroup { lines.append(("add-\(identity)", event(identity, added: true))) }
                if SafetyNumberCalc.isAccount(identity, me.accountID) {
                    if let device = MLSIdentity.device(of: identity) { change.ownDevicesAdded.append(device) }
                }
            }
            for identity in old.subtracting(new).sorted() where identity != myIdentity && MLSIdentity.isValid(identity) {
                change.removed.append(identity)
                if !isGroup { lines.append(("remove-\(identity)", event(identity, added: false))) }
            }
        }
        // Rows stored before the real keys (`"fake-sig:<identity>"`, the old placeholder) are re-baselined once,
        // silently: the number moves but no line is added unless the devices changed too. Ruling in plans/README.md.
        let rebaseline = Self.hasOnlyPlaceholderKeys(stored) && !keys.contains { Self.isPlaceholder($0.identity, $0.signatureKey) }
        // The rows are replaced even when the number below is not (another conversation is preferred, or no number
        // can be computed). That ends the re-baseline for these rows, so when this conversation's number is next
        // written it differs from the stored placeholder number and is flagged: one extra "changed" line, the
        // intended fail-safe (a missed notice would be worse than a spurious one).
        if stored.map(\.identity) != keys.map(\.identity) || stored.map(\.signatureKey) != keys.map(\.signatureKey) {
            try db.replaceMembers(conversationID: conversation.serverID, keys.map { ($0.identity, $0.signatureKey) })
        }

        // The chat's number follows its preferred conversation.
        if !isGroup, let preferred = try db.preferredConversation(chatID: conversation.chatID), preferred.serverID == conversation.serverID {
            // An oversized identity or key gives no number (the stored one stays); never a wrapped one.
            let number = try? SafetyNumberCalc.compute(accountA: me.accountID, accountB: conversation.chatID, members: keys).joined()
            let previous = try db.safety(chatID: conversation.chatID)?.current
            if let number, previous != number {
                try db.setSafetyCurrent(chatID: conversation.chatID, number)
                if rebaseline { try db.setVerified(chatID: conversation.chatID, nil) }
                if previous != nil, !rebaseline || !lines.isEmpty { lines.append(("safety", .safetyNumberChanged)) }
            }
        }

        // One millisecond apart, so the lines keep their order.
        for (index, line) in lines.enumerated() {
            try addLine(line.event, id: "sys-\(conversation.serverID)-\(conversation.epoch)-\(line.id)", conversation: conversation,
                        at: now().addingTimeInterval(Double(index) / 1000), db: db)
        }
        return change
    }

    private func addLine(_ event: SystemEvent, id: String, conversation: ConversationRecord, at: Date, db: Repository) throws {
        let envelope = (try? JSONEncoder().encode(event)) ?? Data()
        _ = try db.insertMessage(MessageRecord(
            id: id, chatID: conversation.chatID, conversationID: conversation.serverID, senderAccount: "system",
            senderDevice: nil, sentAt: at, receivedAt: at, envelope: envelope, status: "sent", replyTo: nil,
            editedAt: nil, deleted: false, undecryptable: false, folded: ""))
    }
}
