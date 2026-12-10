import Foundation
import LocalStore
import ServerKit

/// My own account's device list as this app last read it from the server (`GET /v1/devices`). A leaf of my account in a
/// chat counts as one of my devices only when its device ID is in this list; anyone who can add a leaf can name it
/// `<myAccount>/<anything>`.
///
/// Written by `DeviceSync.reconcileOwnDevices` and by the inbox's refresh, only from a list that names this device (a
/// partial or wrong answer never replaces it). `IncomingHandler` only reads it.
enum OwnDevices {
    private static let key = "ownDevices.listed"
    /// A refresh is not repeated sooner than this, so a fake device cannot make one server call per message.
    static let minRefreshInterval: TimeInterval = 10

    private struct Stored: Codable { var ids: [String]; var at: Int64 }

    static func store(_ ids: [String], repo: Repository, now: Date) throws {
        let stored = Stored(ids: ids.sorted(), at: Int64((now.timeIntervalSince1970 * 1000).rounded()))
        try repo.set(key, try JSONEncoder().encode(stored))
    }

    private static func read(_ repo: Repository) -> Stored? {
        guard let data = try? repo.get(key), !data.isEmpty else { return nil }
        return try? JSONDecoder().decode(Stored.self, from: data)
    }

    static func isListed(_ deviceID: String, repo: Repository) -> Bool {
        read(repo)?.ids.contains(deviceID) ?? false
    }

    static func refreshedRecently(repo: Repository, now: Date) -> Bool {
        guard let at = read(repo)?.at else { return false }
        return now.timeIntervalSince1970 - Double(at) / 1000 < minRefreshInterval
    }
}
