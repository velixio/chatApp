import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@_spi(Testing) @testable import ServerKit
import ServerKitTesting

@Suite struct AppVersionHeaderTests {
    @Test func formats() {
        #expect(AppVersionHeader.value(platform: "ios", version: "0.4.3", build: "57") == "ios/0.4.3 (57)")
        #expect(AppVersionHeader.value(platform: "macos", version: "1.0", build: nil) == "macos/1.0")
        #expect(AppVersionHeader.value(platform: "android", version: "0.1.0", build: "1") == "android/0.1.0 (1)")
    }

    @Test func sanitizes() {
        #expect(AppVersionHeader.value(platform: "ios", version: "0.4.3-beta", build: "1") == nil)
        #expect(AppVersionHeader.value(platform: "ios", version: "1.0\r\nX: y", build: "1") == nil)
        #expect(AppVersionHeader.value(platform: "ios", version: nil, build: "1") == nil)
        #expect(AppVersionHeader.value(platform: "ios", version: "", build: "1") == nil)
        #expect(AppVersionHeader.value(platform: "ios", version: ".1.", build: "1") == nil)
        #expect(AppVersionHeader.value(platform: "tvos", version: "1.0", build: "1") == nil)
        #expect(AppVersionHeader.value(platform: "ios", version: "1.0", build: "5a") == "ios/1.0")
        #expect(AppVersionHeader.value(platform: "ios", version: "1.0", build: "") == "ios/1.0")
    }

    private func sentHeader(_ appVersion: String?) async throws -> String? {
        let t = StubTransport()
        await t.respond("GET", "/v1/me", status: 200, json: "{}")
        let store = SessionStore(storage: MemorySessionStorage())
        try store.save(Session(host: "chat.test", accountID: "a", deviceID: "d", token: "tok"))
        let c = ServerClient(baseURL: URL(string: "https://chat.test")!, session: store, transport: t, appVersion: appVersion)
        _ = try await c.requestRaw("GET", "/v1/me", headers: [:], auth: .session)
        let sent = await t.requests.first
        let h = sent?.value(forHTTPHeaderField: "X-App-Version")
        #expect(await c.liveEndpoint()?.headers["X-App-Version"] == h)
        return h
    }

    @Test func headerOnRequestWhenConfigured() async throws {
        #expect(try await sentHeader("ios/0.4.3 (57)") == "ios/0.4.3 (57)")
    }

    @Test func headerAbsentWhenNotConfigured() async throws {
        #expect(try await sentHeader(nil) == nil)
    }
}
