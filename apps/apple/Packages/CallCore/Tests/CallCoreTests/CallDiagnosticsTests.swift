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

    @Test func audioStats() {
        #expect(CallDiagnostics.audioStatsLine([RawStat(id: "v", type: "outbound-rtp", strings: ["kind": "video"])]) == nil)
        let line = CallDiagnostics.audioStatsLine([
            RawStat(id: "o", type: "outbound-rtp", numbers: ["bytesSent": 1000, "packetsSent": 12], strings: ["kind": "audio"]),
            RawStat(id: "i", type: "inbound-rtp", numbers: ["bytesReceived": 900, "packetsReceived": 11, "audioLevel": 0.25,
                    "concealedSamples": 480, "totalSamplesReceived": 96000], strings: ["kind": "audio", "address": "203.0.113.9"]),
            RawStat(id: "m", type: "media-source", numbers: ["audioLevel": 0.5], strings: ["kind": "audio"]),
        ])
        #expect(line == "audioStats out[bytesSent=1000 packetsSent=12 srcLevel=0.500] "
                + "in[bytesReceived=900 packetsReceived=11 audioLevel=0.250 concealedSamples=480 totalSamplesReceived=96000]")
        #expect(!(line ?? "").contains("203.0"))
        #expect(CallDiagnostics.audioStatsLine([RawStat(id: "o", type: "outbound-rtp", strings: ["kind": "audio"])])
                == "audioStats out[bytesSent=nil packetsSent=nil srcLevel=nil] in[bytesReceived=nil packetsReceived=nil audioLevel=nil concealedSamples=nil totalSamplesReceived=nil]")
    }

    @Test func audioSessionAndGateLines() {
        #expect(CallDiagnostics.audioSessionLine(active: true, enabled: false, category: "playAndRecord", mode: "voiceChat", route: "Receiver")
                == "calls.audioSession active=true enabled=false category=playAndRecord mode=voiceChat route=Receiver")
        #expect(MediaLogic.audioOpenLine(ok: true, sendActive: true) == "calls.audio open ok sendActive=true")
        #expect(MediaLogic.audioOpenLine(ok: true, sendActive: false) == "calls.audio open fail sendActive=false")
        #expect(MediaLogic.audioOpenLine(ok: false, sendActive: false, noEncodings: true) == "calls.audio open fail sendActive=false noEncodings")
        #expect(MediaLogic.needsEncodingWrite(encodingsActive: [false], want: true))
        #expect(!MediaLogic.needsEncodingWrite(encodingsActive: [true, true], want: true))
        #expect(!MediaLogic.needsEncodingWrite(encodingsActive: [], want: true))
    }

    @Test func videoStats() {
        #expect(CallDiagnostics.videoStatsLine([RawStat(id: "a", type: "outbound-rtp", strings: ["kind": "audio"])]) == nil)
        let line = CallDiagnostics.videoStatsLine([
            RawStat(id: "o", type: "outbound-rtp", numbers: ["bytesSent": 1000, "framesEncoded": 5, "framesSent": 4, "targetBitrate": 90000,
                                                           "frameWidth": 320, "frameHeight": 180, "framesPerSecond": 14.6,
                                                           "qualityLimitationResolutionChanges": 2],
                    strings: ["kind": "video", "encoderImplementation": "VideoToolbox", "qualityLimitationReason": "none"]),
            RawStat(id: "i", type: "inbound-rtp", numbers: ["bytesReceived": 500, "framesReceived": 9, "framesDecoded": 8, "pliCount": 1,
                                                          "framesPerSecond": 29.7, "freezeCount": 3, "totalFreezesDuration": 1.25,
                                                          "framesDropped": 4, "nackCount": 7],
                    strings: ["kind": "video", "decoderImplementation": "VideoToolbox"]),
            RawStat(id: "t", type: "transport", strings: ["selectedCandidatePairId": "p"]),
            RawStat(id: "p", type: "candidate-pair", numbers: ["availableOutgoingBitrate": 75000]),
        ])
        #expect(line == "videoStats out[bytesSent=1000 framesEncoded=5 framesSent=4 encoder=VideoToolbox limit=none target=90000 size=320x180 "
                + "fps=15 resChanges=2] "
                + "in[bytesReceived=500 framesReceived=9 framesDecoded=8 pli=1 decoder=VideoToolbox fps=30 freezes=3 freezeSecs=1.25 "
                + "dropped=4 nack=7] availableOutgoing=75000 "
                + "loss=nil jitterMs=nil rttMs=nil targetKbps=nil sentKbps=nil")
        let withStats = CallDiagnostics.videoStatsLine(
            [RawStat(id: "o", type: "outbound-rtp", strings: ["kind": "video"])],
            derived: MediaStats(roundTripTime: 0.0324, jitter: 0.0071, videoLossFraction: 0.0134, videoSentBps: 412_000, videoTargetBps: 650_000))
        #expect(withStats?.hasSuffix("loss=1.3 jitterMs=7 rttMs=32 targetKbps=650 sentKbps=412") == true)
        #expect(TierChange(from: .p540, to: .p720, reason: .healthy).logLine == "tier p540->p720 reason=healthy")
        #expect(TierChange(from: .p180, to: nil, reason: .estimate).logLine == "tier p180->off reason=estimate")
    }

    @Test func videoStatsMissingFieldsReadNil() {
        let line = CallDiagnostics.videoStatsLine([RawStat(id: "o", type: "outbound-rtp", strings: ["kind": "video"])])
        #expect(line?.contains("fps=nil resChanges=nil]") == true)
        #expect(line?.contains("in[bytesReceived=nil framesReceived=nil framesDecoded=nil pli=nil decoder=nil fps=nil freezes=nil freezeSecs=nil dropped=nil nack=nil]") == true)
    }

    private func pathStats(local: String, remote: String, proto: String = "udp", rtt: Double? = 0.0434) -> [RawStat] {
        [
            RawStat(id: "t", type: "transport", strings: ["selectedCandidatePairId": "p"]),
            RawStat(id: "p", type: "candidate-pair", numbers: rtt.map { ["currentRoundTripTime": $0] } ?? [:],
                    strings: ["localCandidateId": "l", "remoteCandidateId": "r"]),
            RawStat(id: "l", type: "local-candidate", strings: ["candidateType": local, "protocol": proto, "address": "192.0.2.1", "ip": "192.0.2.1"]),
            RawStat(id: "r", type: "remote-candidate", strings: ["candidateType": remote, "protocol": proto, "address": "198.51.100.2"]),
        ]
    }

    @Test func icePathLineHasTypesOnly() {
        let line = CallDiagnostics.icePathLine(pathStats(local: "srflx", remote: "relay"))
        #expect(line == "icePath local=srflx remote=relay proto=udp localFam=v4 remoteFam=v4 localNet=unknown relayProto=none rtt=43")
        #expect(CallDiagnostics.icePathLine(pathStats(local: "host", remote: "host", proto: "tcp", rtt: nil)) == "icePath local=host remote=host proto=tcp localFam=v4 remoteFam=v4 localNet=unknown relayProto=none rtt=nil")
        #expect(line?.contains("192") != true)
    }

    @Test func icePathRelayAddsClientLeg() {
        var stats = pathStats(local: "relay", remote: "host")
        stats[2].strings["relayProtocol"] = "tls"
        #expect(CallDiagnostics.icePathLine(stats) == "icePath local=relay remote=host proto=udp localFam=v4 remoteFam=v4 localNet=unknown relayProto=tls rtt=43")
        stats[2].strings["relayProtocol"] = "10.0.0.1"
        #expect(CallDiagnostics.icePathLine(stats) == "icePath local=relay remote=host proto=udp localFam=v4 remoteFam=v4 localNet=unknown relayProto=unknown rtt=43")
        stats[2].strings["relayProtocol"] = nil
        #expect(CallDiagnostics.icePathLine(stats) == "icePath local=relay remote=host proto=udp localFam=v4 remoteFam=v4 localNet=unknown relayProto=unknown rtt=43")
        // Not logged for non-relay local candidates.
        var host = pathStats(local: "host", remote: "relay")
        host[2].strings["relayProtocol"] = "udp"
        #expect(CallDiagnostics.icePathLine(host) == "icePath local=host remote=relay proto=udp localFam=v4 remoteFam=v4 localNet=unknown relayProto=none rtt=43")
    }

    @Test func icePathTrackerSeesRelayLegChange() {
        var t = IcePathTracker()
        var a = pathStats(local: "relay", remote: "host"); a[2].strings["relayProtocol"] = "udp"
        var b = a; b[2].strings["relayProtocol"] = "tcp"
        #expect(t.update(a) != nil)
        #expect(t.update(b) != nil)
    }

    @Test func icePathUnknownValuesAreNotEchoed() {
        let line = CallDiagnostics.icePathLine(pathStats(local: "203.0.113.9", remote: "host", proto: "weird"))
        #expect(line == "icePath local=unknown remote=host proto=unknown localFam=v4 remoteFam=v4 localNet=unknown relayProto=none rtt=43")
    }

    @Test func icePathNilWithoutSelectedPair() {
        #expect(CallDiagnostics.icePathLine([]) == nil)
        #expect(CallDiagnostics.icePathLine([RawStat(id: "t", type: "transport")]) == nil)
    }

    @Test func icePathTrackerLogsOnlyOnChange() {
        var t = IcePathTracker()
        #expect(t.update(pathStats(local: "host", remote: "host")) == "icePath local=host remote=host proto=udp localFam=v4 remoteFam=v4 localNet=unknown relayProto=none rtt=43")
        #expect(t.update(pathStats(local: "host", remote: "host", rtt: 0.05)) == nil)   // same path, new rtt
        #expect(t.update([]) == nil)
        #expect(t.update(pathStats(local: "relay", remote: "host")) == "icePath local=relay remote=host proto=udp localFam=v4 remoteFam=v4 localNet=unknown relayProto=unknown rtt=43")
        #expect(t.update(pathStats(local: "host", remote: "host")) != nil)
    }

    @Test func iceStateLine() {
        #expect(CallDiagnostics.iceStateLine(.disconnected) == "iceState disconnected")
        #expect(CallDiagnostics.iceStateLine(.connected) == "iceState connected")
    }

    @Test func icePathFamilyAndNetwork() {
        var stats = pathStats(local: "host", remote: "srflx")
        stats[2].strings["address"] = "2001:db8::1"
        stats[2].strings["networkType"] = "cellular"
        let line = CallDiagnostics.icePathLine(stats)
        #expect(line == "icePath local=host remote=srflx proto=udp localFam=v6 remoteFam=v4 localNet=cellular relayProto=none rtt=43")
        stats[2].strings["networkType"] = "203.0.113.9"
        #expect(CallDiagnostics.icePathLine(stats)?.contains("localNet=unknown") == true)
        #expect(line?.contains("2001") != true && line?.contains("198.51") != true)
    }

    @Test func candidateCountsHaveNoAddresses() {
        let stats = [
            RawStat(id: "a", type: "local-candidate", strings: ["candidateType": "host", "address": "192.0.2.1", "port": "5000"]),
            RawStat(id: "b", type: "local-candidate", strings: ["candidateType": "host", "address": "2001:db8::1"]),
            RawStat(id: "c", type: "local-candidate", strings: ["candidateType": "srflx", "address": "203.0.113.5"]),
            RawStat(id: "d", type: "local-candidate", strings: ["candidateType": "relay", "address": "198.51.100.7"]),
            RawStat(id: "e", type: "remote-candidate", strings: ["candidateType": "host", "address": "2001:db8::9"]),
        ]
        #expect(CallDiagnostics.candidateCountsLine(stats, remote: false) == "iceCandidates host=2 srflx=1 relay=1 v6=1")
        #expect(CallDiagnostics.candidateCountsLine(stats, remote: true) == "iceRemoteCandidates host=1 srflx=0 relay=0 v6=1")
        #expect(CallDiagnostics.candidateCountsLine([], remote: true) == nil)
    }

    @Test func networkLine() {
        #expect(CallDiagnostics.networkLine(from: "wifi", to: "cellular") == "callNetwork wifi->cellular")
    }
}
