import Foundation
import Messaging
import SecureMessaging
import ServerKit

/// Build settings the project writes into Info.plist (`project.yml`).
struct AppConfig {
    let defaultServerHost: String
    let passkeyDomains: [String]
    let pushGatewayURL: String
    /// The gateway's X25519 public key; `nil` while the setting is empty, which turns push off.
    let pushGatewayKey: Data?
    let apnsEnvironment: String
    /// The crash report address; empty (no reporting, no switch in Settings) unless the build sets `CRASH_REPORT_DSN`.
    let crashReportDSN: String
    let keychainAccessGroup: String?

    static var current: AppConfig {
        let info = Bundle.main.infoDictionary ?? [:]
        func string(_ key: String) -> String { (info[key] as? String)?.trimmingCharacters(in: .whitespaces) ?? "" }
        let domains = string("PasskeyDomains").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        // Required for live sign-in; AppModel refuses it (and reports the missing key) when this is nil.
        let group = MessagingLocations.requiredInfoValue(
            MessagingLocations.keychainAccessGroupInfoKey, in: info, onMissing: { _ in }) ?? ""
        return AppConfig(
            defaultServerHost: string("DefaultServerHost").isEmpty ? "home.example.org" : string("DefaultServerHost"),
            passkeyDomains: domains,
            pushGatewayURL: string("PushGatewayURL"),
            pushGatewayKey: Base64URLData(encoded: string("PushGatewayKey")).map(\.data).flatMap { $0.count == 32 ? $0 : nil },
            apnsEnvironment: string("APNSEnvironment").isEmpty ? "sandbox" : string("APNSEnvironment"),
            crashReportDSN: string("CrashReportDSN"),
            // An unsigned build cannot use the shared group: it falls back to its own (KeychainAccess).
            keychainAccessGroup: group.isEmpty ? nil : KeychainAccess.usableGroup(group)
        )
    }
}
