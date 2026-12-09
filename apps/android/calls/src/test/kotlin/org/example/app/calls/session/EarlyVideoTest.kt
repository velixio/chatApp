package org.example.app.calls.session

import org.example.app.calls.policy.IceState
import org.example.app.contracts.CallSignalPayload
import org.example.app.contracts.CallSignalPayload.Kind
import org.example.app.core.calls.CallEndReason
import org.example.app.core.calls.CallPhase
import org.example.app.core.calls.NetworkType
import org.example.app.core.settings.CallSettings
import org.example.app.core.settings.UserSettings
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

private const val MY_FP = "sha-256 11:22:33"
private const val PEER_FP = "sha-256 AB:CD:EF"
private const val ME = "myDevice"

private fun previewCtx(
    isContact: Boolean = true, setting: Boolean = true, canShow: Boolean = true, network: NetworkType = NetworkType.Wifi,
) = ctx(isContact, network).copy(
    settings = UserSettings(showVideoBeforeAnswering = setting), canShowPreview = canShow, deviceID = ME,
)

private fun ring(video: Boolean = true, preview: Boolean? = true) = CallSignalPayload(Kind.ring, "c1", video = video, preview = preview)
private fun previewOffer(f: String = PEER_FP, sdpFP: String = f) =
    CallSignalPayload(Kind.previewOffer, "c1", sdp = sdp(sdpFP), dtlsFingerprint = f)
private fun previewAnswer(to: String, f: String = PEER_FP) =
    CallSignalPayload(Kind.previewAnswer, "c1", sdp = sdp(f), dtlsFingerprint = f, toDeviceID = to)
private fun offerPayload(f: String = PEER_FP) = CallSignalPayload(Kind.offer, "c1", sdp = sdp(f), dtlsFingerprint = f)

private fun List<CallEffect>.previewAccepts() = filterIsInstance<CallEffect.PreviewAccept>()
private fun List<CallEffect>.previewCloses() = filterIsInstance<CallEffect.PreviewClose>().map { it.device }
private fun List<CallEffect>.hasOpenAudio() = any { it is CallEffect.OpenAudio }
private fun List<CallEffect>.previewVideos() = filterIsInstance<CallEffect.PreviewVideo>()

/** Early video (docs/protocol/calls.md "Early video"), caller and callee rules. */
class EarlyVideoTest {
    // Callee

    private class Ringing(val m: CallMachine, val fx: MutableList<CallEffect>)

    private fun ringing(context: CallContext = previewCtx(), payload: CallSignalPayload = ring()): Ringing {
        val m = CallMachine(context, PlainSealer(), ManualClock())
        val fx = m.handle(CallEvent.Incoming("c1", bob, "dA", payload)).toMutableList()
        fx += m.handle(CallEvent.LocalOffer(sdp(MY_FP)))
        return Ringing(m, fx)
    }

    private fun List<CallEffect>.sentPreviewOffer() = signal(Kind.previewOffer)

    @Test fun calleeSendsPreviewOfferWhenEverythingHolds() {
        val r = ringing()
        val offer = assertNotNull(r.fx.sentPreviewOffer())
        assertEquals(MY_FP, offer.dtlsFingerprint)
        assertEquals(sdp(MY_FP), offer.sdp)
        assertTrue(r.fx.none { it is CallEffect.SendFrame && it.type == CallFrame.ANSWER })
    }

    @Test fun calleeSendsNoPreviewOfferWhenAnyConditionIsMissing() {
        assertNull(ringing(payload = ring(preview = null)).fx.sentPreviewOffer(), "no preview flag")
        assertNull(ringing(previewCtx(setting = false)).fx.sentPreviewOffer(), "setting off")
        assertNull(ringing(payload = ring(video = false)).fx.sentPreviewOffer(), "audio call")
        assertNull(ringing(previewCtx(isContact = false)).fx.sentPreviewOffer(), "not a contact")
        assertNull(ringing(previewCtx(canShow = false)).fx.sentPreviewOffer(), "cannot show it now")
    }

