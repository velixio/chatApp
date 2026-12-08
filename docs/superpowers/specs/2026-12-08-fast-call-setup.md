# Fast call setup and instant self-view

Owner request, 2026-12-08: calls take a few seconds to connect. On tapping call, answering, or
switching an audio call to video, the camera starts and the user sees their own video as soon as
possible. Applies to iPhone, Mac and Android (`apps/android/calls` + `calls-android`).

## Measure first
Add phase-timing log lines (category `app.messenger/calls`, uploaded with the app logs), each with
the call id (short), role (caller/callee) and `t=<ms since tap or ring>`:
`call.tap`, `turn.fetched`, `pc.configured`, `camera.first_local_frame`, `invite.sent`,
`ring.received`, `offer.ready`, `answer.tapped`, `answer.sent`, `answered.received`,
`ice.checking`, `ice.connected`, `audio.activated`, `audio.first_packet`, `remote.first_frame`.
Same names on Android.

## Changes (in order of expected gain)
1. **Ring first.** The invite does not wait for the TURN fetch, peer connection creation or camera
   start (today `CallSessionMachine` emits configureMedia, setVideo, setNoiseSuppression, then
   sendInvite, and `CallRunner` runs them one by one). Send the invite as soon as the call id
   exists; media setup runs alongside. ICE candidates still wait for the peer connection.
2. **Camera and self-view at the tap.** For a video call the camera and local preview start on the
   tap, before the pre-call check and CallKit/ConnectionService, and the TURN fetch starts at the
   tap too. Switching an audio call to video starts the camera at once, before renegotiation.
3. **No blocking pre-call check.** `contactDevices.beforeCall` and the TURN fetch run concurrently;
   the call starts without waiting on the 3 s check (it may still finish the device reconcile in
   the background before the invite is sealed, if the reconcile is needed for the callee's new
   device to decrypt the invite).
4. **Caller gathers early.** Caller `iceCandidatePoolSize` 2 so gathering runs during the ring.
5. **Callee camera at the answer tap.** Not at ring (no camera before consent). Camera
   permission is asked before the call screen where possible, not in the answer path.
6. Later, measured first: send ICE candidates without queueing behind other signals.

## Not changed
Encryption of signaling, who sends the offer, CallKit/ConnectionService use.

## Tests
Call machine / runner unit tests: invite emitted before media setup completes; a video call's
camera start is requested at the tap; audio to video starts the camera before the offer; caller
pool size. Device check: the new timing lines, before and after.

## Review
Call protocol ordering and signaling: owner review list; independent review before merge.
