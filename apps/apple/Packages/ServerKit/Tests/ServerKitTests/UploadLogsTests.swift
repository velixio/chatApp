import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@_spi(Testing) @testable import ServerKit
import ServerKitTesting

@Suite struct UploadLogsTests {
    @Test func postsJSONToDiagnosticsLogs() async throws {
        let t = StubTransport()
        await t.respond("POST", "/v1/diagnostics/logs", status: 204, json: "")
        let body = Data(#"{"lines":[]}"#.utf8)
        try await makeAuthedClient(t).uploadLogs(body)
        let r = await t.requests[0]
        #expect(r.httpMethod == "POST")
        #expect(r.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(r.value(forHTTPHeaderField: "Authorization") != nil)
        #expect(r.httpBody == body)
    }

    @Test func tooLargeSurfaces413() async throws {
        let t = StubTransport()
        await t.respond("POST", "/v1/diagnostics/logs", status: 413, json: #"{"error":"too_large"}"#)
        do { try await makeAuthedClient(t).uploadLogs(Data("{}".utf8)); Issue.record("expected failure") }
        catch { #expect(error.status == 413) }
    }
}
