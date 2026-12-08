import AppCore
import Foundation
import LocalStore
#if canImport(os)
import os
#endif

private func logAccountPhoto(_ message: String) {
    #if canImport(os)
    Logger(subsystem: Bundle.main.bundleIdentifier ?? "app", category: "profile").error("account_photo_\(message, privacy: .public)")
    #endif
}

/// The own profile: the photo, the version, and sending it to the one-to-one chats. The own name is the own contact
/// row's name (`setMyDisplayName`). The keys are in `OwnProfile`.
extension LiveChatStore {
    static func profileSentKey(_ chatID: String) -> String { OwnProfile.sentKey(chatID) }

    /// The own photo, checked again before it is drawn (a row written by an earlier build is not trusted).
    public var myPhoto: Data? {
        guard let data = (try? deps.repo.get(OwnProfile.photoKey)) ?? nil, ProfilePhotoRule.isAcceptable(data) else { return nil }
        return data
    }

    /// Stored when it passes `ProfilePhotoRule` (or `nil`, to remove it); the new profile goes out at once.
    @discardableResult
    public func setMyPhoto(_ photo: Data?) -> Bool {
        if let photo, !ProfilePhotoRule.isAcceptable(photo) { return false }
        guard (try? deps.repo.set(OwnProfile.photoKey, photo ?? Data())) != nil else { return false }
        if photo == nil { try? OwnProfile.setOwnFull(nil, repo: deps.repo) }   // removing the photo removes the full copy
        refresh()
        Task { await syncAccountPhoto() }
        return true
    }

    /// Uploads the full-size copy (`fullJPEG`, made by the caller) first, then stores the photo and publishes the new
    /// profile with `full`. When the upload fails the profile still goes out with the small photo only.
    @discardableResult
    public func setMyPhoto(_ photo: Data?, fullJPEG: Data?) async -> Bool {
        if let photo, !ProfilePhotoRule.isAcceptable(photo) { return false }
        var ref: FullPhotoRef?
        if photo != nil, let fullJPEG { ref = try? await FullPhotoTransfer.upload(fullJPEG, deps: deps) }
        // The photo and its `full` reference are written in one transaction: no state with one but not the other.
        let repo = deps.repo
        let wrote = try? repo.transaction { () throws -> Void in
            try repo.set(OwnProfile.photoKey, photo ?? Data())
            try OwnProfile.setOwnFull(photo == nil ? nil : ref, repo: repo)
        }
        guard wrote != nil else { return false }
        refresh()
        Task { await syncAccountPhoto() }
        return true
    }

    /// Brings the server's copy of the small photo (visible to the server operator, not encrypted) in line with the
    /// own photo: uploads it when the profile version differs from the one last uploaded, deletes it after the photo was
    /// removed. Best effort: a failure is logged (never the image) and tried again at the next start or change.
    public func syncAccountPhoto() async {
        guard !isClosed else { return }
        let repo = deps.repo
        let uploaded = OwnProfile.int((try? repo.get(OwnProfile.uploadedPhotoKey)) ?? nil)
        if let photo = myPhoto {
            let ver = OwnProfile.storedVersion(repo)
            guard ver >= 1, uploaded != ver else { return }
            do {
                try await deps.server.uploadAccountPhoto(photo)
                try? repo.set(OwnProfile.uploadedPhotoKey, Data(String(ver).utf8))
            } catch { logAccountPhoto("upload_failed bytes=\(photo.count)") }
        } else if let uploaded, uploaded != 0 {
            do {
                try await deps.server.deleteAccountPhoto()
                try? repo.set(OwnProfile.uploadedPhotoKey, Data("0".utf8))
            } catch { logAccountPhoto("delete_failed") }
        }
    }

    /// Asks the server to delete the full-size copy after the photo was removed. Best effort: a failure is ignored.
    public func removeProfilePhotoOnServer() async {
        try? await deps.server.deleteProfileAttachment()
    }

    /// Where the full-size copy of this person's current photo is, with the profile version it belongs to.
    public func fullPhotoSource(for accountID: String) -> FullPhotoSource? {
        if accountID == deps.me.accountID {
            let ver = OwnProfile.storedVersion(deps.repo)
            guard ver >= 1, myPhoto != nil, let ref = OwnProfile.ownFull(deps.repo) else { return nil }
            return FullPhotoSource(account: accountID, ver: ver, ref: ref)
        }
        guard let stored = OwnProfile.contactFull(deps.repo, account: accountID),
              let current = (try? deps.repo.profile(for: accountID)) ?? nil, current.ver == stored.ver, current.photo != nil
        else { return nil }
        return FullPhotoSource(account: accountID, ver: stored.ver, ref: stored.full)
    }

