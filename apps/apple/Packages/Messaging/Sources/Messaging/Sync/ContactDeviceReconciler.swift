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
    private var rerun: Set<String> = []
    private let callTimeout: Duration
    private var lastSendTrigger: [String: Date] = [:]

    /// The group already has (or already lacks) the devices by the time a commit is rebuilt: another device did it.
    private struct AlreadyDone: Error {}

    public init(
        deps: MessagingDeps, conversations: ConversationManager,
        delay: @escaping @Sendable () -> Duration = { .milliseconds(Int.random(in: 0...3000)) },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        callTimeout: Duration = .milliseconds(1500)
    ) {
        self.callTimeout = callTimeout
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
            do { try await reconcile(serverID: record.serverID) } catch {
                // A conversation the server no longer shows me (404) or refuses (403) is not worth another run.
                if let e = error as? ServerError, e.status == 403 || e.status == 404 { continue }
                failed = true
            }
        }
        if !failed {
            try? deps.repo.set(Self.lastAllKey, Data(String(Int64((now.timeIntervalSince1970 * 1000).rounded())).utf8))
        }
    }

    /// Before a call to `contactID`: their conversation is brought in line at once (no random wait), so the ring,
    /// sealed with its keys, can be opened on every active device. Never throws: a call is not blocked by this.
    /// It takes at most `callTimeout` (the work then goes on in the background), starts at once without joining a run that
    /// is in its random wait, and leaves the mode announcement to the next send (the marker is set).
    public func beforeCall(with contactID: String) async {
        guard !ChatID.isGroup(contactID), let record = try? deps.repo.preferredConversation(chatID: contactID) else { return }
        let serverID = record.serverID
        let work = Task { try? await self.run(serverID: serverID, randomWait: false, announce: false) }
        let timeout = callTimeout
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await work.value }
            group.addTask { try? await Task.sleep(for: timeout) }
            await group.next()
            group.cancelAll()   // stops waiting only; `work` is its own task and carries on
        }
    }

    // MARK: Reconcile

    /// Brings one conversation in line. One run per conversation at a time: a second call waits for the first.
    /// A call that arrives while a run is going waits for it and sets a flag, so the run goes once more (the running one
    /// may be past its fetch and not see the new device).
    public func reconcile(serverID: String, randomWait: Bool = true) async throws {
        if let task = running[serverID] {
            rerun.insert(serverID)
            return try await task.value
        }
        defer { running[serverID] = nil }
        var failure: Error?
        repeat {
            rerun.remove(serverID)
            let task = Task { try await self.run(serverID: serverID, randomWait: randomWait, announce: true) }
            running[serverID] = task
            do { try await task.value; failure = nil } catch { failure = error }
        } while rerun.contains(serverID)
        if let failure { throw failure }
    }

    private func run(serverID: String, randomWait: Bool, announce: Bool) async throws {
        guard let record = try deps.repo.conversation(serverID: serverID), record.active else { return }
        let group = GroupID(raw: record.groupID)
        let me = "\(deps.me.accountID)/\(deps.me.deviceID)"
        let members = try await deps.mls.members(of: group)
        guard members.contains(me) else { return }   // not in the group: cannot commit
        var info = try await deps.server.conversation(id: serverID)
        // A leaf whose identity is not `<account>/<device>` is removable like a stale device (it is in no device list).
        let hasInvalid = members.contains { !MLSIdentity.isValid($0) }
        guard !Self.work(info, me: deps.me.deviceID).missing.isEmpty || !Self.work(info, me: deps.me.deviceID).stale.isEmpty || hasInvalid else {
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
            do { try await add(missing, info: info, record: record, announce: announce) } catch { failure = error }
        }
        if !stale.isEmpty || hasInvalid {
            do { try await remove(stale, record: record) } catch { failure = failure ?? error }
        }
        if isGroup { await conversations.releaseGroup() }
        if let failure { throw failure }
    }

    private static func work(_ info: NewConversation, me: String) -> (missing: [String], stale: [String]) {
        (Array(Set(info.missingDevices).subtracting([me])).sorted(), Array(Set(info.staleDevices).subtracting([me])).sorted())
    }

    private func add(_ missing: [String], info: NewConversation, record: ConversationRecord, announce: Bool) async throws {
        let deps = self.deps
        let group = GroupID(raw: record.groupID)
        let serverID = record.serverID
        @Sendable func stillMissing() async throws -> [String] {
            let present = Set(try await Membership.members(of: group, conversationID: serverID, mls: deps.mls, db: deps.repo)
                .compactMap(MLSIdentity.device(of:)))
            return missing.filter { !present.contains($0) }
        }
        let todo = try await stillMissing()
        if todo.isEmpty { return }

        // A group lists its accounts; a direct chat is the peer and me. The claim names the devices, so an account
        // that owns none of them answers with nothing.
        // My own devices are left to `DeviceSync` (its two-lists-ten-minutes rule), so my account is never claimed from.
        let accounts = (info.kind == "group" ? info.members.map(\.account) : [record.chatID]).filter { $0 != deps.me.accountID }
        var claimed: [ClaimedKeyPackage] = []
        var claimedFor: [(account: String, device: String)] = []
        for account in accounts {
            // A device whose last KeyPackage gave another leaf is left alone for `AddSkipList.skipFor`.
            let remaining = todo.filter { id in
                !claimed.contains { $0.deviceID == id }
                    && !AddSkipList.isSkipped(account: account, device: id, repo: deps.repo, now: deps.now())
            }
            if remaining.isEmpty { break }
            do {
                let list = try await deps.server.claimKeyPackages(accountID: account, deviceIDs: remaining)
                    .filter { remaining.contains($0.deviceID) }
                claimed += list
                claimedFor += list.map { (account, $0.deviceID) }
            } catch {
                guard error.status == 404 || error.status == 403 else { throw error }   // blocked or gone: skip this account
            }
        }
        // No KeyPackage: skipped, tried again at the next trigger.
        guard !claimed.isEmpty else { return }

        let attempt = AddAttempt()
        do {
            // The posted device list is the one of the commit built last (fewer after a stale epoch).
            _ = try await conversations.postCommitWithRetry(serverID: serverID, group: group) {
                let still = try await stillMissing()
                let use = claimed.filter { still.contains($0.deviceID) }
                if use.isEmpty { throw AlreadyDone() }
                attempt.record(
                    before: Set(try await Membership.members(of: group, conversationID: serverID, mls: deps.mls, db: deps.repo)),
                    used: claimedFor.filter { pair in use.contains { $0.deviceID == pair.device } })
                return (try await deps.mls.add(keyPackages: use.map(\.keyPackage), to: group), use.map(\.deviceID), [])
            }
        } catch is AlreadyDone {
            return
        }
        // A leaf that is not the device claimed for is taken out again, and that device is not claimed again for a day.
        try await conversations.verifyAdded(group: group, serverID: serverID, attempt: attempt)

        // The committer sends the mode again so the new device learns it (Design 18); the marker retries a failed send.
        guard let fresh = try deps.repo.conversation(serverID: serverID), fresh.innerMode != nil else { return }
        try deps.repo.set(await conversations.pendingKey(serverID), Data([1]))
        try deps.repo.set(await conversations.sealedModeKey(serverID), Data())
        if announce { try await conversations.announceMode(fresh) }
    }

    private func remove(_ stale: [String], record: ConversationRecord) async throws {
        let deps = self.deps
        let group = GroupID(raw: record.groupID)
        let serverID = record.serverID
        @Sendable func present() async throws -> [(identity: String, device: String?)] {
            try await Membership.members(of: group, conversationID: serverID, mls: deps.mls, db: deps.repo).compactMap { identity in
                // An identity that does not parse is removed too (no device ID to report); a parsed one only when stale.
                guard let parsed = MLSIdentity.parse(identity) else { return (identity, nil) }
                guard parsed.account != deps.me.accountID, stale.contains(parsed.device) else { return nil }
                return (identity, parsed.device)
            }
        }
        let todo = try await present()
        if todo.isEmpty { return }
        do {
            _ = try await conversations.postCommitWithRetry(serverID: serverID, group: group) {
                let still = try await present()
                if still.isEmpty { throw AlreadyDone() }
                return (try await deps.mls.remove(members: still.map(\.identity), from: group), [], still.compactMap(\.device))
            }
        } catch is AlreadyDone {
            return
        }
    }
}