    @Test fun calleeSendsPreviewOfferLaterWhenItBecomesAbleAndStopsWhenItIsNoLonger() {
        val r = ringing(previewCtx(canShow = false))
        assertNull(r.fx.sentPreviewOffer())
        assertNotNull(r.m.handle(CallEvent.ContextChanged(previewCtx(canShow = true))).sentPreviewOffer())
        // Once out, it is not sent twice.
        assertNull(r.m.handle(CallEvent.ContextChanged(previewCtx(canShow = true, network = NetworkType.Mobile))).sentPreviewOffer())
        val stop = r.m.handle(CallEvent.ContextChanged(previewCtx(canShow = false)))
        assertNotNull(stop.signal(Kind.previewStop))
        assertEquals(false, r.m.state?.isPreviewing)
        // A stopped preview does not start again.
        assertNull(r.m.handle(CallEvent.ContextChanged(previewCtx(canShow = true))).sentPreviewOffer())
    }

    @Test fun calleeStopsWhenTheSettingIsTurnedOffMidRing() {
        val r = ringing()
        assertNotNull(r.m.handle(CallEvent.ContextChanged(previewCtx(setting = false))).signal(Kind.previewStop))
    }

    @Test fun previewAnswerForAnotherDeviceIsDropped() {
        val r = ringing()
        assertTrue(r.m.handle(RemoteSignal(previewAnswer("someoneElse"), "dA")).isEmpty())
        assertTrue(r.m.handle(RemoteSignal(previewAnswer(ME), "dOther")).isEmpty())
        assertFalse(r.m.handle(RemoteSignal(previewAnswer(ME), "dA")).isEmpty())
    }

    @Test fun callerCandidateForAnotherDeviceIsDropped() {
        val r = ringing()
        r.m.handle(RemoteSignal(previewAnswer(ME), "dA"))
        val other = CallSignalPayload(Kind.candidate, "c1", candidate = cand(1), toDeviceID = "someoneElse")
        assertTrue(r.m.handle(RemoteSignal(other, "dA")).isEmpty())
        val mine = other.copy(toDeviceID = ME)
        assertEquals(listOf<CallEffect>(CallEffect.AddCandidate(cand(1))), r.m.handle(RemoteSignal(mine, "dA")))
    }

    @Test fun previewAnswerIsAppliedAndNothingOpensBeforeAccept() {
        val r = ringing()
        val fx = r.m.handle(RemoteSignal(previewAnswer(ME), "dA"))
        assertTrue(fx.hasAcceptAnswer())
        assertEquals(true, r.m.state?.isPreviewing)
        r.fx += fx
        r.fx += r.m.handle(CallEvent.Media(MediaEvent.IceStateChanged(IceState.Connected)))
        assertFalse(r.fx.hasOpenAudio())
        assertTrue(r.fx.videoEffects().isEmpty())
    }

    @Test fun declineWhilePreviewingSendsDeclineAndClosesTheMedia() {
        val r = ringing()
        r.m.handle(RemoteSignal(previewAnswer(ME), "dA"))
        val fx = r.m.handle(CallEvent.Decline)
        assertTrue(fx.sendsFrame(CallFrame.DECLINE))
        assertTrue(fx.any { it is CallEffect.End && it.reason == CallEndReason.Declined })
        assertFalse(fx.hasOpenAudio())
    }

    @Test fun acceptAfterPreviewSendsTheSameOfferOpensAudioAndGoesActive() {
        val r = ringing()
        r.m.handle(RemoteSignal(previewAnswer(ME), "dA"))
        r.m.handle(CallEvent.Media(MediaEvent.IceStateChanged(IceState.Connected)))
        val fx = r.m.handle(CallEvent.Answer(true))
        val answer = fx.filterIsInstance<CallEffect.SendFrame>().first { it.type == CallFrame.ANSWER }
        assertEquals(sdp(MY_FP), answer.payload?.sdp)
        assertTrue(fx.indexOf(answer) < fx.indexOf(CallEffect.OpenAudio))
        assertTrue(fx.videoEffects().isNotEmpty(), "the camera follows the answer, with no renegotiation")
        assertFalse(fx.any { it is CallEffect.AcceptAnswer })
        assertEquals(CallPhase.Active, r.m.state?.phase)
        assertEquals(false, r.m.state?.isPreviewing)
    }

