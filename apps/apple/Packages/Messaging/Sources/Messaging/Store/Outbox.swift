import AppCore
import Foundation
import LocalStore
import SecureMessagingCore
import ServerKit
#if canImport(os)
import os
#endif

/// Sends content that is not stored locally (receipts). Lane A's inbox processor uses it.
/// Why a send did not happen.
public enum OutboxError: Error, Equatable, Sendable {
    /// A network or server problem; trying again later may work.
    case retryable
    /// The server says the account is suspended. Like `retryable`, but waiting costs no attempt and never fails the message.
    case suspended
    /// `inner_mode` is not known yet and the server is server-readable (Design 18).
    case waitingForMode
    /// The conversation's pinned mode and the server's mode disagree so that sending must stop.
    case modeMismatch
    /// The server refused the message with this error code.
    case rejected(String)
    /// The escrow copy could not be made.
    case escrowFailed
    /// A group this account was removed from or left: it is read-only, nothing is sent into it.
    case readOnlyGroup
}

extension OutboxError: LogCodedError {
    public var logCode: LogServerCode {
        if case .rejected(let code) = self { return LogServerCode("rejected_" + code) }
        switch self {
        case .retryable: return LogServerCode("retryable")
        case .suspended: return LogServerCode("suspended")
        case .waitingForMode: return LogServerCode("waiting_for_mode")
        case .modeMismatch: return LogServerCode("mode_mismatch")
        case .escrowFailed: return LogServerCode("escrow_failed")
        case .readOnlyGroup: return LogServerCode("read_only_group")
        case .rejected: return LogServerCode("rejected")
        }
    }
}

