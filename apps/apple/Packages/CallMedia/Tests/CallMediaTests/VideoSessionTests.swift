@preconcurrency import XCTest
import AppCore
import CallCore
@preconcurrency import WebRTC
@testable import CallMedia

/// Needs the WebRTC XCFramework (Mac CI).
final class VideoSessionTests: XCTestCase {
    final class Sink: NSObject, RTCVideoRenderer, @unchecked Sendable {
        func setSize(_ size: CGSize) {}
        func renderFrame(_ frame: RTCVideoFrame?) {}
    }

    /// A session with no ICE servers configures, and closing it finishes the event stream.
    func testConfigureWithoutIceServersThenCloseFinishesEvents() async throws {
        let s = WebRTCMediaSession()
        try await s.configure(iceServers: [], policy: .all, video: false)
        await s.close()
        var n = 0
        for await _ in s.events { n += 1 }   // returns only if the stream is finished
        XCTAssertGreaterThanOrEqual(n, 0)
    }

    func testRenderersAttachAndDetach() async throws {
        let s = WebRTCMediaSession()
        try await s.configure(iceServers: [], policy: .all, video: true)
        let remote = Sink(), local = Sink()
        s.addRemoteRenderer(remote); s.addLocalRenderer(local)
        XCTAssertEqual(s.rendererCountsForTesting.remote, 1)
        XCTAssertEqual(s.rendererCountsForTesting.local, 1)
        s.removeRemoteRenderer(remote); s.removeLocalRenderer(local)
        XCTAssertEqual(s.rendererCountsForTesting.remote, 0)
        XCTAssertEqual(s.rendererCountsForTesting.local, 0)
        await s.close()
    }

    /// With the camera not running (video never turned on) switching does nothing and does not crash; a Mac cannot switch at all.
    func testSwitchCameraWithoutCaptureIsSafe() async throws {
        let s = WebRTCMediaSession()
        try await s.configure(iceServers: [], policy: .all, video: true)
        await s.switchCamera()
        #if os(macOS)
        XCTAssertFalse(WebRTCMediaSession.canSwitchCamera)
        #endif
        await s.close()
    }

    /// A caller's video call shows the stage from ringing: a preview view added before `configure` is attached once the
    /// video track exists.
    func testLocalRendererAddedBeforeConfigureIsAttachedAfter() async throws {
        let s = WebRTCMediaSession()
        let local = Sink()
        s.addLocalRenderer(local)
        XCTAssertEqual(s.localAttachmentsForTesting, 0)   // no track yet
        try await s.configure(iceServers: [], policy: .all, video: true)
        XCTAssertEqual(s.rendererCountsForTesting.local, 1)
        XCTAssertEqual(s.localAttachmentsForTesting, 1)
        await s.close()
    }

    /// An audio call still has a video track and line (so video can start mid-call): a local renderer attaches at once,
    /// and adding renderers and switching the camera before video is on is harmless.
    func testRendererOnAudioOnlySessionIsHarmless() async throws {
        let s = WebRTCMediaSession()
        try await s.configure(iceServers: [], policy: .all, video: false)
        let r = Sink()
        s.addLocalRenderer(r); s.addRemoteRenderer(r)
        XCTAssertEqual(s.localAttachmentsForTesting, 1)
        await s.switchCamera()
        await s.close()
    }

    /// An audio-call session negotiates a video line too, so `setVideo` has something to turn on later.
    func testAudioOnlyOfferContainsVideoSection() async throws {
        let a = WebRTCMediaSession()
        try await a.configure(iceServers: [], policy: .all, video: false)
        let offer = try await a.makeOffer(receive: .for(.balanced), iceRestart: false)
        XCTAssertTrue(offer.contains("m=audio"))
        XCTAssertTrue(offer.contains("m=video"))
        await a.close()
    }

    /// Splits SDP into its m-sections (each starts at an `m=` line; session-level lines before the first are dropped).
    private static func mSections(_ sdp: String) -> [String] {
        var sections: [String] = []
        for line in sdp.components(separatedBy: "\n") {
            let l = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if l.hasPrefix("m=") { sections.append(l) } else if !sections.isEmpty { sections[sections.count - 1] += "\n" + l }
        }
        return sections
    }

    /// The answering side must send too. A transceiver made with `addTransceiver` is not reused for a remote offer,
    /// which left the answer `recvonly`; senders made with `add(track)` give `sendrecv` in every section.
    private func assertAnswerIsSendRecv(offererVideo: Bool, answererVideo: Bool) async throws {
        let a = WebRTCMediaSession(), b = WebRTCMediaSession()
        try await a.configure(iceServers: [], policy: .all, video: offererVideo)
        try await b.configure(iceServers: [], policy: .all, video: answererVideo)
        let p = AudioProfile.for(.balanced)
        let offer = try await a.makeOffer(receive: p, iceRestart: false)
        let answer = try await b.acceptOffer(offer, send: p, receive: p)
        let sections = Self.mSections(answer)
        XCTAssertEqual(sections.count, 2, answer)
        for m in sections { XCTAssertTrue(m.contains("a=sendrecv"), m) }
        XCTAssertFalse(answer.contains("a=recvonly"), answer)
        await a.close(); await b.close()
    }

    func testAnswerIsSendRecvForAudioCalls() async throws {
        try await assertAnswerIsSendRecv(offererVideo: false, answererVideo: false)
    }

    func testAnswerIsSendRecvForVideoCalls() async throws {
        try await assertAnswerIsSendRecv(offererVideo: true, answererVideo: true)
    }

    /// Turning video on in a session configured as audio-only works (no crash, no offer needed) and turning it off again too.
    func testSetVideoOnAudioOnlySessionIsHarmless() async throws {
        let s = WebRTCMediaSession()
        try await s.configure(iceServers: [], policy: .all, video: false)
        await s.setVideo(nil, ceiling: .balanced)
        await s.close()
    }
}