    @Test fun acceptWithoutPreviewOpensAudioToo() {
        val r = ringing(previewCtx(canShow = false))
        assertTrue(r.m.handle(CallEvent.Answer(true)).hasOpenAudio())
    }

    // Caller

    private class Calling(val m: CallMachine, val fx: List<CallEffect>)

    private fun calling(context: CallContext = previewCtx(), video: Boolean = true): Calling {
        val m = CallMachine(context, PlainSealer(), ManualClock())
        return Calling(m, m.handle(CallEvent.Start(bob, video, "c1")))
    }

    private fun ringPayload(fx: List<CallEffect>) =
        fx.filterIsInstance<CallEffect.SendFrame>().first { it.type == CallFrame.INVITE }.payload!!

    @Test fun callerSetsPreviewOnlyForAVideoCallToAContactWithTheSettingOn() {
        assertEquals(true, ringPayload(calling().fx).preview)
        assertNull(ringPayload(calling(previewCtx(setting = false)).fx).preview)
        assertNull(ringPayload(calling(previewCtx(isContact = false)).fx).preview)
        assertNull(ringPayload(calling(video = false).fx).preview)
        // Video that starts off (mobile data) offers no preview either.
        val off = previewCtx(network = NetworkType.Mobile).let { it.copy(settings = it.settings.copy(call = CallSettings(videoOffOnMobile = true))) }
        assertNull(ringPayload(calling(off).fx).preview)
    }

    private fun CallMachine.offerFrom(device: String, p: CallSignalPayload = previewOffer()) = handle(RemoteSignal(p, device))

    @Test fun eachRingingDevicesOfferGetsItsOwnConnectionUpToFour() {
        val c = calling()
        for (d in listOf("d1", "d2", "d3")) assertEquals(1, c.m.offerFrom(d).previewAccepts().size)
        assertEquals(1, c.m.offerFrom("d4").previewAccepts().size)
        assertTrue(c.m.offerFrom("d5").isEmpty(), "past the cap")
        assertTrue(c.m.offerFrom("d1").isEmpty(), "a second offer from the same device")
    }

    @Test fun callerIgnoresAPreviewOfferItNeverInvited() {
        assertTrue(calling(previewCtx(setting = false)).m.offerFrom("d1").isEmpty())
    }

    @Test fun previewAnswerCarriesTheDeviceThenVideoStartsAndStopFollows() {
        val c = calling()
        c.m.offerFrom("d1")
        val fx = c.m.handle(CallEvent.LocalPreviewAnswer("d1", sdp(MY_FP)))
        val answer = assertNotNull(fx.signal(Kind.previewAnswer))
        assertEquals("d1", answer.toDeviceID)
        assertEquals(MY_FP, answer.dtlsFingerprint)
        assertEquals(listOf(CallEffect.PreviewVideo("d1", true)), fx.previewVideos())
        // Its own candidates go to it only.
        val cand = c.m.handle(CallEvent.Media(MediaEvent.PreviewCandidate("d1", cand(1))))
        assertEquals("d1", cand.signal(Kind.candidate)?.toDeviceID)
        // Its candidates are applied to its own connection at once.
        assertEquals(listOf<CallEffect>(CallEffect.PreviewAddCandidate("d1", cand(2))), c.m.handle(RemoteSignal(candPayload(2), "d1")))
        assertEquals(
            listOf(CallEffect.PreviewVideo("d1", false)),
            c.m.handle(RemoteSignal(CallSignalPayload(Kind.previewStop, "c1"), "d1")),
        )
    }

    @Test fun mismatchedPreviewOfferFingerprintFailsTheCall() {
        val c = calling()
        val fx = c.m.offerFrom("d1", previewOffer(f = PEER_FP, sdpFP = "sha-256 66:66"))
        assertEquals(CallPhase.Ended(CallEndReason.Failed), c.m.state?.phase)
        assertTrue(fx.previewAccepts().isEmpty())
    }

