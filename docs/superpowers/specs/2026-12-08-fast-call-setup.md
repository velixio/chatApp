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

## Implementation notes (2026-12-08)
- **Self-view before the peer connection.** The media session is opened at once and the camera, its source and its local picture
  are made without a peer connection; the peer connection takes the same track when the TURN servers arrive. `camera.first_local_frame`
  is logged at the first frame the local picture receives, `call.tap` at the button press.
- **Device reconcile gates the invite, not the call.** The ring is sealed with the conversation's keys, so the invite waits (at most
  the reconcile's own timeout) for the callee's new devices; the call, camera and picture do not. A hang-up during that wait sends no ring.
- **TURN servers not fetched** (one try plus one retry): the last servers fetched are used, even near expiry. With none, the call goes on
  with no ICE servers, which reaches only a peer on the same network; ICE decides. A relay-only call (IP hiding, or a stranger) with no
  TURN server fails before the ring, so nobody is rung. "Calls off" and "suspended" still end the call.
- **Callee camera permission** undecided: the answer goes out as audio at once, the permission is asked, and video starts when granted.
