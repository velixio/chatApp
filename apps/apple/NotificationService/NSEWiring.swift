import AppCore
import Foundation
import LocalStore
import Messaging
import SecureMessaging
import ServerKit
import UserNotifications

/// Builds `MessagingDeps` from the app group and runs one push through `NotificationProcessor`.
///
/// The database opens here, lazily: `process` is only reached for a push that already passed
/// `NotificationBudget.decodePush`. Any failure to open something returns `.fallback`; the
/// extension never throws and never logs.
enum NSEWiring {
    static func process(pushData: Data, deadline: Date) async -> NotificationOutcome {
        guard let deps = makeDeps() else {
            AppEvent.log(.push, "extension_setup", .fail, .reason("no_session_or_storage"))
            return .fallback
        }
        guard let adapters = NSEAdapters.make(deps: deps) else {
            AppEvent.log(.push, "extension_setup", .fail, .reason("adapters"))
            return .fallback
        }
        let processor = NotificationProcessor(
            deps: deps, handler: adapters.handler, inbox: adapters.inbox,
            conversations: adapters.conversations, strings: NotificationStrings.localized())
        return await processor.process(pushData: pushData, deadline: deadline)
    }

    /// nil when there is no session yet (signed out), the container is unavailable, the local data
    /// does not belong to the signed-in account and device, the MLS engine cannot be made, or the
    /// stored database cannot be opened or is newer than this build.
    private static func makeDeps() -> MessagingDeps? {
        let info = Bundle.main.infoDictionary ?? [:]
        let accessGroup = MessagingLocations.requiredInfoValue("KeychainAccessGroup", in: info)
        let sessions = SessionStore(storage: KeychainSessionStorage(accessGroup: accessGroup))
        guard let session = sessions.current,
              let group = MessagingLocations.appGroupID,
              let container = StoreLocation.appGroup(group)
        else { return nil }
        let databaseURL = MessagingLocations.databaseURL(in: container)
        // Only the app wipes (`LocalAccountData.prepare`). The owner is read on a strict read-only connection: data
        // of another account or device, with a wipe pending, or missing is left unopened (no database, no MLS
        // storage), and the push shows the generic notification.
        guard LocalAccountData.isOwned(
            accountID: session.accountID, deviceID: session.deviceID, container: container, databaseURL: databaseURL)
        else { return nil }
        do {
            let db = try Database(url: databaseURL)
            try NotificationBudget.configure(db)
            let now: @Sendable () -> Date = { Date() }
            let repo = Repository(db: db, now: now)
            try migrate(db)
            guard let mls = NSEAdapters.makeEngine(container: container, accountID: session.accountID, deviceID: session.deviceID)
            else { return nil }
            return MessagingDeps(
                me: (session.accountID, session.deviceID),
                server: ServerClient(host: session.host, session: sessions),
                mls: mls,
                repo: repo,
                lock: ProcessLock(url: MessagingLocations.lockURL(in: container)),
                escrow: NSEUnavailable(), attachments: NSEUnavailable(), notifier: NSEDeviceNotice(),
                mediaDirectory: MessagingLocations.mediaURL(in: container),
                now: now)
        } catch {
            return nil
        }
    }
}

/// The extension never sends, seals or downloads: these ports exist only to fill `MessagingDeps`.
private struct NSEUnavailable: EscrowSealer, AttachmentCipher {
    func seal(_ plaintext: Data, to recipientKey: Data) throws -> Data { throw EscrowError.unavailable }
    func encrypt(file: URL, to: URL) throws -> (key: Data, digest: Data, size: Int64, cipherSize: Int64) {
        throw EscrowError.unavailable
    }
    func decrypt(file: URL, to: URL, key: Data, digest: Data) throws { throw EscrowError.unavailable }
}

/// "New device added" (Design 19) when a sync the extension runs (a Welcome's batch) finds a new device of this
/// account. A push that carries the commit itself is shown by the notification processor, which also writes
/// `notified.device.<id>`, so the notice is never posted twice.
private struct NSEDeviceNotice: DeviceNotifier {
    func ownDeviceAdded(deviceID: String, name: String) async {
        let strings = NotificationStrings.localized()
        let content = UNMutableNotificationContent()
        content.title = strings.newDeviceTitle
        content.body = String(format: strings.newDeviceBodyFormat, name)
        content.sound = .default
        content.threadIdentifier = NotificationProcessor.devicesThreadID
        try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "new-device-\(deviceID)", content: content, trigger: nil))
    }
}
