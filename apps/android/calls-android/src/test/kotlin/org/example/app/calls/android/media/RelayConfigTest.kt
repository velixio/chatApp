package org.example.app.calls.android.media

import org.example.app.calls.policy.IceTransportPolicy
import org.example.app.calls.session.IceServer
import org.webrtc.PeerConnection
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertSame

class RelayConfigTest {
    private val servers = listOf(IceServer(listOf("turn:t"), "u", "c"))

    @Test fun relayOnlyChangesOnlyTheTransportType() {
        val caller = rtcConfig(servers, IceTransportPolicy.All, caller = true)
        val before = caller.iceCandidatePoolSize
        val out = relayOnlyConfig(caller)
        assertSame(caller, out)
        assertEquals(PeerConnection.IceTransportsType.RELAY, out.iceTransportsType)
        assertEquals(before, out.iceCandidatePoolSize)
        assertEquals(PeerConnection.BundlePolicy.MAXBUNDLE, out.bundlePolicy)
        assertEquals(1, out.iceServers.size)
    }

    @Test fun aPromotedPreviewKeepsItsOwnPoolSize() {
        // A caller's own connection is made with a candidate pool; its preview connections are made without one. After the
        // promotion the session must keep the config the promoted connection was created with.
        val main = rtcConfig(servers, IceTransportPolicy.All, caller = true)
        val preview = rtcConfig(servers, IceTransportPolicy.All)
        assertEquals(2, main.iceCandidatePoolSize)
        assertEquals(0, preview.iceCandidatePoolSize)
        val promoted = relayOnlyConfig(preview)
        assertEquals(0, promoted.iceCandidatePoolSize)
        assertEquals(PeerConnection.IceTransportsType.RELAY, promoted.iceTransportsType)
    }
}
