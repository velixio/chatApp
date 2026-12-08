import Foundation

/// One row of the device's inbox (server spec §7.2). `kind` is `message`, `commit` or `welcome`;
/// `seq` is present for messages only. Same shape as lane L2's temporary placeholder (epoch is Int64).
public struct InboxItem: Codable, Sendable, Equatable {
    public var cursor: Int64
    public var kind: String
    public var conversationID: String
    public var seq: Int64?
    public var epoch: Int64
    public var senderAccountID: String
    public var senderDeviceID: String
    public var payload: Data
    public var sentAt: Date
    /// On a `members` item: the group's member list version after the change (the payload is empty).
    public var membersVersion: Int64?
    /// On a `devices.changed` item: the account that got a new device, and the conversations shared with it (the
    /// payload is empty; `conversationID` is the first of them).
    public var accountID: String?
    public var conversations: [String]?

    enum CodingKeys: String, CodingKey {
        case cursor, kind, conversationID, seq, epoch, senderAccountID, senderDeviceID, payload, sentAt, membersVersion
        case accountID, conversations
    }

    public init(cursor: Int64, kind: String, conversationID: String, seq: Int64?, epoch: Int64,
                senderAccountID: String, senderDeviceID: String, payload: Data, sentAt: Date, membersVersion: Int64? = nil,
                accountID: String? = nil, conversations: [String]? = nil) {
        self.membersVersion = membersVersion
        self.accountID = accountID; self.conversations = conversations
        self.cursor = cursor; self.kind = kind; self.conversationID = conversationID; self.seq = seq
        self.epoch = epoch; self.senderAccountID = senderAccountID; self.senderDeviceID = senderDeviceID
        self.payload = payload; self.sentAt = sentAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cursor = try c.decode(Int64.self, forKey: .cursor)
        kind = try c.decode(String.self, forKey: .kind)
        conversationID = try c.decode(String.self, forKey: .conversationID)
        seq = try c.decodeIfPresent(Int64.self, forKey: .seq)
        epoch = try c.decode(Int64.self, forKey: .epoch)
        senderAccountID = try c.decode(String.self, forKey: .senderAccountID)
        senderDeviceID = try c.decode(String.self, forKey: .senderDeviceID)
        payload = try c.decode(Base64URLData.self, forKey: .payload).data
        sentAt = try c.decode(Date.self, forKey: .sentAt)
        membersVersion = try c.decodeIfPresent(Int64.self, forKey: .membersVersion)
        accountID = try c.decodeIfPresent(String.self, forKey: .accountID)
        conversations = try c.decodeIfPresent([String].self, forKey: .conversations)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(cursor, forKey: .cursor)
        try c.encode(kind, forKey: .kind)
        try c.encode(conversationID, forKey: .conversationID)
        try c.encodeIfPresent(seq, forKey: .seq)
        try c.encode(epoch, forKey: .epoch)
        try c.encode(senderAccountID, forKey: .senderAccountID)
        try c.encode(senderDeviceID, forKey: .senderDeviceID)
        try c.encode(Base64URLData(payload), forKey: .payload)
        try c.encode(sentAt, forKey: .sentAt)
        try c.encodeIfPresent(membersVersion, forKey: .membersVersion)
        try c.encodeIfPresent(accountID, forKey: .accountID)
        try c.encodeIfPresent(conversations, forKey: .conversations)
    }
}

public struct ClaimedKeyPackage: Equatable, Sendable {
    public let deviceID: String
    public let keyPackage: Data

    public init(deviceID: String, keyPackage: Data) {
        self.deviceID = deviceID
        self.keyPackage = keyPackage
    }
}

/// `POST /v1/conversations` and `GET /v1/conversations/{id}`.
public struct NewConversation: Decodable, Equatable, Sendable {
    public let conversationID: String
    public let mode: String
    public let epoch: UInt64
    /// `direct` when the server does not say.
    public let kind: String
    /// A group's member list (at most 100) and its version; empty and `nil` for a one-to-one conversation.
    public let members: [GroupMemberInfo]
    public let membersVersion: Int64?
    /// Active devices of member accounts that are not in the conversation, and devices in it that are stale, revoked
    /// or deleted. Empty when the server does not say (an older server).
    public let missingDevices: [String]
    public let staleDevices: [String]

    public init(conversationID: String, mode: String, epoch: UInt64, kind: String = "direct",
                members: [GroupMemberInfo] = [], membersVersion: Int64? = nil,
                missingDevices: [String] = [], staleDevices: [String] = []) {
        self.conversationID = conversationID; self.mode = mode; self.epoch = epoch
        self.kind = kind; self.members = members; self.membersVersion = membersVersion
        self.missingDevices = missingDevices; self.staleDevices = staleDevices
    }

    enum CodingKeys: String, CodingKey {
        case conversationID, mode, epoch, kind, members, membersVersion, missingDevices, staleDevices
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        conversationID = try c.decode(String.self, forKey: .conversationID)
        mode = try c.decode(String.self, forKey: .mode)
        epoch = try c.decode(UInt64.self, forKey: .epoch)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "direct"
        members = try c.decodeIfPresent([GroupMemberInfo].self, forKey: .members) ?? []
        membersVersion = try c.decodeIfPresent(Int64.self, forKey: .membersVersion)
        missingDevices = try c.decodeIfPresent([String].self, forKey: .missingDevices) ?? []
        staleDevices = try c.decodeIfPresent([String].self, forKey: .staleDevices) ?? []
        guard members.count <= 100 else {
            throw DecodingError.dataCorruptedError(forKey: .members, in: c, debugDescription: "more than 100 members")
        }
    }
}

/// The reply to a message post: the sequence number, and the devices the server could not deliver to because
/// they are not in the conversation yet (the sender adds them).
public struct PostedMessage: Equatable, Sendable {
    public let seq: Int64
    public let missingDevices: [String]
    public init(seq: Int64, missingDevices: [String] = []) { self.seq = seq; self.missingDevices = missingDevices }
}
