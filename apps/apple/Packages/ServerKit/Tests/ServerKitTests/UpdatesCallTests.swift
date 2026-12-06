import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@_spi(Testing) @testable import ServerKit
import ServerKitTesting

@Suite struct UpdatesCallTests {
    private func client(_ t: StubTransport) -> ServerClient {
        ServerClient(baseURL: URL(string: "https://chat.test")!, session: SessionStore(storage: MemorySessionStorage()), transport: t)
    }

    private let dmg = "https://github.com/o/r/releases/download/v0.2.0/App-v0.2.0-mac.dmg"

    @Test func withMac() async throws {
        let t = StubTransport()
        await t.respond("GET", "/v1/updates", status: 200, json: #"{"server":{"current":"0.1.0","latest":"0.2.0"},"mac":{"version":"0.2.0","url":"\#(dmg)","sha256":"ab"}}"#)
        let info = try await client(t).updates()
        #expect(info?.server == .init(current: "0.1.0", latest: "0.2.0"))
        #expect(info?.mac == .init(version: "0.2.0", url: dmg, sha256: "ab"))
    }

    @Test func withoutMac() async throws {
        let t = StubTransport()
        await t.respond("GET", "/v1/updates", status: 200, json: #"{"server":{"current":"0.1.0","latest":"0.1.0"}}"#)
        let info = try await client(t).updates()
        #expect(info != nil)
        #expect(info?.mac == nil)
    }

    @Test func missingChecksumIsEmpty() async throws {
        let t = StubTransport()
        await t.respond("GET", "/v1/updates", status: 200, json: #"{"mac":{"version":"0.2.0","url":"https://x"}}"#)
        #expect(try await client(t).updates()?.mac?.sha256 == "")
    }

    @Test func olderServerAnswers404() async throws {
        let t = StubTransport()
        await t.respond("GET", "/v1/updates", status: 404, json: #"{"error":{"code":"not_found","message":"x"}}"#)
        #expect(try await client(t).updates() == nil)
    }
}
