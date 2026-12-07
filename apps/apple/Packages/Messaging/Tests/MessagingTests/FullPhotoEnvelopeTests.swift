import AppCore
import Foundation
import Testing
@testable import Messaging

private let smallJPEG = Data([0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x0B, 0x08, 0x01, 0x00, 0x01, 0x00, 0x01, 0x01, 0x11, 0x00]) + Data(count: 100)
private let ref = FullPhotoRef(id: "att_1", key: Data(repeating: 3, count: 32), sha256: String(repeating: "0f", count: 32),
                               size: 1_200_000, w: 1600, h: 900)

@Suite struct FullPhotoEnvelopeTests {
    @Test func fullRoundTripsOnAProfileWithAPhoto() {
        let env = ContentEnvelope(id: "p", at: 1, body: .profile(name: "Ann", photo: smallJPEG, ver: 4), full: ref)
        let decoded = ContentEnvelope.decode(env.encoded())
        #expect(decoded.full == ref)
        #expect(decoded.body == .profile(name: "Ann", photo: smallJPEG, ver: 4))
    }

    @Test func fullIsWrittenWithTheSpecKeys() throws {
        let env = ContentEnvelope(id: "p", at: 1, body: .profile(name: "Ann", photo: smallJPEG, ver: 4), full: ref)
        let json = try #require(try JSONSerialization.jsonObject(with: env.encoded()) as? [String: Any])
        let full = try #require(json["full"] as? [String: Any])
        #expect(Set(full.keys) == ["id", "key", "sha256", "size", "w", "h"])
        #expect(full["key"] as? String == Data(repeating: 3, count: 32).base64EncodedString())
        #expect(full["sha256"] as? String == ref.sha256)
    }

    @Test func oldPayloadWithoutFullStillParses() {
        let env = ContentEnvelope(id: "p", at: 1, body: .profile(name: "Ann", photo: smallJPEG, ver: 4))
        let decoded = ContentEnvelope.decode(env.encoded())
        #expect(decoded.full == nil)
        #expect(decoded.body == .profile(name: "Ann", photo: smallJPEG, ver: 4))
        #expect(!String(decoding: env.encoded(), as: UTF8.self).contains("\"full\""))
    }

    @Test func aProfileWithoutAPhotoCarriesNoFull() {
        let env = ContentEnvelope(id: "p", at: 1, body: .profile(name: "Ann", photo: nil, ver: 5), full: ref)
        #expect(!String(decoding: env.encoded(), as: UTF8.self).contains("\"full\""))
        // A hostile sender adding `full` to a photo-less profile: the profile is kept, `full` is dropped.
        let raw = #"{"v":1,"id":"p","at":1,"k":"profile","name":"Ann","ver":5,"full":{"id":"a","key":"AA==","sha256":"00","size":1,"w":1,"h":1}}"#
        let decoded = ContentEnvelope.decode(Data(raw.utf8))
        #expect(decoded.body == .profile(name: "Ann", photo: nil, ver: 5))
        #expect(decoded.full == nil)
    }

    @Test func aMalformedFullIsIgnoredAndTheProfileKept() {
        let good = String(decoding: ContentEnvelope(id: "p", at: 1, body: .profile(name: "Ann", photo: smallJPEG, ver: 4), full: ref).encoded(), as: UTF8.self)
        let bad = good.replacingOccurrences(of: "\"id\":\"att_1\"", with: "\"id\":\"../x\"")
        let decoded = ContentEnvelope.decode(Data(bad.utf8))
        #expect(decoded.body == .profile(name: "Ann", photo: smallJPEG, ver: 4))
        #expect(decoded.full == nil)
        let wrongType = good.replacingOccurrences(of: "\"size\":1200000", with: "\"size\":\"big\"")
        #expect(ContentEnvelope.decode(Data(wrongType.utf8)).full == nil)
    }
}
