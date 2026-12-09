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

/// What the add commit that merged last was built from: the members just before it, and the exact (account, device) pairs
/// whose KeyPackages it used. Set inside the retry closure of `postCommitWithRetry`, so after a stale epoch it describes the
/// attempt that was posted, not an earlier one.
final class AddAttempt: @unchecked Sendable {
    private let lock = NSLock()
    private var membersBefore: Set<String> = []
    private var usedPairs: [(account: String, device: String)] = []

    func record(before: Set<String>, used: [(account: String, device: String)]) {
        lock.lock(); defer { lock.unlock() }
        membersBefore = before
        usedPairs = used
    }

    var before: Set<String> { lock.lock(); defer { lock.unlock() }; return membersBefore }
    var used: [(account: String, device: String)] { lock.lock(); defer { lock.unlock() }; return usedPairs }
}

extension ConversationManager {
    /// After an add commit has merged: every leaf this commit produced (members now, minus the members just before it) must be
    /// exactly `<account>/<device>` of a pair whose KeyPackage the commit used. Any other new leaf is removed again. A used
    /// pair whose leaf did not appear is put on the skip list. Leaves that came in through someone else's commit (merged
    /// while a stale epoch was retried) are in `before` of the posted attempt and are never judged here. Without this, an
    /// account that only publishes bad KeyPackages would be removed and added again on every sync.
    func verifyAdded(group: GroupID, serverID: String, attempt: AddAttempt) async throws {
        let deps = self.deps
        @Sendable func members() async throws -> Set<String> {
            Set(try await Membership.members(of: group, conversationID: serverID, mls: deps.mls, db: deps.repo))
        }
        let before = attempt.before
        let used = attempt.used
        let after = try await members()
        let expected = Set(used.map { $0.account + "/" + $0.device })
        for pair in used where !after.contains(pair.account + "/" + pair.device) {
            AddSkipList.mark(account: pair.account, device: pair.device, repo: deps.repo, now: deps.now())
        }
        let unexpected = after.subtracting(before).subtracting(expected).sorted()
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
