#if canImport(UserNotifications) && canImport(CryptoKit)
import AppCore
import Foundation

/// Seals APNs tokens to the gateway key and registers them with the server. Never logs tokens.
@MainActor
public final class PushRegistrar {
    private let client: ServerClient
    private let gatewayKey: Data
    private let environment: String
    private let bundleID: String

    public init(client: ServerClient, gatewayKey: Data, environment: String, bundleID: String) {
        self.client = client
        self.gatewayKey = gatewayKey
        self.environment = environment
        self.bundleID = bundleID
    }

    /// Returns whether the server accepted the handle. Failures are logged by kind and error code only
    /// (never the token or handle); the app retries at the next launch.
    @discardableResult
    public func didRegister(alertToken: Data) async -> Bool {
        await register(token: alertToken, kind: .alert)
    }

    private func register(token: Data, kind: PushTokenKind) async -> Bool {
        let handle = PushHandle(t: PushHandle.hex(token), k: kind.rawValue, e: environment, b: bundleID)
        let sealed: Data
        do {
            sealed = try PushHandleSealer.seal(handle, gatewayKey: gatewayKey)
        } catch {
            // Usually a bad compiled-in gateway key.
            AppEvent.log(.push, "register", .fail, .kind(kind == .alert ? "alert" : "voip"), .reason("sealing"), .err(error))
            return false
        }
        do {
            try await client.putPushToken(kind: kind, sealed: sealed)
            AppEvent.log(.push, "register", .ok, .kind(kind == .alert ? "alert" : "voip"))
            return true
        } catch {
            AppEvent.log(.push, "register", .fail, .kind(kind == .alert ? "alert" : "voip"), .code(error.status), .err(error))
            return false
        }
    }

    /// Deletes both handles (sign-out). Returns whether both deletes succeeded.
    @discardableResult
    public func unregisterAll() async -> Bool {
        var ok = true
        for kind in [PushTokenKind.alert, .voip] {
            do {
                try await client.deletePushToken(kind: kind)
            } catch {
                ok = false
                AppEvent.log(.push, "unregister", .fail, .kind(kind == .alert ? "alert" : "voip"), .code(error.status), .err(error))
            }
        }
        return ok
    }

    /// Seals and uploads the VoIP token (kind `voip`). Called by the app's `VoIPPushCenter`, which owns the PKPushRegistry.
    @discardableResult
    public func didRegister(voipToken: Data) async -> Bool {
        await register(token: voipToken, kind: .voip)
    }
}

#endif
