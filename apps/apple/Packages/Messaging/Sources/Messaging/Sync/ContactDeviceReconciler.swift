import AppCore
import Foundation
import LocalStore
import SecureMessagingCore
import ServerKit

/// Every active device of every member gets the conversation (spec 2026-12-08 "Every device of a contact gets chats
/// and calls"). Reconcile = fetch the conversation; for `missingDevices` claim one KeyPackage each and commit an add
/// (with Welcome); for `staleDevices` commit a remove. Triggers: a `devices.changed` event, a send reply with
/// `missingDevices`, app start (all conversations, at most once an hour) and before placing a call.
///
/// A random 0 to 3 s wait before committing keeps two members from racing; the epoch check settles what is left
/// (`postCommitWithRetry`: process pending commits, then retry, at most 3 times). A device with no KeyPackage is
/// skipped and tried again at the next trigger. Own devices are included: the server decides who is active.
public actor ContactDeviceReconciler {
    static let lastAllKey = "contactReconcile.at"
    static let allInterval: TimeInterval = 3600
    /// After a send reply names missing devices, the same conversation is not tried again for this long.
    static let sendCooldown: TimeInterval = 60

    private let deps: MessagingDeps
    private let conversations: ConversationManager
    private let delay: @Sendable () -> Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private var running: [String: Task<Void, Error>] = [:]
    private var lastSendTrigger: [String: Date] = [:]

    /// The group already has (or already lacks) the devices by the time a commit is rebuilt: another device did it.
    private struct AlreadyDone: Error {}

    public init(
        deps: MessagingDeps, conversations: ConversationManager,
        delay: @escaping @Sendable () -> Duration = { .milliseconds(Int.random(in: 0...3000)) },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.deps = deps
        self.conversations = conversations
        self.delay = delay
        self.sleep = sleep
    }

    // MARK: Triggers

    /// A `devices.changed` event named these conversations (server IDs).
    public func devicesChanged(conversations ids: [String]) async {
        for id in ids { try? await reconcile(serverID: id) }
    }

    /// A send reply carried `missingDevices` for the conversation. Nothing happens for an empty list.
    public func sendReportedMissing(serverID: String, devices: [String]) async {
        guard !devices.isEmpty else { return }
        let now = deps.now()
        if let last = lastSendTrigger[serverID], now.timeIntervalSince(last) < Self.sendCooldown { return }
        lastSendTrigger[serverID] = now
        try? await reconcile(serverID: serverID)
    }

    /// App start and every reconnect: all active conversations, at most once an hour. A run where something failed does
    /// not count, so the next connect tries again.
    public func reconcileAllIfDue() async {
        let now = deps.now()
        if let data = try? deps.repo.get(Self.lastAllKey), let text = String(data: data, encoding: .utf8), let ms = Int64(text),
           now.timeIntervalSince(Date(timeIntervalSince1970: Double(ms) / 1000)) < Self.allInterval {
            return
        }
        var failed = false
        let records = (try? deps.repo.chats().flatMap { try deps.repo.conversations(chatID: $0.id) }.filter(\.active)) ?? []
        for record in records {
            do { try await reconcile(serverID: record.serverID) } catch { failed = true }
        }
        if !failed {
            try? deps.repo.set(Self.lastAllKey, Data(String(Int64((now.timeIntervalSince1970 * 1000).rounded())).utf8))
        }
    }

    /// Before a call to `contactID`: their conversation is brought in line at once (no random wait), so the ring,
    /// sealed with its keys, can be opened on every active device. Never throws: a call is not blocked by this.
    public func beforeCall(with contactID: String) async {
        guard !ChatID.isGroup(contactID), let record = try? deps.repo.preferredConversation(chatID: contactID) else { return }
        try? await reconcile(serverID: record.serverID, randomWait: false)
    }

    // MARK: Reconcile

    /// Brings one conversation in line. One run per conversation at a time: a second call waits for the first.
    public func reconcile(serverID: String, randomWait: Bool = true) async throws {
        if let task = running[serverID] { return try await task.value }
        let task = Task { try await self.run(serverID: serverID, randomWait: randomWait) }
        running[serverID] = task
        defer { running[serverID] = nil }
        try await task.value
    }

    private func run(serverID: String, randomWait: Bool) async throws {
        guard let record = try deps.repo.conversation(serverID: serverID), record.active else { return }
        let group = GroupID(raw: record.groupID)
        let me = "\(deps.me.accountID)/\(deps.me.deviceID)"
        guard try await deps.mls.members(of: group).contains(me) else { return }   // not in the group: cannot commit
        var info = try await deps.server.conversation(id: serverID)
        guard !Self.work(info, me: deps.me.deviceID).missing.isEmpty || !Self.work(info, me: deps.me.deviceID).stale.isEmpty else {
            return
        }
        if randomWait {
            try await sleep(delay())
            // Another member may have fixed it meanwhile (their commit is in the inbox).
            info = try await deps.server.conversation(id: serverID)
        }
        let (missing, stale) = Self.work(info, me: deps.me.deviceID)
        // A group commit must not overlap a group reconcile or change (the same one-at-a-time lock).
        let isGroup = info.kind == "group"
        if isGroup { await conversations.acquireGroup() }
        var failure: Error?
        if !missing.isEmpty {
            do { try await add(missing, info: info, record: record) } catch { failure = error }
        }
        if !stale.isEmpty {
            do { try await remove(stale, record: record) } catch { failure = failure ?? error }
        }
        if isGroup { await conversations.releaseGroup() }
        if let failure { throw failure }
    }

    private static func work(_ info: NewConversation, me: String) -> (missing: [String], stale: [String]) {
        (Array(Set(info.missingDevices).subtracting([me])).sorted(), Array(Set(info.staleDevices).subtracting([me])).sorted())
    }

    private func add(_ missing: [String], info: NewConversation, record: ConversationRecord) async throws {
        let deps = self.deps
        let group = GroupID(raw: record.groupID)
        let serverID = record.serverID
        @Sendable func stillMissing() async throws -> [String] {
            let present = Set(try await Membership.members(of: group, conversationID: serverID, mls: deps.mls, db: deps.repo)
                .compactMap { $0.split(separator: "/", maxSplits: 1).last.map(String.init) })
            return missing.filter { !present.contains($0) }
        }
        let todo = try await stillMissing()
        if todo.isEmpty { return }

        // A group lists its accounts; a direct chat is the peer and me. The claim names the devices, so an account
        // that owns none of them answers with nothing.
        let accounts = info.kind == "group" ? info.members.map(\.account) : [record.chatID, deps.me.accountID]
        var claimed: [ClaimedKeyPackage] = []
        for account in accounts {
            let remaining = todo.filter { id in !claimed.contains { $0.deviceID == id } }
            if remaining.isEmpty { break }
            do {
                claimed += try await deps.server.claimKeyPackages(accountID: account, deviceIDs: remaining)
                    .filter { remaining.contains($0.deviceID) }
            } catch {
                guard error.status == 404 || error.status == 403 else { throw error }   // blocked or gone: skip this account
            }
        }
        // No KeyPackage: skipped, tried again at the next trigger.
        guard !claimed.isEmpty else { return }

        do {
            _ = try await conversations.postCommitWithRetry(
                serverID: serverID, group: group, addDevices: claimed.map(\.deviceID), removeDevices: []
            ) {
                let still = try await stillMissing()
                let use = claimed.filter { still.contains($0.deviceID) }
                if use.isEmpty { throw AlreadyDone() }
                return try await deps.mls.add(keyPackages: use.map(\.keyPackage), to: group)
            }
        } catch is AlreadyDone {
            return
        }

        // The committer sends the mode again so the new device learns it (Design 18); the marker retries a failed send.
        guard let fresh = try deps.repo.conversation(serverID: serverID), fresh.innerMode != nil else { return }
        try deps.repo.set(await conversations.pendingKey(serverID), Data([1]))
        try deps.repo.set(await conversations.sealedModeKey(serverID), Data())
        try await conversations.announceMode(fresh)
    }

    private func remove(_ stale: [String], record: ConversationRecord) async throws {
        let deps = self.deps
        let group = GroupID(raw: record.groupID)
        let serverID = record.serverID
        @Sendable func present() async throws -> [(identity: String, device: String)] {
            try await Membership.members(of: group, conversationID: serverID, mls: deps.mls, db: deps.repo).compactMap { identity in
                let parts = identity.split(separator: "/", maxSplits: 1)
                guard parts.count == 2, stale.contains(String(parts[1])), String(parts[1]) != deps.me.deviceID else { return nil }
                return (identity, String(parts[1]))
            }
        }
        let todo = try await present()
        if todo.isEmpty { return }
        do {
            _ = try await conversations.postCommitWithRetry(
                serverID: serverID, group: group, addDevices: [], removeDevices: todo.map(\.device)
            ) {
                let still = try await present()
                if still.isEmpty { throw AlreadyDone() }
                return try await deps.mls.remove(members: still.map(\.identity), from: group)
            }
        } catch is AlreadyDone {
            return
        }
    }
}
