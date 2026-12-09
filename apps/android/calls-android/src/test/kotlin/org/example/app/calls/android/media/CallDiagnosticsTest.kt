package org.example.app.calls.android.media

import org.example.app.calls.policy.MediaStats
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

class CallDiagnosticsTest {
    private val pairReport = listOf(
        RawStat("T", "transport", strings = mapOf("selectedCandidatePairId" to "P")),
        RawStat(
            "P", "candidate-pair", numbers = mapOf("currentRoundTripTime" to 0.0426),
            strings = mapOf("localCandidateId" to "L", "remoteCandidateId" to "R"),
        ),
        RawStat("L", "local-candidate", strings = mapOf("candidateType" to "srflx", "protocol" to "udp", "ip" to "203.0.113.7")),
        RawStat("R", "remote-candidate", strings = mapOf("candidateType" to "relay", "protocol" to "udp", "address" to "198.51.100.2")),
    )

    @Test
    fun videoStatsLineCarriesTheQualityFigures() {
        val report = listOf(RawStat("VO", "outbound-rtp", strings = mapOf("kind" to "video")))
        val m = MediaStats(
            videoLossFraction = 0.0123, jitter = 0.0042, roundTripTime = 0.0426, videoTargetBitrate = 812_345.0, videoSentBitrate = 401_500.0,
        )
        val line = CallDiagnostics.videoStatsLine(report, m)!!
        assertTrue("loss=1.2 jitterMs=4.2 rttMs=43 targetKbps=812 sentKbps=402" in line, line)
        assertTrue("loss=nil jitterMs=nil rttMs=nil targetKbps=nil sentKbps=nil" in CallDiagnostics.videoStatsLine(report)!!)
    }

    @Test
    fun icePathNamesTypesProtocolAndRttOnly() {
        val line = CallDiagnostics.icePathLine(pairReport)
        assertEquals("icePath local=srflx remote=relay proto=udp rtt=43", line)
        assertTrue("203" !in line!! && "198" !in line)
    }

    @Test
    fun icePathFallsBackToNominatedSucceededPair() {
        val report = pairReport.filter { it.type != "transport" }.map {
            if (it.id == "P") it.copy(numbers = it.numbers + ("nominated" to 1.0), strings = it.strings + ("state" to "succeeded")) else it
        }
        assertEquals("icePath local=srflx remote=relay proto=udp rtt=43", CallDiagnostics.icePathLine(report))
    }

    @Test
    fun icePathIsNullWithoutAPairAndUnknownWhenCandidatesAreMissing() {
        assertNull(CallDiagnostics.icePathLine(emptyList()))
        val noCandidates = pairReport.filter { it.type == "transport" || it.type == "candidate-pair" }
        assertEquals("icePath local=unknown remote=unknown proto=unknown rtt=43", CallDiagnostics.icePathLine(noCandidates))
    }

    @Test
    fun icePathWithoutRttReadsNil() {
        val report = pairReport.map { if (it.id == "P") it.copy(numbers = emptyMap()) else it }
        assertEquals("icePath local=srflx remote=relay proto=udp rtt=nil", CallDiagnostics.icePathLine(report))
    }

    @Test
    fun iceStateLine() {
        assertEquals("iceState CONNECTED", CallDiagnostics.iceStateLine("CONNECTED"))
    }

    @Test
    fun videoStatsIsNullWithoutAVideoStream() {
        assertNull(CallDiagnostics.videoStatsLine(listOf(RawStat("a", "outbound-rtp", strings = mapOf("kind" to "audio")))))
    }

    @Test
    fun videoStatsCarriesFreezeAndLimitationFields() {
        val line = CallDiagnostics.videoStatsLine(
            listOf(
                RawStat(
                    "o", "outbound-rtp",
                    numbers = mapOf(
                        "bytesSent" to 1000.0, "framesEncoded" to 5.0, "framesSent" to 4.0, "targetBitrate" to 90000.0,
                        "frameWidth" to 320.0, "frameHeight" to 180.0, "framesPerSecond" to 14.6, "qualityLimitationResolutionChanges" to 2.0,
                    ),
                    strings = mapOf("kind" to "video", "encoderImplementation" to "MediaCodec", "qualityLimitationReason" to "bandwidth"),
                ),
                RawStat(
                    "i", "inbound-rtp",
                    numbers = mapOf(
                        "bytesReceived" to 2000.0, "framesReceived" to 9.0, "framesDecoded" to 8.0, "pliCount" to 1.0, "framesPerSecond" to 24.0,
                        "freezeCount" to 3.0, "totalFreezesDuration" to 1.2346, "framesDropped" to 2.0, "nackCount" to 7.0,
                    ),
                    strings = mapOf("kind" to "video", "decoderImplementation" to "libvpx"),
                ),
                RawStat("t", "transport", strings = mapOf("selectedCandidatePairId" to "p")),
                RawStat("p", "candidate-pair", numbers = mapOf("availableOutgoingBitrate" to 75000.0)),
            ),
        )
        assertEquals(
            "videoStats out[bytesSent=1000 framesEncoded=5 framesSent=4 encoder=MediaCodec limit=bandwidth target=90000 size=320x180 " +
                "fps=15 limitChanges=2] in[bytesReceived=2000 framesReceived=9 framesDecoded=8 pli=1 decoder=libvpx fps=24 freezes=3 " +
                "freezeSecs=1.235 dropped=2 nack=7] availableOutgoing=75000 loss=nil jitterMs=nil rttMs=nil targetKbps=nil sentKbps=nil",
            line,
        )
    }

    @Test
    fun videoStatsMissingFieldsReadNil() {
        val line = CallDiagnostics.videoStatsLine(listOf(RawStat("i", "inbound-rtp", strings = mapOf("kind" to "video"))))!!
        assertTrue("freezes=nil freezeSecs=nil dropped=nil nack=nil" in line)
        assertTrue("availableOutgoing=nil loss=nil" in line)
    }
}
