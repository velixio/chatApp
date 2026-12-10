import AppCore
import Foundation
import LocalStore
import SecureMessagingCore
import ServerKit

/// Raw-first inbox pipeline (Design 11, 12, 17).
///
/// Fetched items are stored in `inbox_raw` and acknowledged only after that write. Each raw item is then
/// processed in cursor order: the MLS result and its rows are written in one transaction that also marks
/// the payload hash processed and deletes the raw row. The process lock is held only around that step,
/// never across a network call.
public actor InboxProcessor {
    static let cursorKey = "inbox.cursor"
    static let pageSize = 100
    static let lockTimeout: Duration = .seconds(5)
    /// Failed drains of one Welcome (a possibly temporary error while planning its join) before it is parked.
    static let maxJoinTries = 5
    static let failPrefix = "inbox.fail."
    /// The modes a conversation row accepts. A Welcome labelled with anything else is parked, never guessed.
    static let knownModes: Set<String> = ["e2ee", "server_readable"]

    private let deps: MessagingDeps
    private let conversations: ConversationManager
    private let handler: IncomingHandler
    private var membership: Membership { Membership(deps: deps) }
    /// Device IDs whose notice is being shown right now (a second drain must not show it twice).
    private var noticesInFlight: Set<String> = []
    private let controls: ControlSender?
    private enum Section { case fetch, drain }
    private var syncPending = false
    private var streamEnded = false
    private var wake: CheckedContinuation<Void, Never>?
    private var beforeLock: (@Sendable (RawInboxRecord) async -> Void)?
    /// Welcomes that `mls.process` accepted but whose rows are not stored yet (retried without a second `process`).
    private var pendingJoins: [Int64: Incoming] = [:]
    /// Results of `mls.process` that another path (the call sealer) already obtained for a payload that is not its
    /// to handle, by payload hash. `process` uses them instead of calling `mls.process` a second time, which
    /// the engine would reject as a duplicate and leave the stored epoch behind.
    private var adopted: [Data: Incoming] = [:]
    /// Called for every new message from another account, after its rows are stored and outside the lock
    /// (the store starts the auto-download from here).
    private var onStored: (@Sendable (MessageRecord) async -> Void)?
    /// The server's account list of a group, fetched during the current drain for a message whose sender the stored
    /// list does not hold (one look serves every such message of the drain).
    private var groupLists: [String: Set<String>] = [:]
    /// `members` items seen during a drain: (conversation, the item's sender), reported after the drain.
    private var pendingMembers: [(conversationID: String, actor: String)] = []
    private let devicesChangedHook = DevicesChangedHook()
    private var onMembers: (@Sendable (String, String?) async -> Void)?
    private var held: Set<Section> = []
    private var waiters: [Section: [CheckedContinuation<Void, Never>]] = [:]

    /// - Parameter controls: sends one `delivered` receipt per conversation after each drain (lane B's `Outbox`).
    public init(
        deps: MessagingDeps, conversations: ConversationManager, handler: IncomingHandler, controls: ControlSender? = nil
    ) {
        self.deps = deps
        self.conversations = conversations
        self.handler = handler
        self.controls = controls
    }

    /// Called after a drain for every conversation that had a `members` item, outside the lock. It must not wait for the
    /// group sync itself (that sync may read the inbox): start it and return.
    public func setOnMembers(_ hook: (@Sendable (String, String?) async -> Void)?) { onMembers = hook }

    /// Called with the conversations (server IDs) of each stored `devices.changed` item, after the inbox is acknowledged.
    /// Such an item is never kept as a raw row, decrypted or shown. It must not wait for the reconcile: start it and return.
    /// Not isolated: the app sets it before the inbox starts.
    nonisolated public func setOnDevicesChanged(_ hook: (@Sendable ([String]) async -> Void)?) { devicesChangedHook.set(hook) }

    public func setOnStored(_ hook: (@Sendable (MessageRecord) async -> Void)?) { onStored = hook }

    /// Test hook: runs after the cheap pre-checks and before the process lock is taken.
    func setBeforeLockHook(_ hook: (@Sendable (RawInboxRecord) async -> Void)?) { beforeLock = hook }

    /// Hands over an MLS result that was produced outside the inbox pipeline (a commit, Welcome or non-call
    /// message that arrived on the call channel). The item itself still comes from the server inbox; when
    /// it is processed, this result is applied through the normal path (rows, epoch, device lines).
    func adopt(_ incoming: Incoming, forPayloadHash hash: Data) { adopted[hash] = incoming }

    // MARK: Sync

    /// Fetches the inbox from the stored cursor, stores and acknowledges it, then drains the raw rows.
    /// Returns the number of items fetched. `maxItems` stops fetching after that many (rounded up to a page).
    @discardableResult
    public func syncOnce(maxItems: Int = .max) async throws -> Int {
        await acquire(.fetch)
        var fetched = 0
        var failure: Error?
        let started = Date()
        do {
            fetched = try await fetch(maxItems: maxItems)
            AppEvent.log(.sync, "inbox", .ok, .n(fetched), .ms(since: started))
        } catch {
            failure = error
            AppEvent.log(.sync, "inbox", .fail, .ms(since: started), .err(error))
        }
        release(.fetch)
        // Items stored before a failure are still processed.
        await drainRaw()
        if let failure { throw failure }
        return fetched
    }

    private func fetch(maxItems: Int) async throws -> Int {
        var fetched = 0
        while fetched < maxItems {
            let after = try storedCursor()
            let page = try await deps.server.inbox(after: after, limit: Self.pageSize)
            guard let last = page.items.map(\.cursor).max() else { break }
            // `devices.changed` carries no ciphertext: it is not stored, only passed on once the page is acknowledged.
            let changed = page.items.filter { $0.kind == "devices.changed" }
            try deps.repo.insertRaw(page.items.filter { $0.kind != "devices.changed" }.map(Self.raw))
            // The server only accepts the report for items this device has not acknowledged yet, so it goes first.
            await reportReceived(page.items)
            try await deps.server.ackInbox(upTo: last)
            AppEvent.log(.sync, "ack", .ok, .n(page.items.count))
            try deps.repo.set(Self.cursorKey, Data(String(last).utf8))
            if let onDevicesChanged = devicesChangedHook.get(), !changed.isEmpty {
                let ids = Array(Set(changed.flatMap { $0.conversations ?? [$0.conversationID] })).sorted()
                await onDevicesChanged(ids)
            }
            fetched += page.items.count
            if !page.more { break }
        }
        return fetched
    }

    /// Runs until the stream ends: syncs on start, then after live items. A live item is only a hint.
    /// Frames can arrive out of cursor order and the stream spans reconnects, so the inbox is always read
    /// from the stored cursor, in order.
    ///
    /// A child task reads the stream and only sets a flag, so events that arrive during a sync are
    /// absorbed: any number of them cost one more sync.
    public func run(events: AsyncStream<ServerEvent>) async {
        syncPending = true  // the sync on start
        streamEnded = false
        let reader = Task {
            for await event in events {
                guard case .inbox = event else { continue }
                await self.signalEvent()
            }
            await self.signalEnd()
        }
        await withTaskCancellationHandler {
            while true {
                if syncPending {
                    syncPending = false
                    _ = try? await syncOnce()
                } else if streamEnded {
                    break
                } else {
                    // No suspension between the checks above and this registration, so no wake-up is lost.
                    await withCheckedContinuation { wake = $0 }
                }
            }
        } onCancel: {
            reader.cancel()
        }
    }

    private func signalEvent() {
        syncPending = true
        wake?.resume()
        wake = nil
    }

    private func signalEnd() {
        streamEnded = true
        wake?.resume()
        wake = nil
    }

    /// Tells the server which messages from other accounts this device now holds (the sender's delivered tick). Best
    /// effort: a failure never holds up the acknowledgement or the messages. No content, no MLS: a plain HTTPS call.
    /// For the notification extension: reads the inbox from the stored cursor and reports the `message` items from other
    /// accounts whose payload this device already processed (the push stored them). Nothing is stored, decrypted,
    /// acknowledged or sent; the foreground drain later fetches and acknowledges as usual. Best effort.
    public func reportStored() async {
        guard var after = try? storedCursor() else { return }
        for _ in 0..<5 {
            guard let page = try? await deps.server.inbox(after: after, limit: Self.pageSize),
                  let last = page.items.map(\.cursor).max() else { return }
            let held = page.items.filter { ((try? deps.repo.isProcessed(hash: PortableSHA256.hash($0.payload))) ?? false) }
            await reportReceived(held)
            if !page.more { return }
            after = last
        }
    }

    private func reportReceived(_ items: [InboxItem]) async {
        let held = items.compactMap { item -> (conversationID: String, seq: Int64)? in
            guard item.kind == "message", item.senderAccountID != deps.me.accountID, let seq = item.seq else { return nil }
            return (item.conversationID, seq)
        }
        var start = 0
        while start < held.count {
            let chunk = Array(held[start..<min(start + 100, held.count)])
            start += 100
            try? await deps.server.reportReceived(chunk)
        }
    }

    private func storedCursor() throws -> Int64? {
        guard let data = try deps.repo.get(Self.cursorKey), let text = String(data: data, encoding: .utf8) else { return nil }
        return Int64(text)
    }

    private static func raw(_ item: InboxItem) -> RawInboxRecord {
        RawInboxRecord(
            cursor: item.cursor, kind: item.kind, conversationID: item.conversationID, seq: item.seq, epoch: item.epoch,
            senderAccount: item.senderAccountID, senderDevice: item.senderDeviceID, payload: item.payload, sentAt: item.sentAt)
    }

    // MARK: Drain

    private enum Step {
        case done
        /// Not processed and not dropped: a lock timeout, a busy engine, a failed database write or a network
        /// error. The raw row stays and the next drain tries again.
        case stop
        /// Not processed because this item has to wait (say, for the device list), while items of other conversations may go on.
        case hold
    }

    /// Processes the raw rows in cursor order. Stops at the first row that cannot be handled for a
    /// temporary reason, so no later row is processed before it.
    public func drainRaw() async {
        await acquire(.drain)
        groupLists = [:]
        var newMessages: [String: [String]] = [:]
        var storedFromOthers: [MessageRecord] = []
        // A held conversation keeps its items (and their order) for the next drain; the rest of the inbox goes on. Paging moves
        // past what is held, so a held item is looked at once per drain.
        var held: Set<String> = []
        var after: Int64 = 0
        scan: while let items = try? deps.repo.rawItems(limit: Self.pageSize, after: after), !items.isEmpty {
            for raw in items {
                if held.contains(raw.conversationID) { after = max(after, raw.cursor); continue }
                let (step, applied) = await process(raw)
                if step == .stop { break scan }
                if step == .hold {
                    held.insert(raw.conversationID)
                    after = max(after, raw.cursor)
                    continue
                }
                if case .stored(let message)? = applied, message.senderAccount != deps.me.accountID, !message.undecryptable {
                    newMessages[message.chatID, default: []].append(message.id)
                    AppEvent.log(.receive, "stored", .ok, .messageID(message.id))
                    // Nothing is fetched on behalf of a blocked member of a group.
                    if !(ChatID.isGroup(message.chatID) && ((try? deps.repo.isBlocked(message.senderAccount)) ?? false)) {
                        storedFromOthers.append(message)
                    }
                }
            }
        }
        release(.drain)
        if let onStored { for message in storedFromOthers { await onStored(message) } }
        let membersSeen = pendingMembers
        pendingMembers = []
        if let onMembers {
            var last: [String: String] = [:]
            for event in membersSeen { last[event.conversationID] = event.actor }
            for id in last.keys.sorted() { await onMembers(id, last[id]) }
        }
        // Messages the notification extension stored: it never sends, so their receipts go out now.
        let pendingReceipts = ((try? deps.repo.entries(prefix: NotificationProcessor.receiptPendingPrefix)) ?? [:])
            .filter { !$0.value.isEmpty }
        var pendingByChat: [String: [String]] = [:]
        for (key, value) in pendingReceipts.sorted(by: { $0.key < $1.key }) {
            let id = String(key.dropFirst(NotificationProcessor.receiptPendingPrefix.count))
            pendingByChat[String(decoding: value, as: UTF8.self), default: []].append(id)
        }
        for (chatID, ids) in pendingByChat { newMessages[chatID, default: []].append(contentsOf: ids) }
        if controls == nil {
            // No way to send from here (the notification extension): leave the receipts for the app.
            for (chatID, ids) in newMessages { for id in ids { try? deps.repo.set(NotificationProcessor.receiptPendingPrefix + id, Data(chatID.utf8)) } }
        }
        // Network calls (device names, receipts) go after the lock and the gate are released.
        await noticeOwnDevices()
        if let controls {
            for (chatID, ids) in newMessages.sorted(by: { $0.key < $1.key }) {
                // Best effort: a lost delivered receipt only delays the tick.
                do {
                    try await controls.sendControl(.receipt(.delivered, ids: ids), chatID: chatID)
                    // Sent: the extension's markers for this chat are done. A failed send keeps them for the next drain.
                    for id in pendingByChat[chatID] ?? [] {
                        try? deps.repo.set(NotificationProcessor.receiptPendingPrefix + id, Data())
                    }
                } catch {}
            }
        }
    }

    // MARK: New own devices (Design 19)

    static func noticeKey(_ deviceID: String) -> String { "notified.device.\(deviceID)" }

    /// One "New device added" notice per device ID, ever. The apply transaction wrote a pending marker
    /// (`notice.pending.<id>`) per new own device, so every drain posts all pending notices, also ones whose
    /// first attempt was cut short. The name comes from `GET /v1/devices`; when that fails the marker stays and
    /// the next drain tries again. A device the server no longer lists gets "A new device". The pending
    /// marker is cleared after the notice and the `notified.device.<id>` marker, so a kill in between repeats
    /// the notice rather than losing it.
    private func noticeOwnDevices() async {
        let pending = ((try? deps.repo.entries(prefix: IncomingHandler.pendingNoticePrefix)) ?? [:])
            .filter { !$0.value.isEmpty }
            .map { String($0.key.dropFirst(IncomingHandler.pendingNoticePrefix.count)) }.sorted()
        // Claiming happens without a suspension point, so two drains cannot both claim an ID.
        let todo = pending.filter { noticesInFlight.insert($0).inserted }
        guard !todo.isEmpty else { return }
        defer { for id in todo { noticesInFlight.remove(id) } }
        let devices: [Device]
        do { devices = try await deps.server.devices() } catch { return }
        for id in todo {
            if let done = try? deps.repo.get(Self.noticeKey(id)), !done.isEmpty {
                try? deps.repo.set(IncomingHandler.pendingNoticeKey(id), Data())
                continue
            }
            let name = devices.first { $0.id == id }?.name ?? ""
            await deps.notifier.ownDeviceAdded(deviceID: id, name: name.isEmpty ? "A new device" : name)
            try? deps.repo.set(Self.noticeKey(id), Data([1]))
            try? deps.repo.set(IncomingHandler.pendingNoticeKey(id), Data())
        }
    }

    private func process(_ raw: RawInboxRecord) async -> (Step, AppliedResult?) {
        let repo = deps.repo
        do {
            // A `members` item has an empty payload: nothing to decrypt, and the payload hash is the same for every one,
            // so it must never reach the processed-payload check. The group sync task acts on it.
            if raw.kind == "members" {
                try repo.deleteRaw(cursor: raw.cursor)
                pendingMembers.append((raw.conversationID, raw.senderAccount))
                return (.done, nil)
            }
            // The server's "delivered" item: the recipient account holds a message I sent. It is never decrypted or shown.
            if raw.kind == "delivered" {
                try repo.transaction {
                    try applyDelivered(raw, db: repo)
                    try repo.deleteRaw(cursor: raw.cursor)
                }
                return (.done, nil)
            }
            // Any other kind this build does not know (a newer server's) is dropped, never shown as undecryptable.
            if !Self.knownKinds.contains(raw.kind) {
                try repo.deleteRaw(cursor: raw.cursor)
                return (.done, nil)
            }
            // A group I was removed from or left: nothing more of it is read, so no late or replayed commit or message can
            // show anything. Only a Welcome (a new add) gets through.
            if raw.kind != "welcome", try repo.chat(id: "g:" + raw.conversationID)?.myState ?? "member" != "member" {
                try repo.deleteRaw(cursor: raw.cursor)
                return (.done, nil)
            }
            let hash = PortableSHA256.hash(raw.payload)
            if try repo.isProcessed(hash: hash) {
                try repo.deleteRaw(cursor: raw.cursor)
                AppEvent.log(.receive, "duplicate", .ok, .kind("processed"))
                return (.done, nil)
            }
            if try handler.isEchoedOwnCommit(raw, db: repo) {
                try repo.transaction {
                    try repo.markProcessed(hash: hash)
                    try repo.deleteRaw(cursor: raw.cursor)
                }
                return (.done, nil)
            }

            // A Welcome needs the server's mode. Fetch it before the lock; a Welcome that is not processed
            // yet can be retried, one that is processed cannot.
            var serverMode: String?
            var serverInfo: NewConversation?
            if raw.kind == "welcome" {
                do {
                    let info = try await deps.server.conversation(id: raw.conversationID)
                    serverInfo = info
                    serverMode = info.mode
                } catch {
                    if (400..<500).contains(error.status), error.status != 408, error.status != 429 {
                        // The server will never answer for this conversation (someone who added and then removed me, say):
                        // the Welcome is parked and nothing is made for the sender, no chat and no placeholder.
                        try repo.transaction {
                            try handler.park(raw, reason: "welcome_lookup_\(error.status)", db: repo)
                            try repo.markProcessed(hash: hash)
                            try repo.deleteRaw(cursor: raw.cursor)
                        }
                        return (.done, nil)
                    }
                    return (.stop, nil)
                }
                // A value outside the allowed set would fail the conversation write on every retry: never guess.
                // Kept and logged, not processed (the owner decides what a newer mode should do).
                if let mode = serverMode, !Self.knownModes.contains(mode) {
                    try repo.transaction {
                        try handler.park(raw, reason: "unknown_mode", db: repo)
                        try repo.markProcessed(hash: hash)
                        try repo.deleteRaw(cursor: raw.cursor)
                    }
                    return (.done, nil)
                }
            }

            // A Welcome for a group is judged on the server's list alone: one that does not name this account, or whose
            // list cannot be used, is parked (kept, no chat, no placeholder) and never joined. The kind is the server's.
            let isGroupWelcome = serverInfo?.kind == "group"
            if let info = serverInfo, isGroupWelcome, let reason = ConversationManager.groupJoinRefusal(info, me: deps.me.accountID) {
                try repo.transaction {
                    try handler.park(raw, reason: reason, db: repo)
                    try repo.markProcessed(hash: hash)
                    try repo.deleteRaw(cursor: raw.cursor)
                }
                return (.done, nil)
            }

            // A group message from an account the stored list does not hold: look at the server's list before the lock.
            var knownGroupAccounts: Set<String> = []
            if raw.kind == "message" {
                switch await lookAtGroupList(for: raw) {
                case .notNeeded: break
                case .fetched(let accounts): knownGroupAccounts = accounts
                case .retryLater: return (.stop, nil)
                }
            }

            // A message that the server says came from one of my own devices, which is not on the device list I have: read the list
            // once now (before the lock; the item is not processed yet, so it can still wait). A failed read leaves the item for
            // the next drain, at most `maxOwnDeviceTries` times; after that it is processed and its sender stays unverified
            // (content only, no action on my data: `IncomingHandler`).
            var ownDeviceListUnreadable = false
            if raw.kind == "message", raw.senderAccount == deps.me.accountID, raw.senderDevice != deps.me.deviceID,
               !raw.senderDevice.isEmpty, !OwnDevices.isListed(raw.senderDevice, repo: repo) {
                // A list read a moment ago may be older than this device (linked after that read): the item is not judged
                // against it. It waits (only its conversation) until the throttle window has passed and the list is read again.
                if OwnDevices.refreshedRecently(repo: repo, now: deps.now()) { return (.hold, nil) }
                let key = Self.ownDeviceTryPrefix + String(raw.cursor)
                do {
                    let ids = Set(try await deps.server.devices().map(\.id))
                    // A list that does not name this device is not a list to go by.
                    guard ids.contains(deps.me.deviceID) else { throw OwnDeviceListUnusable() }
                    try OwnDevices.store(Array(ids), repo: repo, now: deps.now())
                    try? repo.set(key, Data())
                } catch {
                    let tries = (try? repo.get(key)).flatMap { String(data: $0, encoding: .utf8) }.flatMap(Int.init) ?? 0
                    if tries + 1 < Self.maxOwnDeviceTries {
                        try repo.set(key, Data(String(tries + 1).utf8))
                        return (.hold, nil)
                    }
                    try? repo.set(key, Data())
                    ownDeviceListUnreadable = true
                }
            }

            let listUnreadable = ownDeviceListUnreadable
            await beforeLock?(raw)
            let applied = try await deps.lock.withAsyncLock(timeout: Self.lockTimeout) { () async throws -> AppliedResult? in
                // Another process (the notification extension) may have handled this payload since the check
                // above, so look again under the lock (Design 11).
                if try repo.isProcessed(hash: hash) {
                    pendingJoins[raw.cursor] = nil
                    try repo.deleteRaw(cursor: raw.cursor)
                    AppEvent.log(.receive, "duplicate", .ok, .kind("processed"))
                    return nil
                }
                if try handler.isEchoedOwnCommit(raw, db: repo) {
                    pendingJoins[raw.cursor] = nil
                    try repo.transaction {
                        try repo.markProcessed(hash: hash)
                        try repo.deleteRaw(cursor: raw.cursor)
                    }
                    return nil
                }
                let incoming: Incoming
                if let accepted = pendingJoins[raw.cursor] ?? adopted[hash] {
                    incoming = accepted
                } else {
                    do {
                        incoming = try await deps.mls.process(raw.payload)
                        AppEvent.log(.receive, "decrypt", .ok, .kind(raw.kind == "message" ? "message" : "handshake"))
                    } catch MLSError.busy {
                        AppEvent.log(.receive, "decrypt", .retry, .reason("engine_busy"))
                        throw MLSError.busy
                    } catch MLSError.storage(let reason) {
                        AppEvent.log(.receive, "decrypt", .retry, .reason("storage"))
                        throw MLSError.storage(reason)  // possibly temporary (disk): retry later
                    } catch MLSError.duplicate where raw.kind == "commit" && commitIsOlderThanStoredEpoch(raw, repo: repo) {
                        // The engine has moved past this commit already (applied before, or an echo after it merged): it is applied,
                        // not undecryptable. A commit at the stored epoch itself is not this case (my pending commit was lost):
                        // that, and framing that cannot be read, go on as before this branch (the generic catch below).
                        AppEvent.log(.receive, "decrypt", .ok, .reason("commit_duplicate"))
                        try repo.transaction {
                            try repo.markProcessed(hash: hash)
                            try repo.deleteRaw(cursor: raw.cursor)
                        }
                        return nil
                    } catch {
                        if case MLSError.duplicate = error, raw.kind == "commit" {
                            let stored = (try? NotificationProcessor.framing(in: raw.payload).flatMap {
                                try repo.conversation(groupID: $0.group)?.epoch
                            }) ?? nil
                            AppEvent.log(.receive, "decrypt", .fail, .reason("commit_duplicate_current"),
                                .from(NotificationProcessor.framing(in: raw.payload).map { Int(clamping: $0.epoch) } ?? -1),
                                .to(Int(clamping: stored ?? -1)))
                        }
                        AppEvent.log(.receive, "decrypt", .fail, .kind(raw.kind == "message" ? "message" : "handshake"), .err(error))
                        if raw.kind == "commit" { AppEvent.log(.crypto, "commit", .fail, .err(error)) }
                        // Anything else the engine rejects is permanent for this payload.
                        try repo.transaction {
                            try placeholderOrPark(raw, reason: "mls_error", group: isGroupWelcome)
                            try repo.markProcessed(hash: hash)
                            try repo.deleteRaw(cursor: raw.cursor)
                        }
                        return nil
                    }
                }
                if case .joined(let group, _) = incoming {
                    // The Welcome counts as processed only together with its conversation row. Never guess the mode
                    // (Design 18): a Welcome the server labelled otherwise has no server mode.
                    // A failure that will not go away (`isPermanentJoinFailure`) must not hold up every other chat:
                    // the item is parked with a "couldn't open this chat" placeholder and the queue moves on.
                    // Anything else may be temporary: the raw row stays, the accepted result is kept, and the next
                    // drain retries, at most `maxJoinTries` times in all (the count is stored, so it survives a
                    // restart); then it is parked like a permanent failure.
                    pendingJoins[raw.cursor] = incoming
                    var failure: String? = serverMode == nil ? "not_welcome" : nil
                    var plan: ConversationManager.JoinPlan?
                    if let serverMode {
                        do {
                            plan = try await conversations.planJoin(
                                group: group, serverConversationID: raw.conversationID, serverMode: serverMode,
                                info: serverInfo, adder: raw.senderAccount)
                        } catch {
                            let name = Self.failureName(error)
                            AppEvent.log(.crypto, "group_join", .fail, .err(error))
                            if Self.isPermanentJoinFailure(error) {
                                failure = name
                            } else {
                                let tries = try failCount(raw.cursor) + 1
                                if tries < Self.maxJoinTries {
                                    try repo.set(failKey(raw.cursor), Data(String(tries).utf8))
                                    throw error
                                }
                                failure = "retries_exhausted:\(name)"
                            }
                        }
                    }
                    let failed = try failCount(raw.cursor) != 0
                    let result = try repo.transaction { () -> AppliedResult? in
                        try repo.markProcessed(hash: hash)
                        try repo.deleteRaw(cursor: raw.cursor)
                        if failed { try repo.set(failKey(raw.cursor), Data()) }
                        guard let plan else {
                            try handler.park(raw, reason: "join_failed:\(failure ?? "error")", db: repo)
                            // A group has no one person to show the failure in: nothing is made for the sender.
                            if !isGroupWelcome { try handler.storeJoinFailed(for: raw, db: repo) }
                            return nil
                        }
                        try plan.store(in: repo)
                        AppEvent.log(.crypto, "group_join", .ok)
                        return try handler.apply(incoming, raw: raw, db: repo, memberKeys: plan.keys)
                    }
                    pendingJoins[raw.cursor] = nil
                    return result
                }
                // The group's members after a commit (under the lock, before the transaction). The MLS state has
                // advanced, so the item must not be processed again: a failure flags the conversation instead.
                var keys: [MemberKey]?, unreadable = false
                if case .commit(let group, _, false) = incoming {
                    do { keys = try await membership.keys(of: group) } catch { unreadable = true }
                }
                let committed = try repo.transaction {
                    if unreadable {
                        // The conversation of the group the commit belongs to, not the one the server named.
                        var target = raw.conversationID
                        if case .commit(let group, _, _) = incoming, let bound = try repo.conversation(groupID: group.raw) { target = bound.serverID }
                        try Membership.markUnreadable(conversationID: target, db: repo)
                    }
                    let result = try handler.apply(
                        incoming, raw: raw, db: repo, memberKeys: keys, knownGroupAccounts: knownGroupAccounts,
                        ownDeviceListUnreadable: listUnreadable)
                    try repo.markProcessed(hash: hash)
                    try repo.deleteRaw(cursor: raw.cursor)
                    return result
                }
                if raw.kind == "commit" { AppEvent.log(.crypto, "commit", .ok, .reason(unreadable ? "members_unreadable" : "applied")) }
                return committed
            }
            adopted[hash] = nil
            return (.done, applied)
        } catch {
            return (.stop, nil)
        }
    }

    private struct OwnDeviceListUnusable: Error {}

    /// True only when the commit's framing is readable and its epoch is older than the stored epoch of its conversation.
    private func commitIsOlderThanStoredEpoch(_ raw: RawInboxRecord, repo: Repository) -> Bool {
        guard let framing = NotificationProcessor.framing(in: raw.payload), framing.isCommit,
              let conversation = try? repo.conversation(groupID: framing.group) else { return false }
        return Int64(clamping: framing.epoch) < conversation.epoch
    }
    static let ownDeviceTryPrefix = "ownDevice.refreshTries."
    static let maxOwnDeviceTries = 3

    static let knownKinds: Set<String> = ["message", "commit", "welcome", "members", "delivered"]

    private struct DeliveredPayload: Decodable { let clientMsgID: String? }

    /// A "delivered" item names a message of mine by conversation and seq (`senderAccountID` is the recipient account).
    /// The payload's `clientMsgID` is the fallback. A one-to-one message gets the status (never lowering read); in a
    /// group the member's delivered receipt is kept on its own, as for an encrypted receipt.
    private func applyDelivered(_ raw: RawInboxRecord, db: Repository) throws {
        let recipient = raw.senderAccount
        guard !recipient.isEmpty, recipient != deps.me.accountID else { return }
        var id: String?
        if let seq = raw.seq { id = try db.messageID(conversationID: raw.conversationID, seq: seq) }
        if id == nil, let client = (try? JSONDecoder().decode(DeliveredPayload.self, from: raw.payload))?.clientMsgID, !client.isEmpty {
            id = client
        }
        guard let id, let message = try db.message(id: id), message.senderAccount == deps.me.accountID,
              try db.conversation(serverID: raw.conversationID)?.chatID == message.chatID
        else { return }
        if ChatID.isGroup(message.chatID) {
            try db.addReceipt(messageID: id, accountID: recipient, kind: "delivered", at: deps.now())
        } else {
            try db.updateStatus(ids: [id], to: "delivered")
        }
    }

    private enum GroupLook { case notNeeded, fetched(Set<String>), retryLater }

    /// For a message in a group whose item sender (as the server reports it) is not in the stored list: the accounts the
    /// server's list names now, fetched once per drain. A 4xx answer (the server will not say, say because this account is
    /// no longer in the group) gives an empty list; a temporary failure leaves the item for the next drain. Nothing is
    /// stored here: the member list is changed only by the group sync.
    private func lookAtGroupList(for raw: RawInboxRecord) async -> GroupLook {
        // The conversation of the group in the message's own framing; the server's label only when the framing cannot be read.
        let byGroup = NotificationProcessor.framing(in: raw.payload).flatMap { try? deps.repo.conversation(groupID: $0.group) } ?? nil
        guard let conversation = byGroup ?? ((try? deps.repo.conversation(serverID: raw.conversationID)) ?? nil),
              ChatID.isGroup(conversation.chatID) else { return .notNeeded }
        let stored = (try? deps.repo.groupMembers(chatID: conversation.chatID)) ?? []
        if stored.contains(where: { $0.accountID == raw.senderAccount }) { return .notNeeded }
        if let cached = groupLists[conversation.serverID] { return .fetched(cached) }
        do {
            let info = try await deps.server.conversation(id: conversation.serverID)
            let accounts = info.members.count <= GroupLimits.maxMembers ? Set(info.members.map(\.account)) : []
            groupLists[conversation.serverID] = accounts
            return .fetched(accounts)
        } catch {
            guard (400..<500).contains(error.status), error.status != 408, error.status != 429 else { return .retryLater }
            groupLists[conversation.serverID] = []
            return .fetched([])
        }
    }

    /// A Welcome that cannot be joined is parked, and a one-to-one one also gets a `joinFailed` placeholder, so the user
    /// sees the chat the peer believes exists; a group Welcome is only parked. Any other item gets an undecryptable placeholder in its conversation, or is parked when
    /// that conversation is not known. Runs inside the caller's transaction.
    private func placeholderOrPark(_ raw: RawInboxRecord, reason: String, group: Bool = false) throws {
        if raw.kind == "welcome" {
            try handler.park(raw, reason: reason, db: deps.repo)
            if !group { try handler.storeJoinFailed(for: raw, db: deps.repo) }
            return
        }
        if try !handler.storePlaceholder(for: raw, db: deps.repo) { try handler.park(raw, reason: reason, db: deps.repo) }
    }

    private func failKey(_ cursor: Int64) -> String { Self.failPrefix + String(cursor) }

    private func failCount(_ cursor: Int64) throws -> Int {
        guard let data = try deps.repo.get(failKey(cursor)), let text = String(data: data, encoding: .utf8) else { return 0 }
        return Int(text) ?? 0
    }

    /// The `planJoin` failures retrying cannot fix: no peer, a server ID bound to another group, and anything the
    /// engine rejects (unreadable credentials included) except a storage error or a busy engine. Everything else
    /// (a database error, an unknown error) is treated as temporary.
    static func isPermanentJoinFailure(_ error: Error) -> Bool {
        switch error {
        case SyncError.noPeer, SyncError.conversationRebound, SyncError.notInGroup: return true
        case MLSError.storage, MLSError.busy: return false
        case is MLSError: return true
        default: return false
        }
    }

    /// A short name for the log and the parked reason: the error's case, never its associated text.
    static func failureName(_ error: Error) -> String {
        let text = String(describing: error)
        let name = text.prefix { $0.isLetter || $0.isNumber || $0 == "_" }
        return name.isEmpty ? "error" : String(name)
    }

    // MARK: Mutual exclusion

    /// A first-in-first-out async mutex per section. Actors are reentrant, so a second `syncOnce` or
    /// `drainRaw` could otherwise interleave at an `await` and process a row twice.
    private func acquire(_ section: Section) async {
        if !held.contains(section) {
            held.insert(section)
            return
        }
        await withCheckedContinuation { waiters[section, default: []].append($0) }
    }

    private func release(_ section: Section) {
        if var queue = waiters[section], !queue.isEmpty {
            let next = queue.removeFirst()
            waiters[section] = queue
            next.resume()  // the section passes straight to the next waiter
        } else {
            held.remove(section)
        }
    }
}

extension InboxProcessor: InboxSyncing {}

/// The `devices.changed` hook behind a lock, so it can be set without waiting for the processor.
private final class DevicesChangedHook: @unchecked Sendable {
    private let lock = NSLock()
    private var hook: (@Sendable ([String]) async -> Void)?
    func set(_ new: (@Sendable ([String]) async -> Void)?) { lock.withLock { hook = new } }
    func get() -> (@Sendable ([String]) async -> Void)? { lock.withLock { hook } }
}
