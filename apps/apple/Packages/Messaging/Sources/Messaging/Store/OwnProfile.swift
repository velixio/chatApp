import AppCore
import Foundation
import LocalStore

/// The own profile in the settings store, shared by the store (sending) and the incoming handler (adopting what
/// another device of mine says): `profile.ver`, `profile.name` and `profile.photo.published` (what the last version
/// said), `profile.photo` (the current photo; empty = none), `profile.sent:<chat>` (the highest version queued for
/// that chat).
enum OwnProfile {
    static let verKey = "profile.ver"
    static let nameKey = "profile.name"
    static let photoKey = "profile.photo"
    static let publishedPhotoKey = "profile.photo.published"
    /// The profile version whose small photo this device uploaded for the server operator (`PUT /v1/me/photo`);
    /// "0" = the server copy was deleted; absent = never uploaded.
    static let uploadedPhotoKey = "profile.photo.uploaded"
    static let sentPrefix = "profile.sent:"
    /// The full-size copy of the own photo (JSON `FullPhotoRef`; empty = none).
    static let fullKey = "profile.full"
    /// The full-size copy a contact's current profile version points to (JSON `VersionedFull`; empty = none).
    static let contactFullPrefix = "profile.full:"

    struct VersionedFull: Codable, Equatable { var ver: Int; var full: FullPhotoRef }

    static func ownFull(_ repo: Repository) -> FullPhotoRef? {
        guard let data = (try? repo.get(fullKey)) ?? nil, !data.isEmpty,
              let ref = try? JSONDecoder().decode(FullPhotoRef.self, from: data), ref.isValid else { return nil }
        return ref
    }

    static func setOwnFull(_ ref: FullPhotoRef?, repo: Repository) throws {
        try repo.set(fullKey, ref.flatMap { try? JSONEncoder().encode($0) } ?? Data())
    }

    static func contactFull(_ repo: Repository, account: String) -> VersionedFull? {
        guard let data = (try? repo.get(contactFullPrefix + account)) ?? nil, !data.isEmpty,
              let stored = try? JSONDecoder().decode(VersionedFull.self, from: data), stored.full.isValid else { return nil }
        return stored
    }

    /// Remembers the full-size copy of the profile version `ver` (`nil` clears it: the version has no full copy).
    static func setContactFull(_ ref: FullPhotoRef?, ver: Int, account: String, repo: Repository) throws {
        let value = ref.flatMap { try? JSONEncoder().encode(VersionedFull(ver: ver, full: $0)) } ?? Data()
        try repo.set(contactFullPrefix + account, value)
    }

    static func sentKey(_ chatID: String) -> String { sentPrefix + chatID }

    static func int(_ data: Data?) -> Int? { data.flatMap { Int(String(decoding: $0, as: UTF8.self)) } }

    static func storedVersion(_ repo: Repository) -> Int {
        int((try? repo.get(verKey)) ?? nil) ?? 0
    }

    /// A `profile` that came from another device of my own account. It replaces my stored profile (name and photo,
    /// after the photo rule) only with a strictly higher version. This device then sends the adopted version to its own
    /// chats that have not had it (`sendOwnProfileIfNeeded`), because the other device may not reach them.
    @discardableResult
    static func adopt(name: String, photo: Data?, ver: Int, full: FullPhotoRef? = nil, repo: Repository, me: String) throws -> Bool {
        guard DisplayNameRule.clean(name) == name, photo.map(ProfilePhotoRule.isAcceptable) ?? true,
              ProfileMerge.accept(current: storedVersion(repo) == 0 ? nil : storedVersion(repo), incoming: ver) else { return false }
        try repo.transaction {
            try repo.set(verKey, Data(String(ver).utf8))
            try repo.set(nameKey, Data(name.utf8))
            try repo.set(photoKey, photo ?? Data())
            try repo.set(publishedPhotoKey, photo ?? Data())
            try setOwnFull(photo == nil ? nil : full, repo: repo)
            if var row = try repo.contact(id: me) {
                row.displayName = name
                try repo.upsertContact(row)
            }
        }
        return true
    }
}

/// The name shown for a stored contact row, by the one rule: a name the user saved (none yet), the name the person
/// sent in their profile (only once they are a contact, not while they are a message request), then the lookup name.
enum ContactNames {
    static func display(_ row: ContactRecord, repo: Repository) -> String {
        let lookup = DisplayNameRule.forDisplay(row.displayName, fallback: row.username)
        let profile = row.isContact ? ((try? repo.profile(for: row.accountID)) ?? nil).map {
            StoredProfile(accountID: $0.accountID, name: $0.name, photo: $0.photo, ver: $0.ver)
        } : nil
        return ProfileDisplay.name(lookup: lookup, profile: profile, nickname: nil)
    }
}
