import AppCore
import Foundation
import LocalStore
import SecureMessagingCore

/// Devices whose KeyPackage did not give the leaf it was claimed for (`ConversationManager.verifyAdded`). None of the add
/// paths claims such a device again for `skipFor`: that is the only thing that re-tries it, and a re-try is one claim.
/// Persisted, so a restart does not reset it. `account` is skipped as a whole by the group sync, which claims by account.
enum AddSkipList {
    static let skipFor: TimeInterval = 24 * 3600
    private static let devicePrefix = "kp.skip."
    private static let accountPrefix = "kp.skipAccount."

    static func mark(account: String, device: String, repo: Repository, now: Date) {
        let stamp = Data(String(Int64((now.timeIntervalSince1970 * 1000).rounded())).utf8)
        try? repo.set(devicePrefix + account + "/" + device, stamp)
        try? repo.set(accountPrefix + account, stamp)
    }

    private static func active(_ key: String, repo: Repository, now: Date) -> Bool {
        guard let data = try? repo.get(key), let text = String(data: data, encoding: .utf8), let ms = Double(text) else { return false }
        return now.timeIntervalSince1970 - ms / 1000 < skipFor
    }

    static func isSkipped(account: String, device: String, repo: Repository, now: Date) -> Bool {
        active(devicePrefix + account + "/" + device, repo: repo, now: now)
    }

    static func isAccountSkipped(_ account: String, repo: Repository, now: Date) -> Bool {
        active(accountPrefix + account, repo: repo, now: now)
    }
}

private struct VerifyDone: Error {}

extension ConversationManager {
    /// After an add commit has merged: the leaves it produced (`members` now, minus `before`) are compared with what was
    /// claimed, `<account>/<device>` for each claimed device. A new leaf that does not parse, or whose account is not one of
    /// `allowedAccounts`, is removed again, and every claimed device whose expected leaf did not appear is put on the skip
    /// list. (A new leaf of an allowed account under another device is left: another member may have added it at the same
    /// time.) Without this, an account that only publishes bad KeyPackages would be removed and added again on every sync.
    func verifyAdded(
        group: GroupID, serverID: String, before: Set<String>, claimed: [(account: String, device: String)],
        allowedAccounts: Set<String>
    ) async throws {
        let deps = self.deps
        @Sendable func members() async throws -> Set<String> {
            Set(try await Membership.members(of: group, conversationID: serverID, mls: deps.mls, db: deps.repo))
        }
        let after = try await members()
        let added = after.subtracting(before)
        for pair in claimed {
            let expected = pair.account + "/" + pair.device
            if before.contains(expected) || after.contains(expected) { continue }
            AddSkipList.mark(account: pair.account, device: pair.device, repo: deps.repo, now: deps.now())
        }
        let unexpected = added.filter { identity in
            guard let parsed = MLSIdentity.parse(identity) else { return true }
            return !allowedAccounts.contains(parsed.account)
        }.sorted()
        guard !unexpected.isEmpty else { return }
        do {
            _ = try await postCommitWithRetry(serverID: serverID, group: group) {
                let present = try await members()
                let still = unexpected.filter(present.contains)
                if still.isEmpty { throw VerifyDone() }
                return (try await deps.mls.remove(members: still, from: group), [], [])
            }
        } catch is VerifyDone {
            return
        }
    }
}