/// The send queue (Design 3, 6, 18): one outbox row per stored message, retried with backoff.
/// A queued row is encrypted once per epoch: the ciphertext, its conversation and its epoch are kept on the row,
/// and a retry posts the same bytes with the envelope ID as `clientMsgID` (the server deduplicates by it). Every
/// MLS encrypt advances the sender's generation and a receiver can skip only 1,024 of them, so an offline device
/// must not encrypt on every attempt. When the epoch (or conversation) changed, the kept bytes are dropped and
/// the message is encrypted again. Never logs message content, only IDs.
///
/// Public API for other lanes:
/// - `send(_:in:)`: the one escrow-aware send (Design 18 table, seal, POST, one stale-epoch retry, one
///   mode refresh). It throws `OutboxError` on any failure. Lane A's `announceMode` uses it.
/// - `sendControl(_:chatID:)`: a non-stored message through the preferred conversation; throws.
/// - `EscrowKeyProvider` and `Escrow.seal` / `Escrow.plaintext` are the shared sealing pieces.
public actor Outbox: ControlSender {
    private let deps: MessagingDeps
    private let conversations: ConversationManaging
    private let keys: EscrowKeyProvider
    /// The Read receipts switch, asked when a read receipt is queued or about to be sent. `LiveChatStore`
    /// reads it too, so one switch governs sending and showing.
    public nonisolated let readReceiptsEnabled: @Sendable () -> Bool
    private var flushing = false
    /// Told the conversation (server ID) and the devices a send reply named as missing; the app wires it to
    /// `ContactDeviceReconciler.sendReportedMissing`. It must not block: the send has already succeeded.
    private let onMissingDevices: @Sendable (String, [String]) -> Void
    /// True for the error of a suspended account (`ServerError.suspended`).
    static func isSuspended(_ error: Error) -> Bool { (error as? ServerError)?.code == ServerError.suspended.code }

    /// - Parameter readReceiptsEnabled: the Read receipts switch. Required (no default), so that wiring
    ///   cannot forget it. A read receipt found in the queue while it is off is dropped, not held.
    public init(
        deps: MessagingDeps, conversations: ConversationManaging, keys: EscrowKeyProvider? = nil,
        readReceiptsEnabled: @escaping @Sendable () -> Bool,
        onMissingDevices: @escaping @Sendable (String, [String]) -> Void = { _, _ in }
    ) {
        self.onMissingDevices = onMissingDevices
        self.deps = deps
        self.conversations = conversations
        self.keys = keys ?? EscrowKeyProvider(server: deps.server)
        self.readReceiptsEnabled = readReceiptsEnabled
    }

    // MARK: - Queue

    /// Stores the message as `sending` and adds its outbox row, in one transaction. `nonisolated` (it only
    /// touches the thread-safe repository), so the main-actor chat store can enqueue synchronously and show the
    /// message as `sending` at once.
    nonisolated public func enqueue(_ envelope: ContentEnvelope, chatID: String) throws {
        try checkWritable(chatID)
        // A photo, voice or file message that has no real attachment yet (a placeholder) is never queued.
        if let att = envelope.body.attachment, !AttachmentID.isValid(att.id) { throw AttachmentServiceError.invalidAttachmentID }
        let now = deps.now()
        let data = envelope.encoded()
        var text = ""
        var reply: String?
        switch envelope.body {
        case .text(let t, let r): text = t; reply = r
        case .photo(_, _, _, _, let r), .voice(_, _, let r): reply = r
        case .file(_, let name, _, let r): text = name; reply = r
        case .poll(let poll): text = poll.question
        default: break
        }
        let message = MessageRecord(
            id: envelope.id, chatID: chatID, conversationID: nil, senderAccount: deps.me.accountID,
            senderDevice: deps.me.deviceID, sentAt: Date(timeIntervalSince1970: Double(envelope.at) / 1000),
            receivedAt: now, envelope: data, status: "sending", replyTo: reply, editedAt: nil, deleted: false,
            undecryptable: false, folded: fold([text, envelope.caption ?? ""].filter { !$0.isEmpty }.joined(separator: " ")),
            expiresAt: Self.expiry(of: envelope), caption: envelope.caption, linkPreview: envelope.preview?.json)
        try deps.repo.enqueueSend(
            message: message,
            outbox: OutboxRecord(messageID: envelope.id, chatID: chatID, envelope: data, attempts: 0, nextAttemptAt: now))
        AppEvent.log(.send, "queued", .ok, .messageID(envelope.id))
    }

    /// When the message disappears, from its own time and `ttl`; `nil` when it has none.
    nonisolated static func expiry(of envelope: ContentEnvelope) -> Date? {
        Expiry.expiresAt(atMs: envelope.at, ttlSeconds: envelope.ttl).map { Date(timeIntervalSince1970: Double($0) / 1000) }
    }

    /// The server accepts at most 366 days ahead: the wire value stays a minute inside that, whatever the clocks say.
    nonisolated static func wireExpiry(of envelope: ContentEnvelope, now: Date) -> Date? {
        expiry(of: envelope).map { min($0, now.addingTimeInterval(366 * 86_400 - 60)) }
    }

    /// Queues a control message (edit, delete, reaction, receipt) in the chat's queue, so it stays behind the
    /// messages queued before it, is retried like a message, and survives a restart. It has no message row:
    /// the outbox row's ID is the envelope ID.
    nonisolated public func enqueueControl(_ body: ContentEnvelope.Body, chatID: String, id: String? = nil, full: FullPhotoRef? = nil) throws {
        try checkWritable(chatID)
        let now = deps.now()
        let envelope = ContentEnvelope(
            id: id ?? UUID().uuidString.lowercased(), at: Int64((now.timeIntervalSince1970 * 1000).rounded()), body: body, full: full)
        try deps.repo.enqueue(OutboxRecord(
            messageID: envelope.id, chatID: chatID, envelope: envelope.encoded(), attempts: 0, nextAttemptAt: now))
    }

    /// A queued message that failed this many attempts, or sat in the queue this long, is marked `failed`
    /// (the UI shows it as not sent, with retry) so the chat's next message can go.
    public static let maxAttempts = 10
    public static let maxAge: TimeInterval = 24 * 3600

    /// Sends what is due. Only the oldest queued message of a chat is eligible, so a newer message never
    /// overtakes an older one that is waiting or backing off, in this flush or a later one. Throws when the
    /// queue cannot be read; an error recording one result is remembered, the other chats go on, and the first
    /// such error is rethrown at the end.
    public func flush() async throws {
        guard !flushing else { return }
        flushing = true
        defer { flushing = false }
        var blockedChats: Set<String> = []
        var firstError: Error?
        var progressed = true
        while progressed {
            progressed = false
            for item in try deps.repo.dueOutboxHeads(at: deps.now()) where !blockedChats.contains(item.chatID) {
                do {
                    if try await process(item) { progressed = true } else { blockedChats.insert(item.chatID) }
                } catch {
                    blockedChats.insert(item.chatID)
                    if firstError == nil { firstError = error }
                }
            }
        }
        if let firstError { throw firstError }
    }

    /// Returns true when the head left the queue (sent or failed).
    private func process(_ item: OutboxRecord) async throws -> Bool {
        // `decode` never throws: undecodable bytes give an envelope with `at == 0`, which the age check drops.
        let envelope = ContentEnvelope.decode(item.envelope)
        // A read receipt found with the switch off is dropped, not held: holding it would send it later
        // (the switch is not retroactive) and block the chat's queue.
        if case .receipt(.read, _) = envelope.body, !readReceiptsEnabled() {
            try deps.repo.removeOutbox(id: item.messageID)
            return true
        }
        // A placeholder (no real attachment yet) must never go out: it fails instead of being sent.
        if let att = envelope.body.attachment, !AttachmentID.isValid(att.id) {
            try deps.repo.completeSend(id: item.messageID, status: "failed")
            return true
        }
        // A message whose life has passed while it waited never goes out: the other side would drop it on arrival.
        if let expiresAt = Self.expiry(of: envelope), expiresAt <= deps.now() {
            try deps.repo.completeSend(id: item.messageID, status: "failed")
            return true
        }
        // A control message has no message row; its envelope time is when it was queued.
        let queuedAt = try deps.repo.message(id: item.messageID)?.receivedAt
            ?? Date(timeIntervalSince1970: Double(envelope.at) / 1000)
        switch await attempt(envelope, chatID: item.chatID, item: item) {
        case .sent:
            try deps.repo.completeSend(id: item.messageID, status: "sent")
            AppEvent.log(.send, "sent", .ok, .messageID(item.messageID), .ms(since: queuedAt, now: deps.now()), .attempt(item.attempts + 1))
            return true
        case .suspended:
            // Not now: the row stays as it is (no attempt used, nothing failed) and goes out once the account works.
            return false
        case .failed:
            try deps.repo.completeSend(id: item.messageID, status: "failed")
            AppEvent.log(.send, "fail", .fail, .messageID(item.messageID), .attempt(item.attempts + 1))
            return true
        case .waiting:
            // Waiting for the mode is not a suspension: the age limit still ends it (after the check ran).
            if deps.now().timeIntervalSince(queuedAt) > Self.maxAge {
                try deps.repo.completeSend(id: item.messageID, status: "failed")
                AppEvent.log(.send, "given_up", .fail, .messageID(item.messageID), .reason("waiting_too_long"))
                return true
            }
            return false
        case .retry:
            // The age limit counts only after an attempt, so a suspended answer (or a success) is seen first.
            if item.attempts + 1 >= Self.maxAttempts || deps.now().timeIntervalSince(queuedAt) > Self.maxAge {
                try deps.repo.completeSend(id: item.messageID, status: "failed")
                AppEvent.log(.send, "given_up", .fail, .messageID(item.messageID), .attempt(item.attempts + 1))
                return true
            }
            let delay = min(pow(2, Double(item.attempts)), 300)
            AppEvent.log(.send, "retry", .retry, .messageID(item.messageID), .attempt(item.attempts + 1), .waitMs(Int(delay * 1000)))
            try deps.repo.bumpOutbox(id: item.messageID, nextAttempt: deps.now().addingTimeInterval(delay))
            return false
        }
    }

    /// Manual retry of a failed message: it goes to the END of its chat's queue.
    @discardableResult
    nonisolated public func retry(messageID: String) throws -> Bool {
        if let message = try deps.repo.message(id: messageID),
           let att = ContentEnvelope.decode(message.envelope).body.attachment, !AttachmentID.isValid(att.id) {
            throw AttachmentServiceError.invalidAttachmentID
        }
        return try deps.repo.requeueSend(id: messageID)
    }

    /// Not stored, sent now through the chat's preferred conversation. Throws on failure.
    public func sendControl(_ body: ContentEnvelope.Body, chatID: String) async throws {
        try checkWritable(chatID)
        let envelope = ContentEnvelope(
            id: UUID().uuidString.lowercased(), at: Int64((deps.now().timeIntervalSince1970 * 1000).rounded()), body: body)
        let conversation: ConversationRecord
        do { conversation = try await conversations.preferredConversation(with: chatID) } catch {
            throw Self.isSuspended(error) ? OutboxError.suspended : OutboxError.retryable
        }
        try await send(envelope, in: conversation)
    }

    // MARK: - Sending

    private enum Outcome { case sent, failed, waiting, retry, suspended }

    private func attempt(_ envelope: ContentEnvelope, chatID: String, item: OutboxRecord) async -> Outcome {
        do {
            let conversation = try await conversations.preferredConversation(with: chatID)
            let repo = deps.repo
            let id = item.messageID
            let bytes = item.envelope
            var sealed: SealedMessage?
            if let c = item.ciphertext, let e = item.ciphertextEpoch, let g = item.ciphertextConversation {
                sealed = SealedMessage(ciphertext: c, epoch: UInt64(clamping: e), conversationID: g)
            }
            try await sendKeeping(
                envelope, in: conversation, sealed: sealed,
                keep: { sealed in
                    // The row may have been replaced meanwhile; the store refuses a ciphertext of an old envelope.
                    try? repo.setOutboxCiphertext(
                        id: id, envelope: bytes, ciphertext: sealed.ciphertext, epoch: Int64(clamping: sealed.epoch),
                        conversation: sealed.conversationID)
                },
                drop: { try? repo.clearOutboxCiphertext(id: id) })
            return .sent
        } catch let error as OutboxError {
            switch error {
            case .retryable: return .retry
            case .suspended: return .suspended
            case .waitingForMode: return .waiting
            case .rejected(let code):
                AppEvent.log(.send, "rejected", .fail, .messageID(item.messageID), .err(error))
                ReportHub.shared.report(ReportCode(sendRejected: code)); return .failed
            case .modeMismatch, .escrowFailed, .readOnlyGroup:
                AppEvent.log(.send, "rejected", .fail, .messageID(item.messageID), .err(error))
                return .failed
            }
        } catch {
            return Self.isSuspended(error) ? .suspended : .retry
        }
    }

    private enum Plan {
        case waiting
        case fail
        case send(escrow: Bool, mismatch: Bool)
    }

    /// Design 18: `inner_mode` x server `mode`.
    private static func plan(inner: String?, server: String) -> Plan {
        switch (inner, server) {
        case ("server_readable"?, "server_readable"): return .send(escrow: true, mismatch: false)
        case ("e2ee"?, "e2ee"): return .send(escrow: false, mismatch: false)
        case ("e2ee"?, _): return .fail
        case ("server_readable"?, _): return .send(escrow: false, mismatch: true)
        case (nil, "e2ee"): return .send(escrow: false, mismatch: false)
        default: return .waiting
        }
    }

    /// The result of one MLS encrypt, kept so that a retry in the same epoch posts the same bytes.
    struct SealedMessage: Sendable, Equatable {
        var ciphertext: Data
        var epoch: UInt64
        var conversationID: String
    }

    /// A group chat this account is no longer a member of takes nothing: no message and no control envelope.
    nonisolated func checkWritable(_ chatID: String) throws {
        guard ChatID.isGroup(chatID), let chat = try deps.repo.chat(id: chatID) else { return }
        if chat.kind == "group", chat.myState != "member" { throw OutboxError.readOnlyGroup }
    }

    /// Encrypts, adds the escrow copy when Design 18 says so, and posts. Throws `OutboxError`.
    /// The envelope ID is the `clientMsgID`, so calling it again for the same envelope is idempotent. This entry
    /// keeps nothing: every call encrypts (a message that is not queued has nowhere to keep the ciphertext).
    public func send(_ envelope: ContentEnvelope, in start: ConversationRecord) async throws {
        try await sendKeeping(envelope, in: start, sealed: nil, keep: nil, drop: nil)
    }

    /// `send` for a queued row. `stored` is a ciphertext made earlier for this envelope. It is posted again,
    /// without encrypting, when the conversation and its current MLS epoch are still the ones it was made in;
    /// otherwise `drop` is called and the envelope is encrypted again. `keep` receives each new ciphertext before
    /// anything else can fail, so the caller can store it.
    func sendKeeping(
        _ envelope: ContentEnvelope, in start: ConversationRecord, sealed stored: SealedMessage?,
        keep: (@Sendable (SealedMessage) -> Void)?, drop: (@Sendable () -> Void)?
    ) async throws {
        try checkWritable(start.chatID)
        var sealed = stored
        var conversation = start
        var staleRetried = false
        var modeRetried = false
        var peerRetried = false
        while true {
            let escrowWanted: Bool
            switch Self.plan(inner: conversation.innerMode, server: conversation.mode) {
            case .waiting:
                throw OutboxError.waitingForMode
            case .fail:
                noteMismatch(conversation)
                throw OutboxError.modeMismatch
            case .send(let escrow, let mismatch):
                if mismatch { noteMismatch(conversation) }
                escrowWanted = escrow
            }

            let ciphertext: Data
            let epoch: UInt64
            var escrowCopy: Data?
            do {
                let group = GroupID(raw: conversation.groupID)
                if let kept = sealed {
                    // `epoch(of:)` reads the group; it does not advance the sender's generation.
                    if kept.conversationID == conversation.serverID, try await deps.mls.epoch(of: group) == kept.epoch {
                        (ciphertext, epoch) = (kept.ciphertext, kept.epoch)
                    } else {
                        sealed = nil
                        drop?()
                        (ciphertext, epoch) = try await deps.mls.encrypt(envelope.encoded(), in: group)
                        let fresh = SealedMessage(ciphertext: ciphertext, epoch: epoch, conversationID: conversation.serverID)
                        sealed = fresh
                        keep?(fresh)
                    }
                } else {
                    (ciphertext, epoch) = try await deps.mls.encrypt(envelope.encoded(), in: group)
                    if let keep {
                        let fresh = SealedMessage(ciphertext: ciphertext, epoch: epoch, conversationID: conversation.serverID)
                        sealed = fresh
                        keep(fresh)
                    }
                }
            } catch {
                throw OutboxError.retryable
            }
            if escrowWanted {
                let key: Data
                do { key = try await keys.key() } catch is EscrowKeyError { throw OutboxError.escrowFailed } catch {
                    throw Self.isSuspended(error) ? OutboxError.suspended : OutboxError.retryable
                }
                do {
                    escrowCopy = try deps.escrow.seal(
                        try Escrow.plaintext(for: envelope, conversationID: conversation.serverID,
                                             senderAccountID: deps.me.accountID),
                        to: key)
                } catch {
                    await keys.invalidate()   // a bad key may have been rotated; the next attempt refetches
                    throw OutboxError.escrowFailed
                }
            }

            do {
                let posted = try await deps.server.postMessageResult(
                    conversationID: conversation.serverID, epoch: epoch, ciphertext: ciphertext, escrow: escrowCopy,
                    clientMsgID: envelope.id, expiresAt: Self.wireExpiry(of: envelope, now: deps.now()))
                let seq = posted.seq
                if !posted.missingDevices.isEmpty { onMissingDevices(conversation.serverID, posted.missingDevices) }
                // For the server's "delivered" item. A control message has no row, so nothing is stored for it.
                try? deps.repo.setSentSeq(messageID: envelope.id, conversationID: conversation.serverID, seq: seq)
                return
            } catch {
                switch error.code {
                case "stale_epoch" where !staleRetried:
                    staleRetried = true
                    do {
                        try await conversations.handleStaleEpoch(conversation)
                        conversation = try deps.repo.conversation(serverID: conversation.serverID) ?? conversation
                    } catch { throw Self.isSuspended(error) ? OutboxError.suspended : OutboxError.retryable }
                case "stale_epoch":
                    throw OutboxError.retryable
                case "escrow_required", "escrow_forbidden":
                    guard !modeRetried else {
                        noteMismatch(conversation)
                        throw OutboxError.rejected(error.code)
                    }
                    modeRetried = true
                    await keys.invalidate()
                    do {
                        let fresh = try await deps.server.conversation(id: conversation.serverID)
                        try deps.repo.setServerMode(serverID: conversation.serverID, fresh.mode)
                        conversation = try deps.repo.conversation(serverID: conversation.serverID) ?? conversation
                    } catch { throw Self.isSuspended(error) ? OutboxError.suspended : OutboxError.retryable }
                case "no_peer_device" where !peerRetried && !ChatID.isGroup(conversation.chatID):
                    // The peer has no device left in this conversation (it reinstalled). Retire it and resend once
                    // through the preferred conversation, which opens a new one when none is left.
                    peerRetried = true
                    do {
                        try deps.repo.deactivateConversation(serverID: conversation.serverID)
                        conversation = try await conversations.preferredConversation(with: conversation.chatID)
                        // The chat's safety number follows its preferred conversation, which just changed.
                        _ = try? await Membership(deps: deps).update(conversation: conversation, db: deps.repo)
                    } catch { throw Self.isSuspended(error) ? OutboxError.suspended : OutboxError.retryable }
                case "no_peer_device":
                    throw OutboxError.rejected(error.code)
                case ServerError.suspended.code:
                    throw OutboxError.suspended
                default:
                    let transient = error.status == 0 || error.status >= 500 || error.status == 429 || error.status == 401
                    throw transient ? OutboxError.retryable : OutboxError.rejected(error.code)
                }
            }
        }
    }

    private func noteMismatch(_ conversation: ConversationRecord) {
        guard !conversation.modeMismatch else { return }
        try? deps.repo.flagModeMismatch(serverID: conversation.serverID)
        AppEvent.log(.crypto, "mode_mismatch", .fail)
    }
}

/// `AttachmentService` queues its photo, voice and file envelopes through the outbox.
extension Outbox: EnvelopeEnqueuing {}