    private fun previewing(vararg devices: String): Calling {
        val c = calling()
        for (d in devices) {
            c.m.offerFrom(d)
            c.m.handle(CallEvent.LocalPreviewAnswer(d, sdp(MY_FP)))
        }
        return c
    }

    @Test fun answeredByAPreviewingDevicePromotesItAndClosesTheOthersWithNoAcceptOffer() {
        val c = previewing("d1", "d2", "d3")
        c.m.handle(CallEvent.Media(MediaEvent.PreviewIce("d2", IceState.Connected)))
        val fx = c.m.handle(CallEvent.Server(CallServerEvent.Answered("c1", "d2")))
        assertEquals(setOf("d1", "d3"), fx.previewCloses().toSet())
        assertTrue(CallEffect.PreviewPromote("d2") in fx)
        assertFalse(fx.hasAcceptOffer())
        assertFalse(fx.hasOpenAudio(), "audio waits for the checked offer")
        // The offer must carry the pinned fingerprint; nothing is applied.
        val checked = c.m.handle(RemoteSignal(offerPayload(), "d2"))
        assertFalse(checked.hasAcceptOffer())
        assertTrue(checked.hasOpenAudio())
        // The connection was already up: no ICE event follows, and the call is active.
        assertEquals(CallPhase.Active, c.m.state?.phase)
    }

    @Test fun promotedCallWaitsForIceWhenThePreviewHadNotConnected() {
        val c = previewing("d1")
        c.m.handle(CallEvent.Server(CallServerEvent.Answered("c1", "d1")))
        c.m.handle(RemoteSignal(offerPayload(), "d1"))
        assertEquals(CallPhase.Connecting, c.m.state?.phase)
        c.m.handle(CallEvent.Media(MediaEvent.PreviewIce("d1", IceState.Connected)))   // queued before the swap
        c.m.handle(CallEvent.Media(MediaEvent.IceStateChanged(IceState.Connected)))
        assertEquals(CallPhase.Active, c.m.state?.phase)
    }

    @Test fun promotedOfferWithAnotherFingerprintFailsTheCall() {
        val c = previewing("d1")
        c.m.handle(CallEvent.Server(CallServerEvent.Answered("c1", "d1")))
        val fx = c.m.handle(RemoteSignal(offerPayload("sha-256 66:66"), "d1"))
        assertEquals(CallPhase.Ended(CallEndReason.Failed), c.m.state?.phase)
        assertFalse(fx.hasOpenAudio())
    }

    @Test fun answeredByANonPreviewingDeviceClosesEveryPreviewAndTakesTheNormalPath() {
        val c = previewing("d1", "d2")
        val fx = c.m.handle(CallEvent.Server(CallServerEvent.Answered("c1", "d9")))
        assertEquals(setOf("d1", "d2"), fx.previewCloses().toSet())
        assertTrue(fx.none { it is CallEffect.PreviewPromote })
        val offer = c.m.handle(RemoteSignal(offerPayload(), "d9"))
        assertTrue(offer.hasAcceptOffer())
        assertTrue(offer.hasOpenAudio())
    }

    @Test fun audioNeverOpensBeforeAnswered() {
        val c = previewing("d1", "d2")
        val all = c.fx + c.m.handle(CallEvent.Media(MediaEvent.PreviewIce("d1", IceState.Connected))) +
            c.m.handle(RemoteSignal(CallSignalPayload(Kind.previewStop, "c1"), "d2")) + c.m.handle(CallEvent.Tick)
        assertFalse(all.hasOpenAudio())
    }

    @Test fun everyEndReasonClosesEveryPreview() {
        for (reason in listOf("declined", "missed", "hangup")) {
            val c = previewing("d1", "d2")
            val fx = c.m.handle(CallEvent.Server(CallServerEvent.Ended("c1", reason)))
            assertEquals(setOf("d1", "d2"), fx.previewCloses().toSet(), reason)
            assertTrue(fx.any { it is CallEffect.End }, reason)
        }
        val own = previewing("d1", "d2").m.handle(CallEvent.Hangup)
        assertEquals(setOf("d1", "d2"), own.previewCloses().toSet())
    }

