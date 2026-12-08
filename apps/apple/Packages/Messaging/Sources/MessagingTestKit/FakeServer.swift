import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import ServerKit

/// An in-memory server for tests: the delivery API of server design 7.2 (key packages,
/// conversations, commits, messages, inbox) plus users, blocks, reports, attachments (with
/// `Range`), `GET /v1/conversations/{id}` and `GET /v1/devices`.
///
/// Authentication: the bearer token is `test.<accountID>.<deviceID>` and the device must have
/// been registered (`makeDevice` does that). Everything is deterministic: IDs count up and time
/// comes from the injected clock.
public actor FakeServer {
    public static let host = "fake.test"

    /// The mode new conversations get. Tests set it to `server_readable` to exercise escrow.
    public var defaultMode = "e2ee"

    private struct Account {
        var username: String
        var displayName: String
        var devices: [String] = []
    }

    private struct Conversation {
        var id: String
        var mode: String
        var epoch: UInt64
        var accounts: Set<String>
        var members: Set<String>   // device IDs
        var nextSeq: Int64 = 1
        /// `direct` or `group`. A group keeps each account's role and the version of that list.
        var kind = "direct"
        var roles: [String: String] = [:]
        var membersVersion: Int64 = 0
    }

    private var accounts: [String: Account] = [:]
    private var deviceAccount: [String: String] = [:]
    private var keyPackages: [String: [Data]] = [:]            // device -> packages
    private var conversations: [String: Conversation] = [:]
    private var inboxes: [String: [InboxItem]] = [:]            // device -> items
    private var nextCursor: Int64 = 1
    private var blocks: [String: Set<String>] = [:]             // account -> blocked accounts
    private var reports: [[String: String]] = []
    private var requestLog: [String] = []
    /// Accounts whose profile endpoint answers 404, as the real server does when it is not allowed.
    private var profileHidden: Set<String> = []
    /// The server-visible photo `PUT /v1/me/photo` stored for the account (nil when none).
    public func accountPhoto(of account: String) -> Data? { accountPhotos[account] }
    public func hideProfile(_ id: String) { profileHidden.insert(id) }
    private var requestFailures: [(prefix: String, count: Int, status: Int)] = []
    private var attachments: [String: Data] = [:]
    private var accountPhotos: [String: Data] = [:]
    private var receivedEvents: Set<String> = []               // "conv|seq|recipientAccount": one delivered item each
    private var clientIDs: [String: String] = [:]               // "conv|seq" -> the sender's clientMsgID
    private var messageSeqs: [String: Int64] = [:]              // "device|conv|clientMsgID" -> seq
    private var subscribers: [String: [UUID: AsyncStream<ServerEvent>.Continuation]] = [:]
    private var messageLog: [String: [StoredMessage]] = [:]      // conversation -> messages in seq order
    private var commits: [(conversationID: String, add: [String], remove: [String])] = []
    private var pendingCommitRejections = 0
    private var commitResponsesToLose = 0
    private var responseLost = false
    private var messageFailures: [Int] = []   // statuses for the next message posts
    private var counter = 0
    private var hiddenInList: [String: String] = [:]
    /// Devices the server treats as stale (not seen for 30 days). They are never "missing" and, in a conversation,
    /// show up as `staleDevices`.
    private var staleDeviceIDs: Set<String> = []
    /// Test switch: when false the conversation and send replies leave the new fields out (an older server).
    private var reportsDeviceLists = true
    private var deviceListFilter: (@Sendable ([String]) -> [String])?
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }) {
        self.now = now
    }

    public func setDefaultMode(_ mode: String) { defaultMode = mode }

    /// Changes the mode the server reports for one conversation (a value a newer server might send).
    public func setMode(_ mode: String, of conversationID: String) { conversations[conversationID]?.mode = mode }

    /// Forgets a conversation: every later request about it gets `404 not_found`.
    public func removeConversation(_ conversationID: String) { conversations[conversationID] = nil }

    /// Test hook: takes an account out of a group's member list (as a removal would) and raises the list version. Its
    /// devices stay in `members` until a commit removes them, as on the real server's delivery side.
    public func dropGroupAccount(_ account: String, from conversationID: String) {
        guard var c = conversations[conversationID], c.kind == "group" else { return }
        c.accounts.remove(account)
        c.roles[account] = nil
        c.membersVersion += 1
        conversations[conversationID] = c
    }

    /// Test hook: the member list the server answers for a group leaves `account` out although the account can still
    /// read it (a wrong or hostile answer). `nil` gives the true list again.
    public func hideAccountInList(_ account: String?, of conversationID: String) { hiddenInList[conversationID] = account }

    /// The accounts and roles the server lists for a group, sorted by account.
    public func groupMembers(of conversationID: String) -> [(account: String, role: String)] {
        guard let c = conversations[conversationID], c.kind == "group" else { return [] }
        return c.roles.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    /// The epoch the server holds for a conversation (`nil` when it does not exist).
    public func epoch(of conversationID: String) -> UInt64? { conversations[conversationID]?.epoch }

    /// A message as the server stores it (what the sender posted).
    public struct StoredMessage: Sendable, Equatable {
        public let seq: Int64
        public let epoch: UInt64
        public let senderDeviceID: String
        public let ciphertext: Data
        public let escrow: Data?
        /// The RFC 3339 text the sender posted as `expiresAt`, if any.
        public let expiresAt: String?
    }

    /// The device lists of every commit the server accepted, in order.
    public func acceptedCommits() -> [(conversationID: String, add: [String], remove: [String])] { commits }

    /// The next `count` commit requests fail with `409 stale_epoch` (the epoch does not change).
    public func rejectNextCommits(_ count: Int) { pendingCommitRejections = count }

    /// The next `count` commits are applied, but the client never sees the reply (the transport throws).
    public func loseNextCommitResponses(_ count: Int) { commitResponsesToLose = count }

    /// The next message posts fail with these statuses, in order, without storing anything.
    public func failNextMessages(statuses: [Int]) { messageFailures = statuses }

    fileprivate func takeLostResponse() -> Bool {
        defer { responseLost = false }
        return responseLost
    }

    /// Messages stored for a conversation, in `seq` order.
    public func storedMessages(in conversationID: String) -> [StoredMessage] { messageLog[conversationID] ?? [] }

    /// Device IDs that are members of the conversation, sorted.
    public func memberDevices(of conversationID: String) -> [String] { (conversations[conversationID]?.members ?? []).sorted() }

    /// All conversation IDs, sorted.
    public func conversationIDs() -> [String] { conversations.keys.sorted() }
    /// The escrow public key `GET /v1/server` reports (32 bytes; the fake never uses the private half).
    public var escrowKey = Data((0..<32).map { UInt8(0x40 + $0) })

    // MARK: - Test hooks

    /// Revokes a device as the server does: its row goes, and with it its conversation memberships, KeyPackages
    /// and session. It stays a leaf in every MLS group until another device commits a Remove.
    public func revokeDevice(account: String, deviceID: String) {
        accounts[account]?.devices.removeAll { $0 == deviceID }
        deviceAccount[deviceID] = nil
        keyPackages[deviceID] = nil
        for id in conversations.keys { conversations[id]?.members.remove(deviceID) }
    }

    /// Changes what `GET /v1/devices` answers (a wrong, empty or partial list); nil gives the true list again.
    /// The filter gets the account's device IDs in order and returns the ones to list.
    public func setDeviceListFilter(_ filter: (@Sendable ([String]) -> [String])?) { deviceListFilter = filter }

    /// Marks a device as not seen for 30 days (stale), or active again.
    public func setStale(_ deviceID: String, _ stale: Bool = true) {
        if stale { staleDeviceIDs.insert(deviceID) } else { staleDeviceIDs.remove(deviceID) }
    }

    /// An older server: no `missingDevices` / `staleDevices` in replies.
    public func setReportsDeviceLists(_ on: Bool) { reportsDeviceLists = on }

    /// Active devices of member accounts that are not in the conversation yet.
    private func missingDevices(_ c: Conversation) -> [String] {
        c.accounts.flatMap { accounts[$0]?.devices ?? [] }
            .filter { !c.members.contains($0) && !staleDeviceIDs.contains($0) }.sorted()
    }

    /// Devices in the conversation that are stale or no longer registered.
    private func staleDevices(_ c: Conversation) -> [String] {
        c.members.filter { staleDeviceIDs.contains($0) || deviceAccount[$0] == nil }.sorted()
    }

    /// Adds a device to `account`, creating the account (with `username`) on first use.
    public func registerDevice(account: String, username: String) -> String {
        if accounts[account] == nil { accounts[account] = Account(username: username, displayName: username.capitalized) }
        counter += 1
        let deviceID = "dev-\(counter)"
        accounts[account]?.devices.append(deviceID)
        deviceAccount[deviceID] = account
        // Every device in a conversation with this account hears that it has a new device.
        for device in Set(conversations.values.filter { $0.accounts.contains(account) }.flatMap(\.members)) where device != deviceID {
            let ids = conversations.values.filter { $0.accounts.contains(account) && $0.members.contains(device) }.map(\.id).sorted()
            // A stored inbox item (empty payload), also pushed live as an `inbox` event; no push.
            let item = InboxItem(cursor: nextCursor, kind: "devices.changed", conversationID: ids[0], seq: nil, epoch: 0,
                                 senderAccountID: account, senderDeviceID: deviceID, payload: Data(), sentAt: now(),
                                 accountID: account, conversations: ids)
            nextCursor += 1
            inboxes[device, default: []].append(item)
            for continuation in subscribers[device, default: [:]].values { continuation.yield(.inbox(item)) }
        }
        return deviceID
    }

    /// Removes a device from its account: its token stops working (401) and it is no longer listed.
    /// Group membership is the clients' business (the revoking device sends the remove commit).
    public func revokeDevice(_ deviceID: String) {
        guard let account = deviceAccount[deviceID] else { return }
        accounts[account]?.devices.removeAll { $0 == deviceID }
        deviceAccount[deviceID] = nil
    }

    public func transport(accountID: String, deviceID: String) -> HTTPTransport {
        FakeTransport(server: self)
    }

    public func transport(for device: TestDevice) -> HTTPTransport {
        transport(accountID: device.accountID, deviceID: device.deviceID)
    }

    /// Server-pushed events for one device (what the WebSocket would carry). Only inbox items.
    public func events(for deviceID: String) -> AsyncStream<ServerEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<ServerEvent>.makeStream()
        subscribers[deviceID, default: [:]][id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(deviceID, id) }
        }
        return stream
    }

    /// Each report's `accountID`, `reason`, `conversationID` and `messages` (the number of messages sent).
    public func submittedReports() -> [[String: String]] { reports }

    /// Fails the next `count` requests whose `"METHOD /path"` starts with `prefix` with `status` (a 503 by default).
    /// They are not logged.
    public func failNextRequests(_ prefix: String, count: Int = 1, status: Int = 503) {
        requestFailures.append((prefix, count, status))
    }

    /// Every handled authenticated request so far, as `"METHOD /path"` (for example `"PUT /v1/blocks/acc-bob"`).
    public func requests() -> [String] { requestLog }

    private func removeSubscriber(_ deviceID: String, _ id: UUID) {
        subscribers[deviceID]?[id] = nil
    }

    // MARK: - Request handling

    fileprivate func handle(_ request: URLRequest) -> (Data, HTTPURLResponse) {
        let method = request.httpMethod ?? "GET"
        guard let url = request.url, let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return failure(400, "bad_request")
        }
        let path = comps.path
        if method == "GET", path == "/v1/server" { return serverInfo() }
        let query = Dictionary((comps.queryItems ?? []).compactMap { item in item.value.map { (item.name, $0) } },
                               uniquingKeysWith: { first, _ in first })
        guard let token = request.value(forHTTPHeaderField: "Authorization"), token.hasPrefix("Bearer test."),
              let (accountID, deviceID) = Self.parse(token: String(token.dropFirst("Bearer ".count))),
              deviceAccount[deviceID] == accountID else {
            return failure(401, "unauthorized")
        }
        let line = "\(method) \(path)"
        if let i = requestFailures.firstIndex(where: { line.hasPrefix($0.prefix) }) {
            requestFailures[i].count -= 1
            let status = requestFailures[i].status
            if requestFailures[i].count <= 0 { requestFailures.remove(at: i) }
            return failure(status, status == 503 ? "unavailable" : "injected")
        }
        requestLog.append(line)
        let body = request.httpBody ?? Data()
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.first == "v1" else { return failure(404, "not_found") }
        let rest = Array(parts.dropFirst())
        let me = Caller(account: accountID, device: deviceID)

        var shape = rest
        if shape.count == 2, ["conversations", "users", "blocks", "attachments"].contains(shape[0]) { shape[1] = "{}" }
        if shape.count == 3, shape[0] == "conversations" || shape[0] == "accounts" { shape[1] = "{}" }
        if shape.count == 4, shape[0] == "conversations", shape[2] == "accounts" { shape[1] = "{}"; shape[3] = "{}" }
        if shape.count == 5, shape[0] == "conversations", shape[2] == "accounts" { shape[1] = "{}"; shape[3] = "{}" }
        let id = rest.count > 1 ? rest[1] : ""
        switch "\(method) /\(shape.joined(separator: "/"))" {
        case "POST /keypackages": return uploadKeyPackages(me, body)
        case "GET /keypackages/count": return ok(Count(count: keyPackages[deviceID, default: []].count))
        case "POST /keypackages/claim": return claim(me, body)
        case "POST /conversations": return createConversation(me, body)
        case "GET /conversations/{}": return getConversation(me, id)
        case "POST /conversations/{}/commits": return postCommit(me, id, body)
        case "POST /conversations/{}/messages": return postMessage(me, id, body)
        case "POST /conversations/{}/accounts": return addAccounts(me, id, body)
        case "DELETE /conversations/{}/accounts/{}": return removeAccount(me, id, rest[3])
        case "PUT /conversations/{}/accounts/{}/role": return setRole(me, id, rest[3], body)
        case "GET /inbox": return inbox(me, query)
        case "POST /inbox/ack": return ack(me, body)
        case "POST /inbox/received": return received(me, body)
        case "GET /users/{}": return user(id)
        case "PUT /me/photo":
            guard body.starts(with: [0xFF, 0xD8, 0xFF]), body.count <= 24_576 else { return failure(400, "bad_request") }
            accountPhotos[accountID] = body
            return noContent()
        case "DELETE /me/photo": accountPhotos[accountID] = nil; return noContent()
        case "GET /me":
            guard let a = accounts[accountID] else { return failure(404, "not_found") }
            return json(200, MeOut(accountID: accountID, username: a.username, email: "", displayName: a.displayName, findByEmail: false))
        case "GET /accounts/{}/profile":
            guard let a = accounts[id], !profileHidden.contains(id) else { return failure(404, "not_found") }
            return json(200, UserSummaryOut(accountID: id, username: a.username, displayName: a.displayName))
        case "PUT /blocks/{}": blocks[accountID, default: []].insert(id); return noContent()
        case "DELETE /blocks/{}": blocks[accountID, default: []].remove(id); return noContent()
        case "GET /blocks": return ok(BlockList(accountIDs: blocks[accountID, default: []].sorted()))
        case "POST /reports": return report(body)
        case "POST /attachments": return upload(body)
        case "GET /attachments/{}": return download(id, range: request.value(forHTTPHeaderField: "Range"))
        case "GET /devices": return devices(me)
        default: return failure(404, "not_found")
        }
    }

    private func serverInfo() -> (Data, HTTPURLResponse) {
        struct Policy: Encodable { let defaultMode = "auto", maxMode = "high", defaultIPHiding = "nonContacts" }
        struct Encryption: Encodable { let newConversations: String; let escrowKey: String? }
        struct Limits: Encodable { let attachmentBytes = 104_857_600 }
        struct Info: Encodable {
            let `protocol` = 1, host = FakeServer.host, requiresInvite = false
            let policy = Policy()
            let encryption: Encryption
            let features: [String] = []
            let federation = false
            let limits = Limits()
        }
        return ok(Info(encryption: Encryption(
            newConversations: defaultMode,
            escrowKey: defaultMode == "server_readable" ? Base64URLData(escrowKey).encoded : nil)))
    }

    private struct Count: Encodable { let count: Int }
    private struct Seq: Encodable { let seq: Int64; var missingDevices: [String]? }
    private struct EpochOut: Encodable { let epoch: UInt64 }
    private struct BlockList: Encodable { let accountIDs: [String] }
    private struct MemberOut: Encodable { let account: String; let role: String }
    private struct ConversationOut: Encodable {
        let conversationID: String; let mode: String; let epoch: UInt64
        var kind: String?
        var members: [MemberOut]?
        var membersVersion: Int64?
        var missingDevices: [String]?
        var staleDevices: [String]?
    }
    private struct ClaimEntry: Encodable { let deviceID: String; let keyPackage: Base64URLData }
    private struct ClaimOut: Encodable { let keyPackages: [ClaimEntry] }

    private struct Caller { let account: String; let device: String }

    private static func parse(token: String) -> (String, String)? {
        let pieces = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard pieces.count == 3, pieces[0] == "test" else { return nil }
        return (pieces[1], pieces[2])
    }

    // MARK: - Delivery

    private struct KeyPackagesBody: Decodable { let keyPackages: [Base64URLData] }
    private struct ClaimBody: Decodable { let accountID: String; let deviceIDs: [String]? }
    private struct MembersBody: Decodable { let members: [String] }
    private struct CreateBody: Decodable { let kind: String?; let members: [String]?; let accounts: [String]? }
    private struct CommitBody: Decodable {
        let epoch: UInt64
        let commit: Base64URLData
        let welcome: Base64URLData?
        let addDevices: [String]?
        let removeDevices: [String]?
    }
    private struct MessageBody: Decodable {
        let epoch: UInt64
        let ciphertext: Base64URLData
        let escrow: Base64URLData?
        let clientMsgID: String
        let expiresAt: String?
    }
    private struct AckBody: Decodable { let upTo: Int64 }

    private func uploadKeyPackages(_ me: Caller, _ body: Data) -> (Data, HTTPURLResponse) {
        guard let b: KeyPackagesBody = decode(body) else { return failure(400, "bad_request") }
        var list = keyPackages[me.device, default: []]
        list.append(contentsOf: b.keyPackages.map(\.data))
        if list.count > 100 { list.removeFirst(list.count - 100) }
        keyPackages[me.device] = list
        return ok(Count(count: list.count))
    }

    private func claim(_ me: Caller, _ body: Data) -> (Data, HTTPURLResponse) {
        guard let b: ClaimBody = decode(body) else { return failure(400, "bad_request") }
        guard let target = accounts[b.accountID], !blocks[b.accountID, default: []].contains(me.account) else {
            return failure(404, "not_found")
        }
        var entries: [ClaimEntry] = []
        for device in target.devices where b.deviceIDs?.contains(device) ?? true {
            guard var list = keyPackages[device], let first = list.first else { continue }
            // A device's last KeyPackage is handed out without being removed.
            if list.count > 1 { list.removeFirst(); keyPackages[device] = list }
            entries.append(ClaimEntry(deviceID: device, keyPackage: Base64URLData(first)))
        }
        return ok(ClaimOut(keyPackages: entries))
    }

    private func createConversation(_ me: Caller, _ body: Data) -> (Data, HTTPURLResponse) {
        guard let b: CreateBody = decode(body) else { return failure(400, "bad_request") }
        if b.kind == "group" { return createGroup(me, b.accounts ?? []) }
        guard let members = b.members, members.count == 1, let other = members.first,
              other != me.account, accounts[other] != nil else { return failure(400, "bad_request") }
        counter += 1
        let id = "conv-\(counter)"
        conversations[id] = Conversation(id: id, mode: defaultMode, epoch: 0, accounts: [me.account, other], members: [me.device])
        return ok(ConversationOut(conversationID: id, mode: defaultMode, epoch: 0))
    }

    /// 1 to 99 other, distinct accounts; an unknown one is `not_found`; one that blocked the caller is skipped silently.
    private func createGroup(_ me: Caller, _ others: [String]) -> (Data, HTTPURLResponse) {
        guard !others.isEmpty, Set(others).count == others.count, !others.contains(me.account) else { return failure(400, "bad_request") }
        guard others.count <= 99 else { return failure(409, "group_full") }
        guard others.allSatisfy({ accounts[$0] != nil }) else { return failure(404, "not_found") }
        let kept = others.filter { !blocks[$0, default: []].contains(me.account) }
        counter += 1
        let id = "conv-\(counter)"
        var roles = [me.account: "owner"]
        for account in kept { roles[account] = "member" }
        var c = Conversation(id: id, mode: defaultMode, epoch: 0, accounts: Set(roles.keys), members: [me.device])
        c.kind = "group"
        c.roles = roles
        conversations[id] = c
        return ok(groupOut(c))
    }

    private func groupOut(_ c: Conversation) -> ConversationOut {
        ConversationOut(
            conversationID: c.id, mode: c.mode, epoch: c.epoch, kind: "group",
            members: c.roles.sorted { $0.key < $1.key }.filter { $0.key != hiddenInList[c.id] }.map { MemberOut(account: $0.key, role: $0.value) },
            membersVersion: c.membersVersion)
    }

    private func getConversation(_ me: Caller, _ id: String) -> (Data, HTTPURLResponse) {
        guard let c = conversations[id] else { return failure(404, "not_found") }
        // A group is readable by any device of a member account (a new device needs it to join).
        if c.kind == "group" {
            guard c.accounts.contains(me.account) else { return failure(404, "not_found") }
            var out = groupOut(c)
            if reportsDeviceLists { out.missingDevices = missingDevices(c); out.staleDevices = staleDevices(c) }
            return ok(out)
        }
        guard c.members.contains(me.device) else { return failure(404, "not_found") }
        var out = ConversationOut(conversationID: c.id, mode: c.mode, epoch: c.epoch)
        if reportsDeviceLists { out.missingDevices = missingDevices(c); out.staleDevices = staleDevices(c) }
        return ok(out)
    }

    private func postCommit(_ me: Caller, _ id: String, _ body: Data) -> (Data, HTTPURLResponse) {
        guard var c = conversations[id], c.members.contains(me.device) else { return failure(404, "not_found") }
        guard let b: CommitBody = decode(body) else { return failure(400, "bad_request") }
        if pendingCommitRejections > 0 {
            pendingCommitRejections -= 1
            return failure(409, "stale_epoch", details: ["currentEpoch": Int(c.epoch)])
        }
        guard b.epoch == c.epoch else { return failure(409, "stale_epoch", details: ["currentEpoch": Int(c.epoch)]) }
        let added = b.addDevices ?? []
        let removed = b.removeDevices ?? []
        for device in added {
            guard let account = deviceAccount[device], c.accounts.contains(account) else { return failure(400, "bad_request") }
        }
        if c.kind == "group" {
            // Only my own devices, or devices of accounts that left the group and are still in the conversation.
            for device in removed {
                guard c.members.contains(device), let account = deviceAccount[device],
                      account == me.account || !c.accounts.contains(account) || staleDeviceIDs.contains(device)
                else { return failure(403, "forbidden") }
            }
        }
        commits.append((id, added, removed))
        let before = c.members
        let newEpoch = c.epoch + 1
        // The commit goes to every device present before it, including the sender.
        for device in before.sorted() {
            deliver(to: device, kind: "commit", conversation: c.id, seq: nil, epoch: Int64(c.epoch), from: me, payload: b.commit.data)
        }
        if let welcome = b.welcome {
            for device in added.sorted() {
                guard let account = deviceAccount[device], (c.kind == "group" || !blocks[account, default: []].contains(me.account)) else { continue }
                deliver(to: device, kind: "welcome", conversation: c.id, seq: nil, epoch: Int64(newEpoch), from: me, payload: welcome.data)
            }
        }
        for device in added {
            if let account = deviceAccount[device], (c.kind == "group" || !blocks[account, default: []].contains(me.account)) { c.members.insert(device) }
        }
        for device in removed { c.members.remove(device) }
        c.epoch = newEpoch
        conversations[id] = c
        if commitResponsesToLose > 0 { commitResponsesToLose -= 1; responseLost = true }
        return ok(EpochOut(epoch: newEpoch))
    }

    // MARK: - Group membership

    private struct MembersChangeOut: Encodable { let membersVersion: Int64; let deleted: Bool }
    private struct AccountsBody: Decodable { let accounts: [String] }
    private struct RoleBody: Decodable { let role: String }

    /// One stored `members` item for every member device present before the change (the removed account's included).
    private func announceMembers(_ c: Conversation, to devices: Set<String>, from me: Caller) {
        for device in devices.sorted() {
            let item = InboxItem(cursor: nextCursor, kind: "members", conversationID: c.id, seq: nil, epoch: Int64(c.epoch),
                                 senderAccountID: me.account, senderDeviceID: me.device, payload: Data(), sentAt: now(),
                                 membersVersion: c.membersVersion)
            nextCursor += 1
            inboxes[device, default: []].append(item)
            for continuation in subscribers[device, default: [:]].values { continuation.yield(.inbox(item)) }
        }
    }

    /// The group the caller's account is in, or the failure to answer: `not_found` for a non-member, `bad_request` for a direct chat.
    private func memberGroup(_ me: Caller, _ id: String) -> (Conversation?, (Data, HTTPURLResponse)?) {
        guard let c = conversations[id], c.accounts.contains(me.account) else { return (nil, failure(404, "not_found")) }
        guard c.kind == "group" else { return (nil, failure(400, "bad_request")) }
        return (c, nil)
    }

    private func addAccounts(_ me: Caller, _ id: String, _ body: Data) -> (Data, HTTPURLResponse) {
        let (found, refusal) = memberGroup(me, id)
        guard var c = found else { return refusal! }
        guard let role = c.roles[me.account], role == "owner" || role == "admin" else { return failure(403, "forbidden") }
        guard let b: AccountsBody = decode(body) else { return failure(400, "bad_request") }
        guard b.accounts.allSatisfy({ accounts[$0] != nil }) else { return failure(404, "not_found") }
        let fresh = Array(Set(b.accounts).subtracting(c.accounts)).sorted().filter { !blocks[$0, default: []].contains(me.account) }
        guard c.accounts.count + fresh.count <= 100 else { return failure(409, "group_full") }
        if fresh.isEmpty { return ok(MembersChangeOut(membersVersion: c.membersVersion, deleted: false)) }
        let present = c.members
        for account in fresh { c.accounts.insert(account); c.roles[account] = "member" }
        c.membersVersion += 1
        conversations[id] = c
        announceMembers(c, to: present, from: me)
        return ok(MembersChangeOut(membersVersion: c.membersVersion, deleted: false))
    }

    private func removeAccount(_ me: Caller, _ id: String, _ target: String) -> (Data, HTTPURLResponse) {
        let (found, refusal) = memberGroup(me, id)
        guard var c = found else { return refusal! }
        guard let targetRole = c.roles[target] else { return failure(404, "not_found") }
        let mine = c.roles[me.account] ?? "member"
        if target == me.account {
            if mine == "owner", c.accounts.count > 1 { return failure(409, "owner_must_transfer") }
        } else {
            let allowed = (mine == "owner" && targetRole != "owner") || (mine == "admin" && targetRole == "member")
            guard allowed else { return failure(403, "forbidden") }
        }
        let present = c.members
        c.accounts.remove(target)
        c.roles[target] = nil
        c.members = c.members.filter { deviceAccount[$0] != target }
        c.membersVersion += 1
        if c.accounts.isEmpty {
            conversations[id] = nil
            return ok(MembersChangeOut(membersVersion: c.membersVersion, deleted: true))
        }
        conversations[id] = c
        announceMembers(c, to: present, from: me)
        return ok(MembersChangeOut(membersVersion: c.membersVersion, deleted: false))
    }

    private func setRole(_ me: Caller, _ id: String, _ target: String, _ body: Data) -> (Data, HTTPURLResponse) {
        let (found, refusal) = memberGroup(me, id)
        guard var c = found else { return refusal! }
        guard c.roles[me.account] == "owner" else { return failure(403, "forbidden") }
        guard let b: RoleBody = decode(body), ["owner", "admin", "member"].contains(b.role), target != me.account else { return failure(400, "bad_request") }
        guard let current = c.roles[target] else { return failure(404, "not_found") }
        if current == b.role { return ok(MembersChangeOut(membersVersion: c.membersVersion, deleted: false)) }
        if b.role == "owner" { c.roles[me.account] = "admin" }
        c.roles[target] = b.role
        c.membersVersion += 1
        conversations[id] = c
        announceMembers(c, to: c.members, from: me)
        return ok(MembersChangeOut(membersVersion: c.membersVersion, deleted: false))
    }

    private func postMessage(_ me: Caller, _ id: String, _ body: Data) -> (Data, HTTPURLResponse) {
        guard var c = conversations[id], c.members.contains(me.device) else { return failure(404, "not_found") }
        guard let b: MessageBody = decode(body) else { return failure(400, "bad_request") }
        if !messageFailures.isEmpty { return failure(messageFailures.removeFirst(), "unavailable") }
        let key = "\(me.device)|\(id)|\(b.clientMsgID)"
        if let seq = messageSeqs[key] { return ok(Seq(seq: seq, missingDevices: reportsDeviceLists ? missingDevices(c) : nil)) }
        guard b.epoch <= c.epoch else { return failure(400, "bad_request") }
        if c.mode == "e2ee", b.escrow != nil { return failure(400, "escrow_forbidden") }
        if c.mode == "server_readable", b.escrow == nil { return failure(400, "escrow_required") }
        let seq = c.nextSeq
        c.nextSeq += 1
        conversations[id] = c
        messageSeqs[key] = seq
        clientIDs["\(id)|\(seq)"] = b.clientMsgID
        messageLog[id, default: []].append(StoredMessage(
            seq: seq, epoch: b.epoch, senderDeviceID: me.device, ciphertext: b.ciphertext.data, escrow: b.escrow?.data,
            expiresAt: b.expiresAt))
        for device in c.members.sorted() where device != me.device {
            guard let account = deviceAccount[device], (c.kind == "group" || !blocks[account, default: []].contains(me.account)) else { continue }
            deliver(to: device, kind: "message", conversation: id, seq: seq, epoch: Int64(b.epoch), from: me, payload: b.ciphertext.data)
        }
        return ok(Seq(seq: seq, missingDevices: reportsDeviceLists ? missingDevices(c) : nil))
    }

    private func deliver(to device: String, kind: String, conversation: String, seq: Int64?, epoch: Int64, from: Caller, payload: Data) {
        let item = InboxItem(cursor: nextCursor, kind: kind, conversationID: conversation, seq: seq, epoch: epoch,
                             senderAccountID: from.account, senderDeviceID: from.device, payload: payload, sentAt: now())
        nextCursor += 1
        inboxes[device, default: []].append(item)
        for continuation in subscribers[device, default: [:]].values { continuation.yield(.inbox(item)) }
    }

    private func inbox(_ me: Caller, _ query: [String: String]) -> (Data, HTTPURLResponse) {
        let after = query["after"].flatMap { Int64($0) } ?? 0
        let limit = min(max(query["limit"].flatMap { Int($0) } ?? 100, 1), 500)
        let all = inboxes[me.device, default: []].filter { $0.cursor > after }.sorted { $0.cursor < $1.cursor }
        let page = Array(all.prefix(limit))
        struct Page: Encodable { let items: [InboxItem]; let more: Bool }
        return json(200, Page(items: page, more: all.count > page.count))
    }

    private struct ReceivedBody: Decodable {
        struct Entry: Decodable { let conversationID: String; let seq: Int64 }
        let messages: [Entry]
    }

    /// Server design "delivered": an entry counts only when this device's own inbox still holds that message item, from
    /// another account; the sending device then gets one `delivered` item per recipient account.
    private func received(_ me: Caller, _ body: Data) -> (Data, HTTPURLResponse) {
        guard let b: ReceivedBody = decode(body), b.messages.count <= 100 else { return failure(400, "bad_request") }
        for entry in b.messages {
            guard let held = inboxes[me.device, default: []].first(where: {
                $0.kind == "message" && $0.conversationID == entry.conversationID && $0.seq == entry.seq && $0.senderAccountID != me.account
            }) else { continue }
            guard receivedEvents.insert("\(entry.conversationID)|\(entry.seq)|\(me.account)").inserted else { continue }
            let payload = (try? JSONSerialization.data(withJSONObject: ["clientMsgID": clientIDs["\(entry.conversationID)|\(entry.seq)"] ?? ""])) ?? Data()
            deliver(to: held.senderDeviceID, kind: "delivered", conversation: entry.conversationID, seq: entry.seq, epoch: 0,
                    from: me, payload: payload)
        }
        return noContent()
    }

    private func ack(_ me: Caller, _ body: Data) -> (Data, HTTPURLResponse) {
        guard let b: AckBody = decode(body) else { return failure(400, "bad_request") }
        inboxes[me.device] = inboxes[me.device, default: []].filter { $0.cursor > b.upTo }
        return noContent()
    }

    // MARK: - Users, blocks, reports, attachments, devices

    private func user(_ username: String) -> (Data, HTTPURLResponse) {
        guard let (id, a) = accounts.first(where: { $0.value.username == username }) else { return failure(404, "not_found") }
        return json(200, UserSummaryOut(accountID: id, username: a.username, displayName: a.displayName))
    }

    private struct MeOut: Encodable { let accountID: String; let username: String; let email: String; let displayName: String; let findByEmail: Bool }
    private struct UserSummaryOut: Encodable { let accountID: String; let username: String; let displayName: String }

    private func report(_ body: Data) -> (Data, HTTPURLResponse) {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return failure(400, "bad_request") }
        reports.append([
            "accountID": object["accountID"] as? String ?? "", "reason": object["reason"] as? String ?? "",
            "conversationID": object["conversationID"] as? String ?? "",
            "messages": String((object["messages"] as? [Any])?.count ?? 0),
        ])
        return noContent()
    }

    private func upload(_ body: Data) -> (Data, HTTPURLResponse) {
        counter += 1
        let id = "att-\(counter)"
        attachments[id] = body
        struct Out: Encodable { let id: String; let expiresAt: Date }
        return json(200, Out(id: id, expiresAt: now().addingTimeInterval(30 * 86_400)))
    }

    private func download(_ id: String, range: String?) -> (Data, HTTPURLResponse) {
        guard let data = attachments[id] else { return failure(404, "not_found") }
        guard let range, range.hasPrefix("bytes=") else { return raw(200, data) }
        let bounds = range.dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, let lower = Int(bounds[0]), lower < data.count else { return failure(416, "bad_request") }
        let upper = min(Int(bounds[1]) ?? (data.count - 1), data.count - 1)
        guard upper >= lower else { return failure(416, "bad_request") }
        return raw(206, data.subdata(in: lower..<(upper + 1)),
                   headers: ["Content-Range": "bytes \(lower)-\(upper)/\(data.count)"])
    }

    private func devices(_ me: Caller) -> (Data, HTTPURLResponse) {
        struct Out: Encodable {
            let id: String, name: String, platform: String, createdAt: Date, lastSeenAt: Date, current: Bool
        }
        let all = accounts[me.account]?.devices ?? []
        let list = (deviceListFilter?(all) ?? all).map {
            Out(id: $0, name: "Test device \($0)", platform: "ios", createdAt: now(), lastSeenAt: now(), current: $0 == me.device)
        }
        struct Reply: Encodable { let devices: [Out] }
        return json(200, Reply(devices: list))
    }

    // MARK: - Responses

    private func decode<T: Decodable>(_ data: Data) -> T? { try? JSONDecoder().decode(T.self, from: data) }

    private func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }

    private func response(_ status: Int, _ data: Data, headers: [String: String] = [:]) -> (Data, HTTPURLResponse) {
        let url = URL(string: "https://\(Self.host)/")!
        return (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
    }

    private func json<T: Encodable>(_ status: Int, _ value: T) -> (Data, HTTPURLResponse) {
        response(status, (try? encoder().encode(value)) ?? Data(), headers: ["Content-Type": "application/json"])
    }

    private func ok<T: Encodable>(_ value: T) -> (Data, HTTPURLResponse) { json(200, value) }
    private func noContent() -> (Data, HTTPURLResponse) { response(204, Data()) }
    private func raw(_ status: Int, _ data: Data, headers: [String: String] = [:]) -> (Data, HTTPURLResponse) {
        response(status, data, headers: headers)
    }

    private func failure(_ status: Int, _ code: String, details: [String: Int]? = nil) -> (Data, HTTPURLResponse) {
        struct Body: Encodable { let code: String; let message: String; let details: [String: Int]? }
        struct Envelope: Encodable { let error: Body }
        return json(status, Envelope(error: Body(code: code, message: code, details: details)))
    }
}

private struct FakeTransport: HTTPTransport {
    let server: FakeServer
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let reply = await server.handle(request)
        if await server.takeLostResponse() { throw URLError(.networkConnectionLost) }
        return reply
    }
}
