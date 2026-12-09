package org.example.app.calls.quality

import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.double
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonPrimitive
import org.example.app.calls.policy.IceState
import org.example.app.calls.policy.VideoTier
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class CallQualityRecorderTest {
    private fun recorder(role: CallRole = CallRole.Caller) =
        CallQualityRecorder(role, startedAtMs = 1_700_000_000_000L, setupStartMs = 1_000L).also {
            it.setContext(NetKind.Wifi, DataModeWord.Balanced)
        }

    private fun sample(
        rtt: Int? = null, loss: Double = 0.0, local: PathType? = null, remote: PathType? = null, proto: RelayProto? = null,
        pairChanges: Int? = null, freezes: Int = 0, freezeMs: Long = 0, limit: SendLimit? = null, captureStarts: Int = 0,
    ) = QualitySample(rtt, loss, local, remote, proto, pairChanges, freezes, freezeMs, limit, captureStarts)

    private fun CallQualityRecorder.end(at: Long = 20_000L, outcome: CallOutcome = CallOutcome.Connected, why: CallEndWhy = CallEndWhy.Hangup) =
        finish(at, outcome, why)

    @Test
    fun setupAndDuration() {
        val r = recorder()
        r.iceState(3_500L, IceState.Checking)
        r.iceState(4_000L, IceState.Connected)
        r.iceState(5_000L, IceState.Completed)
        val rec = r.end(at = 64_000L)
        assertEquals(3_000, rec.setupMs)
        assertEquals(60, rec.durationS)
    }

    @Test
    fun neverConnected() {
        val rec = recorder().end(at = 9_000L, outcome = CallOutcome.Missed, why = CallEndWhy.Timeout)
        assertNull(rec.setupMs)
        assertEquals(0, rec.durationS)
        assertNull(rec.rttMs)
        assertNull(rec.lossPct)
        assertNull(rec.pathLocal)
    }

    @Test
    fun medianRttOddAndEven() {
        val odd = recorder()
        listOf(50, 10, 200).forEachIndexed { i, v -> odd.stats(5_000L + i * 2_000L, sample(rtt = v)) }
        assertEquals(50, odd.end().rttMs)
        val even = recorder()
        listOf(10, 20, 30, 41).forEachIndexed { i, v -> even.stats(5_000L + i * 2_000L, sample(rtt = v)) }
        assertEquals(25, even.end().rttMs) // (20 + 30) / 2
    }

    @Test
    fun highestTenSecondLoss() {
        val r = recorder()
        // window 1 (0-10 s after the first sample): 0, 10 -> mean 5; window 2: 40, 20 -> 30; window 3: 0
        val at = 5_000L
        r.stats(at, sample(loss = 0.0))
        r.stats(at + 2_000, sample(loss = 10.0))
        r.stats(at + 10_000, sample(loss = 40.0))
        r.stats(at + 12_000, sample(loss = 20.0))
        r.stats(at + 20_000, sample(loss = 0.0))
        r.stats(at + 22_000, sample(loss = 0.0))
        assertEquals(30.0, r.end().lossPct)
    }

    @Test
    fun lossIsNullWithoutSamplesAndClamped() {
        assertNull(recorder().end().lossPct)
        val r = recorder()
        r.stats(5_000L, sample(loss = 250.0))
        r.stats(7_000L, sample(loss = 250.0))
        assertEquals(100.0, r.end().lossPct)
    }

    @Test
    fun lastPairAndChanges() {
        val r = recorder()
        r.stats(5_000L, sample(local = PathType.Srflx, remote = PathType.Host))
        r.stats(7_000L, sample(local = PathType.Relay, remote = PathType.Host, proto = RelayProto.Udp))
        r.stats(9_000L, sample(local = PathType.Relay, remote = PathType.Srflx, proto = RelayProto.Tls))
        val rec = r.end()
        assertEquals(PathType.Relay, rec.pathLocal)
        assertEquals(PathType.Srflx, rec.pathRemote)
        assertEquals(RelayProto.Tls, rec.relayProto)
        assertEquals(2, rec.pathChanges)
    }

    @Test
    fun pairChangeCounterCountsChangesAfterTheFirst() {
        val r = recorder()
        r.stats(5_000L, sample(local = PathType.Host, remote = PathType.Host, pairChanges = 1))
        r.stats(7_000L, sample(local = PathType.Host, remote = PathType.Host, pairChanges = 3))
        assertEquals(2, r.end().pathChanges)
    }

    @Test
    fun relayProtoOnlyForRelayLocal() {
        val r = recorder()
        r.stats(5_000L, sample(local = PathType.Srflx, remote = PathType.Relay, proto = RelayProto.Udp))
        val rec = r.end()
        assertNull(rec.relayProto)
        assertEquals(PathType.Srflx, rec.pathLocal)
    }

    @Test
    fun iceDisconnectsCountLeavingConnected() {
        val r = recorder()
        r.iceState(4_000L, IceState.Connected)
        r.iceState(5_000L, IceState.Disconnected)
        r.iceState(5_500L, IceState.Failed) // still the same loss of connection
        r.iceState(6_000L, IceState.Connected)
        r.iceState(7_000L, IceState.Disconnected)
        r.iceState(8_000L, IceState.Closed)
        assertEquals(2, r.end().iceDisconnects)
    }

    @Test
    fun tiersAndChanges() {
        val r = recorder()
        r.tierSent(VideoTier.P360)
        r.tierSent(VideoTier.P360)
        r.tierSent(VideoTier.P720)
        r.tierSent(VideoTier.P270)
        val rec = r.end()
        assertEquals(QualityTier.P720, rec.topTier)
        assertEquals(QualityTier.P180, rec.lowTier) // p270 is not in the server's set: reported as the next tier down
        assertEquals(2, rec.tierChanges) // 360 -> 720, 720 -> 270; the first send is not a change
    }

    @Test
    fun noTiersMeansNoTierFields() {
        val rec = recorder().end()
        assertNull(rec.topTier)
        assertNull(rec.lowTier)
        assertEquals(0, rec.tierChanges)
    }

    @Test
    fun limitIsTheMostCommon() {
        val r = recorder()
        listOf(SendLimit.None, SendLimit.Cpu, SendLimit.Cpu, SendLimit.Bandwidth, null).forEachIndexed { i, l ->
            r.stats(5_000L + i * 2_000L, sample(limit = l))
        }
        assertEquals(SendLimit.Cpu, r.end().limit)
        assertNull(recorder().end().limit)
    }

    @Test
    fun freezesAndCaptureRestartsUseTheLastCumulativeValues() {
        val r = recorder()
        r.stats(5_000L, sample(freezes = 1, freezeMs = 300, captureStarts = 1))
        r.stats(7_000L, sample(freezes = 3, freezeMs = 1_250, captureStarts = 3))
        val rec = r.end()
        assertEquals(3, rec.freezeCount)
        assertEquals(1_250L, rec.freezeMs)
        assertEquals(2, rec.captureRestarts)
        assertEquals(0, recorder().end().captureRestarts)
    }

    @Test
    fun videoFlagAndContext() {
        val r = recorder(CallRole.Callee)
        assertFalse(r.end().video)
        val v = recorder()
        v.videoOn()
        val rec = v.end()
        assertTrue(rec.video)
        assertEquals(NetKind.Wifi, rec.network)
        assertEquals(DataModeWord.Balanced, rec.dataMode)
    }

    @Test
    fun jsonHasExactlyTheSpecFields() {
        val r = recorder()
        r.videoOn()
        r.iceState(4_000L, IceState.Connected)
        r.tierSent(VideoTier.P540)
        r.stats(5_000L, sample(rtt = 30, loss = 1.5, local = PathType.Relay, remote = PathType.Host, proto = RelayProto.Tcp, freezes = 1, freezeMs = 40, limit = SendLimit.None))
        val json: JsonObject = r.end(at = 14_000L).toJson()
        val allowed = setOf(
            "startedAt", "role", "video", "outcome", "endReason", "setupMs", "durationS", "pathLocal", "pathRemote", "relayProto",
            "pathChanges", "iceDisconnects", "rttMs", "lossPct", "freezeCount", "freezeMs", "tierChanges", "captureRestarts",
            "topTier", "lowTier", "limit", "network", "dataMode",
        )
        assertEquals(allowed, json.keys)
        assertEquals("2023-11-14T22:13:20Z", json["startedAt"]!!.jsonPrimitive.content)
        assertEquals("caller", json["role"]!!.jsonPrimitive.content)
        assertTrue(json["video"]!!.jsonPrimitive.boolean)
        assertEquals("connected", json["outcome"]!!.jsonPrimitive.content)
        assertEquals("hangup", json["endReason"]!!.jsonPrimitive.content)
        assertEquals(3_000, json["setupMs"]!!.jsonPrimitive.int)
        assertEquals(10, json["durationS"]!!.jsonPrimitive.int)
        assertEquals("relay", json["pathLocal"]!!.jsonPrimitive.content)
        assertEquals("tcp", json["relayProto"]!!.jsonPrimitive.content)
        assertEquals(1.5, json["lossPct"]!!.jsonPrimitive.double)
        assertEquals("p540", json["topTier"]!!.jsonPrimitive.content)
        assertEquals("none", json["limit"]!!.jsonPrimitive.content)
        assertEquals("wifi", json["network"]!!.jsonPrimitive.content)
        assertEquals("balanced", json["dataMode"]!!.jsonPrimitive.content)
    }

    @Test
    fun jsonOmitsUnknownOptionals() {
        val json = recorder().end(outcome = CallOutcome.Cancelled).toJson()
        for (k in listOf("setupMs", "pathLocal", "pathRemote", "relayProto", "rttMs", "lossPct", "topTier", "lowTier", "limit")) {
            assertFalse(k in json.keys, k)
        }
        assertEquals("cancelled", json["outcome"]!!.jsonPrimitive.content)
        assertEquals(0, json["durationS"]!!.jsonPrimitive.int)
    }

    @Test
    fun wireWordsMatchTheServerSets() {
        assertEquals(setOf("caller", "callee"), CallRole.entries.map { it.wire }.toSet())
        assertEquals(setOf("connected", "failed", "missed", "declined", "cancelled", "busy"), CallOutcome.entries.map { it.wire }.toSet())
        assertEquals(setOf("hangup", "remoteHangup", "iceFailed", "timeout", "signalingLost", "localError", "other"), CallEndWhy.entries.map { it.wire }.toSet())
        assertEquals(setOf("host", "srflx", "prflx", "relay"), PathType.entries.map { it.wire }.toSet())
        assertEquals(setOf("udp", "tcp", "tls"), RelayProto.entries.map { it.wire }.toSet())
        assertEquals(setOf("p180", "p360", "p540", "p720", "p1080"), QualityTier.entries.map { it.wire }.toSet())
        assertEquals(setOf("none", "bandwidth", "cpu"), SendLimit.entries.map { it.wire }.toSet())
        assertEquals(setOf("wifi", "cellular", "wired", "other"), NetKind.entries.map { it.wire }.toSet())
        assertEquals(setOf("high", "balanced", "dataSaver"), DataModeWord.entries.map { it.wire }.toSet())
    }

    @Test
    fun statWordsParse() {
        assertEquals(PathType.Prflx, PathType.fromStat("prflx"))
        assertNull(PathType.fromStat("unknown"))
        assertNull(PathType.fromStat(null))
        assertEquals(RelayProto.Tls, RelayProto.fromStat("tls"))
        assertNull(RelayProto.fromStat("quic"))
        assertEquals(SendLimit.Cpu, SendLimit.fromStat("cpu"))
        assertEquals(SendLimit.None, SendLimit.fromStat("other"))
    }
}
