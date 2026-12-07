import Foundation
import Testing
@testable import AppCore

private let wireNames: [(DataMode, String)] = [
    (.ultraLow, "ultraLow"), (.dataSaver, "dataSaver"), (.balanced, "balanced"), (.high, "high"),
]

@Test func ceilingEncodesAsSpecString() throws {
    for (mode, name) in wireNames {
        let p = CallSignalPayload(kind: .modeChange, callID: "c1", ceiling: mode)
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        let json = String(decoding: try enc.encode(p), as: UTF8.self)
        #expect(json == #"{"callID":"c1","ceiling":"\#(name)","kind":"modeChange"}"#)
    }
}

@Test func ceilingDecodesSpecStrings() throws {
    for (mode, name) in wireNames {
        let json = #"{"kind":"offer","callID":"c1","ceiling":"\#(name)"}"#
        let p = try JSONDecoder().decode(CallSignalPayload.self, from: Data(json.utf8))
        #expect(p.ceiling == mode)
    }
    let none = try JSONDecoder().decode(CallSignalPayload.self, from: Data(#"{"kind":"ring","callID":"c1"}"#.utf8))
    #expect(none.ceiling == nil)
}

@Test func unknownCeilingStringIsRejected() {
    let json = #"{"kind":"offer","callID":"c1","ceiling":"ultra"}"#
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(CallSignalPayload.self, from: Data(json.utf8)) }
}

@Test func integerCeilingIsRejected() {
    let json = #"{"kind":"offer","callID":"c1","ceiling":2}"#
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(CallSignalPayload.self, from: Data(json.utf8)) }
}

@Test func dataModeStorageFormatStaysInteger() throws {
    #expect(String(decoding: try JSONEncoder().encode(ModePreference.fixed(.balanced)), as: UTF8.self).contains("2"))
    #expect(try JSONDecoder().decode(DataMode.self, from: Data("2".utf8)) == .balanced)
}

// MARK: - Early video vectors (docs/protocol/test-vectors/call-signal-preview.json)

private func previewVectors() throws -> [[String: Any]] {
    var url = URL(fileURLWithPath: #filePath)
    for _ in 0..<7 { url.deleteLastPathComponent() }   // Tests/AppCoreTests/file -> repo root
    url.appendPathComponent("docs/protocol/test-vectors/call-signal-preview.json")
    let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    return root["cases"] as! [[String: Any]]
}

@Test func previewVectorsDecodeAndReencodeToTheSameFields() throws {
    let cases = try previewVectors()
    #expect(cases.count == 6)
    for c in cases {
        let p = c["p"] as! [String: Any]
        let data = try JSONSerialization.data(withJSONObject: p)
        let payload = try JSONDecoder().decode(CallSignalPayload.self, from: data)
        let enc = JSONEncoder()
        let back = try JSONSerialization.jsonObject(with: try enc.encode(payload)) as! [String: Any]
        #expect(NSDictionary(dictionary: back) == NSDictionary(dictionary: p), "\(c["name"] ?? "")")
    }
}

@Test func previewFieldsAreTypedAfterDecoding() throws {
    let byName = Dictionary(uniqueKeysWithValues: try previewVectors().map { ($0["name"] as! String, $0["p"] as! [String: Any]) })
    func decode(_ n: String) throws -> CallSignalPayload {
        try JSONDecoder().decode(CallSignalPayload.self, from: JSONSerialization.data(withJSONObject: byName[n]!))
    }
    let ring = try decode("ring with preview")
    #expect(ring.kind == .ring && ring.preview == true)
    #expect(try decode("ring without preview (old caller, or audio call)").preview == nil)
    #expect(try decode("previewOffer").kind == .previewOffer)
    let answer = try decode("previewAnswer")
    #expect(answer.kind == .previewAnswer && answer.toDeviceID == "d5e6f708-1a2b-4c3d-9e4f-5a6b7c8d9e0f")
    let cand = try decode("candidate from caller with toDeviceID (before call.answered)")
    #expect(cand.kind == .candidate && cand.toDeviceID == answer.toDeviceID && cand.candidate != nil)
    #expect(try decode("previewStop").kind == .previewStop)
}

@Test func payloadWithoutPreviewFieldsEncodesAsBefore() throws {
    let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
    let p = CallSignalPayload(kind: .ring, callID: "c1", video: true)
    #expect(String(decoding: try enc.encode(p), as: UTF8.self) == #"{"callID":"c1","kind":"ring","video":true}"#)
}
