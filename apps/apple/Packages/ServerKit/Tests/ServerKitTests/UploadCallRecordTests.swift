import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@_spi(Testing) @testable import ServerKit
import ServerKitTesting

@Suite struct UploadCallRecordTests {
    @Test func postsJSONToDiagnosticsCall() async throws {
        let t = StubTransport()
        await t.respond("POST", "/v1/diagnostics/call", status: 204, json: "")
        let body = Data(#"{"role":"caller"}"#.utf8)
        try await makeAuthedClient(t).uploadCallRecord(body)
        let r = await t.requests[0]
        #expect(r.httpMethod == "POST")
        #expect(r.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(r.value(forHTTPHeaderField: "Authorization") != nil)
        #expect(r.httpBody == body)
    }

    @Test func badRequestSurfaces400() async throws {
        let t = StubTransport()
        await t.respond("POST", "/v1/diagnostics/call", status: 400, json: #"{"error":{"code":"bad_request","message":"x"}}"#)
        do { try await makeAuthedClient(t).uploadCallRecord(Data("{}".utf8)); Issue.record("expected failure") }
        catch { #expect(error.status == 400) }
    }

    @Test func knowsWhetherItSendsTheVersionHeader() {
        let store = SessionStore(storage: MemorySessionStorage())
        let with = ServerClient(baseURL: URL(string: "https://chat.test")!, session: store, transport: StubTransport(), appVersion: "ios/0.4.3 (57)")
        let without = ServerClient(baseURL: URL(string: "https://chat.test")!, session: store, transport: StubTransport())
        #expect(with.sendsAppVersion)
        #expect(!without.sendsAppVersion)
    }
}