    private fun stopFrom(device: String) = RemoteSignal(CallSignalPayload(Kind.previewStop, "c1"), device)

    @Test fun cameraOffWhileRingingKeepsEveryPreviewWithoutVideo() {
        val c = calling()
        c.m.handle(CallEvent.SetVideo(false))
        c.m.offerFrom("d1")
        val fx = c.m.handle(CallEvent.LocalPreviewAnswer("d1", sdp(MY_FP)))
        assertNotNull(fx.signal(Kind.previewAnswer))
        assertTrue(fx.previewVideos().none { it.on })
    }

    @Test fun turningTheCameraOffAndOnMidPreviewFollowsOnEveryPreview() {
        val c = previewing("d1", "d2")
        val off = c.m.handle(CallEvent.SetVideo(false)).previewVideos()
        assertEquals(setOf(CallEffect.PreviewVideo("d1", false), CallEffect.PreviewVideo("d2", false)), off.toSet())
        val on = c.m.handle(CallEvent.SetVideo(true)).previewVideos()
        assertEquals(setOf(CallEffect.PreviewVideo("d1", true), CallEffect.PreviewVideo("d2", true)), on.toSet())
    }

    @Test fun aPreviewStopBeforeTheAnswerKeepsThatDevicesVideoOff() {
        val c = calling()
        c.m.offerFrom("d1")
        c.m.handle(stopFrom("d1"))
        val fx = c.m.handle(CallEvent.LocalPreviewAnswer("d1", sdp(MY_FP)))
        assertTrue(fx.previewVideos().none { it.on })
        // Turning the camera back on does not restart a stopped device.
        assertTrue(c.m.handle(CallEvent.SetVideo(true)).previewVideos().none { it.on })
    }

    @Test fun promotedDeviceThatSentPreviewStopStillGetsVideoAfterTheOffer() {
        val c = previewing("d1")
        c.m.handle(stopFrom("d1"))
        c.m.handle(CallEvent.Server(CallServerEvent.Answered("c1", "d1")))
        val fx = c.m.handle(RemoteSignal(offerPayload(), "d1"))
        assertTrue(fx.videoEffects().isNotEmpty(), "the real call video is sent again after the swap")
    }

    @Test fun calleePreviewIceChangesWhileRingingDoNotMoveTheCall() {
        val r = ringing()
        r.m.handle(RemoteSignal(previewAnswer(ME), "dA"))
        r.m.handle(CallEvent.Media(MediaEvent.IceStateChanged(IceState.Connected)))
        val fx = r.m.handle(CallEvent.Media(MediaEvent.IceStateChanged(IceState.Disconnected)))
        assertTrue(fx.isEmpty())
        assertEquals(CallPhase.Incoming, r.m.state?.phase)
        r.m.handle(CallEvent.Media(MediaEvent.IceStateChanged(IceState.Connected)))
        assertEquals(CallPhase.Incoming, r.m.state?.phase, "recovery does not answer the call")
        assertTrue(r.m.handle(CallEvent.Answer(true)).sendsFrame(CallFrame.ANSWER))
    }

    // Interop

    @Test fun anOldStyleOfferOnlyExchangeIsUnchanged() {
        val c = calling(previewCtx(setting = false))
        c.m.handle(CallEvent.Server(CallServerEvent.Answered("c1", "d1")))
        val fx = c.m.handle(RemoteSignal(offerPayload(), "d1"))
        assertTrue(fx.hasAcceptOffer())
        assertTrue(fx.previewAccepts().isEmpty())
        val callee = ringing(payload = ring(preview = null))
        assertNull(callee.fx.sentPreviewOffer())
        assertTrue(callee.m.handle(CallEvent.Answer(true)).sendsFrame(CallFrame.ANSWER))
    }
}
