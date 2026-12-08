import Testing
@testable import CallCore

@Suite struct CallDiagnosticsTests {
    private let sdp = "v=0\r\na=group:BUNDLE 0 1\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111 63\r\na=sendrecv\r\n"
        + "m=video 0 UDP/TLS/RTP/SAVPF 102 103\r\na=mid:1\r\na=recvonly\r\n"

    @Test func parsesSections() {
        let s = CallDiagnostics.mediaSections(sdp: sdp)
        #expect(s == [
            .init(kind: "audio", port: "set", direction: "sendrecv", payloadTypes: ["111", "63"]),
            .init(kind: "video", port: "0", direction: "recvonly", payloadTypes: ["102", "103"]),
        ])
    }

    @Test func missingDirectionDefaultsAndSessionLevelInherits() {
        #expect(CallDiagnostics.mediaSections(sdp: "m=video 9 X 96\n")[0].direction == "sendrecv")
        #expect(CallDiagnostics.mediaSections(sdp: "a=inactive\nm=video 9 X 96\n")[0].direction == "inactive")
    }

    @Test func summaryLine() {
        #expect(CallDiagnostics.sdpSummary("local offer", sdp: sdp)
                == "local offer: video port=0 dir=recvonly pt=102,103 | audio port=set dir=sendrecv pt=111,63")
        #expect(CallDiagnostics.sdpSummary("x", sdp: "m=audio 9 X 111\n") == "x: video none | audio port=set dir=sendrecv pt=111")
    }

    @Test func videoStats() {
        #expect(CallDiagnostics.videoStatsLine([RawStat(id: "a", type: "outbound-rtp", strings: ["kind": "audio"])]) == nil)
        let line = CallDiagnostics.videoStatsLine([
            RawStat(id: "o", type: "outbound-rtp", numbers: ["bytesSent": 1000, "framesEncoded": 5, "framesSent": 4, "targetBitrate": 90000,
                                                           "frameWidth": 320, "frameHeight": 180],
                    strings: ["kind": "video", "encoderImplementation": "VideoToolbox", "qualityLimitationReason": "none"]),
            RawStat(id: "t", type: "transport", strings: ["selectedCandidatePairId": "p"]),
            RawStat(id: "p", type: "candidate-pair", numbers: ["availableOutgoingBitrate": 75000]),
        ])
        #expect(line == "videoStats out[bytesSent=1000 framesEncoded=5 framesSent=4 encoder=VideoToolbox limit=none target=90000 size=320x180] "
                + "in[bytesReceived=nil framesReceived=nil framesDecoded=nil pli=nil decoder=nil] availableOutgoing=75000")
    }
}