    /// Downloads, checks (size, SHA-256, decryption, a JPEG of at most 1 MB) and returns the full-size photo.
    public func downloadFullPhoto(_ ref: FullPhotoRef) async -> Data? {
        try? await FullPhotoTransfer.download(ref, deps: deps)
    }

    /// The photo of a contact (from their `profile`, once they are a contact) or the own one; nothing when it does
    /// not pass `ProfilePhotoRule`.
    public func profilePhoto(for accountID: String) -> Data? {
        if accountID == deps.me.accountID { return myPhoto }
        if let row = profileRows[accountID] { return ProfileDisplay.photo(profile: row) }
        // A tile is shown without its chat: a group member's photo only when no message request from them is open.
        if ((try? deps.repo.chat(id: accountID)) ?? nil)?.isRequest == true { return nil }
        return ProfileDisplay.photo(profile: groupProfileRows[accountID])
    }

    /// Publishes a new version when the own name or photo is not what the last version said, then queues the current
    /// version once in every chat that has not had it: not for a blocked contact or a message request; a group only while this device is a member.
    /// The "sent" marker is written in the same transaction as the queued message, so a queue that fails leaves the
    /// chat pending for the next pass. Calling it again changes nothing.
    public func sendOwnProfileIfNeeded() {
        let repo = deps.repo
        let me = deps.me.accountID
        guard let row = (try? repo.contact(id: me)) ?? nil else { return }
        var ver = OwnProfile.storedVersion(repo)
        var name = (try? repo.get(OwnProfile.nameKey)).flatMap { $0 }.flatMap { String(data: $0, encoding: .utf8) }
        var photo = (try? repo.get(OwnProfile.publishedPhotoKey)) ?? Data()
        let current = (try? repo.get(OwnProfile.photoKey)) ?? Data()
        let now = Int(deps.now().timeIntervalSince1970)
        if let cleaned = DisplayNameRule.clean(row.displayName),
           let next = ProfileSender.nextVersion(
               current: ver >= 1 ? ver : nil, publishedName: name, name: cleaned, photoChanged: current != photo, nowSeconds: now) {
            // A stored photo that no longer passes the rule is not published.
            let publish = ProfilePhotoRule.isAcceptable(current) ? current : Data()
            let wrote = try? repo.transaction { () throws -> Void in
                try repo.set(OwnProfile.verKey, Data(String(next).utf8))
                try repo.set(OwnProfile.nameKey, Data(cleaned.utf8))
                try repo.set(OwnProfile.publishedPhotoKey, publish)
            }
            guard wrote != nil else { return }
            ver = next; name = cleaned; photo = publish
        }
        guard ver >= 1, let name else { return }
        let blocked = Set((try? repo.blockedIDs()) ?? [])
        let targets = ((try? repo.chats()) ?? []).map {
            ProfileSender.Target(chatID: $0.id, blocked: blocked.contains($0.id), isRequest: $0.isRequest,
                                 // A group this device is still in gets it too (its members need not know me otherwise).
                                 isOneToOne: !$0.id.hasPrefix("g:") || ($0.kind == "group" && $0.myState == "member"))
        }
        let sent = ((try? repo.entries(prefix: OwnProfile.sentPrefix)) ?? [:]).reduce(into: [String: Int]()) {
            $0[String($1.key.dropFirst(OwnProfile.sentPrefix.count))] = OwnProfile.int($1.value)
        }
        // The full-size copy goes with a version that has a photo, and only then.
        let full = photo.isEmpty ? nil : OwnProfile.ownFull(repo)
        let enqueue = profileEnqueueOverride ?? { [outbox] body, chatID in try outbox.enqueueControl(body, chatID: chatID, full: full) }
        let body = ContentEnvelope.Body.profile(name: name, photo: photo.isEmpty ? nil : photo, ver: ver)
        var queued = false
        for chatID in ProfileSender.pending(chats: targets, ownVer: ver, sent: sent) {
            let done: Void? = try? repo.transaction { () throws -> Void in
                try enqueue(body, chatID)
                try repo.set(OwnProfile.sentKey(chatID), Data(String(ver).utf8))
            }
            if done != nil { queued = true }
        }
        if queued { flushOutboxSoon() }
    }
}
