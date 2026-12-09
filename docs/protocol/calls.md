# Calls

**Status:** draft for owner review (call signaling and media keys).
**Builds on:** [server design §7.3](../superpowers/specs/2026-10-27-server-design.md#73-realtime-calls-turn-lane-c) (frames, call states, TURN); [plan 8](../superpowers/plans/2026-10-27-client-calling.md#call-payload-sealed-by-plan-7) (the payload); [plan 7](../superpowers/plans/2026-10-27-client-messaging.md#content-envelope-exact-json) (the envelope); [GOAL.md](../../GOAL.md#suggested-infrastructure) §5 and §6.

Phase 1 has one-to-one calls only. Audio and video travel over WebRTC with DTLS-SRTP, directly between the two devices or through a TURN relay. The server carries only the signaling. It cannot read the signaling, because every `payload` is an MLS message, and it cannot swap a DTLS fingerprint without the receiver noticing.

## Frames

The frames (`call.invite`, `call.ring`, `call.answer`, `call.answered`, `call.signal`, `call.decline`, `call.hangup`, `call.ended`, `call.status`, `call.ringing`), their data, the call states and the end reasons are in [server design §7.3](../superpowers/specs/2026-10-27-server-design.md#73-realtime-calls-turn-lane-c). This document adds only what the server cannot see: what the `payload` holds, and what a receiver does with it.

## What `payload` holds

`payload` is an MLS application message, in base64url, in the group of the one-to-one conversation with that contact. A sender uses the preferred conversation with the contact ([MLS profile](mls-profile.md#groups-and-conversations)) and creates one if none exists.

The plaintext is a `MessageBody` ([README](README.md#message-content-format)) of kind `callsig`. Its `p` object is plan 8's `CallSignalPayload`:

```json
{"v":1,"id":"6f1c0a52-8d3e-4b7a-9c21-5e4d7a0b9f13","at":1767225600000,"k":"callsig","p":{"kind":"offer","callID":"b2c4e8a0-31d5-4f6a-8e07-9a1b3c5d7e2f","sdp":"v=0 …","dtlsFingerprint":"sha-256 AB:CD:EF:…","ceiling":"balanced"}}
```

| Field of `p` | Type | Used by `kind` | Meaning |
|---|---|---|---|
| `kind` | string | all | One of the kinds below |
| `callID` | string | all | The call's ID, a UUID string made by the caller |
| `video` | boolean | `ring` | Whether the caller offers video |
| `sdp` | string | `offer`, `answer`, `previewOffer`, `previewAnswer`, `renegotiate`, `renegotiateAnswer` | The session description |
| `dtlsFingerprint` | string | `offer`, `answer`, `previewOffer`, `previewAnswer` | `sha-256 AB:CD:…`, copied from the SDP's `a=fingerprint` line |
| `candidate` | object | `candidate` | `{sdp, sdpMid?, sdpMLineIndex}`: one ICE candidate |
| `ceiling` | string | `ring`, `offer`, `answer`, `previewOffer`, `previewAnswer`, `modeChange` | The most this device wants to receive: `ultraLow`, `dataSaver`, `balanced` or `high` |
| `videoOn` | boolean | `modeChange` | Whether this device now sends video |
| `preview` | boolean | `ring` | The caller can stream a video preview before the call is answered |
| `toDeviceID` | string | `previewAnswer`, `candidate` from the caller before `call.answered` | The callee device this signal is for |

A field that does not apply is left out. A receiver ignores fields it does not know.

| `kind` | Sent in frame | Sent by | Purpose |
|---|---|---|---|
| `ring` | `call.invite` | caller | Rings the callee's devices. It is small enough to fit in a push. |
| `offer` | `call.answer` | the callee device that answers | Its SDP offer, which it prepared while ringing |
| `answer` | `call.signal` | caller | The answer to that offer |
| `candidate` | `call.signal` | either side | One trickled ICE candidate |
| `renegotiate` | `call.signal` | either side | A new offer in mid-call: an ICE restart, or a mode change that alters ptime, FEC or DTX |
| `renegotiateAnswer` | `call.signal` | the other side | The answer to `renegotiate` |
| `modeChange` | `call.signal` | either side | A new `ceiling` or `videoOn` |
| `previewOffer` | `call.signal` | callee device | Early video: the ringing acknowledgement, with the SDP the device prepared while ringing |
| `previewAnswer` | `call.signal` | caller | Early video: the answer to one device's `previewOffer`, addressed with `toDeviceID` |
| `previewStop` | `call.signal` | callee device | Early video: the device can no longer show the preview |

## Call setup

The callee makes the offer. A video SDP is usually 3 to 6 KB, and a push can carry at most 3070 bytes, so the ring cannot hold it ([push](push.md#padding)).

1. The caller sends `call.invite` with a `ring` payload. The server rings every device of the callee account and sends a call push to the ones that are offline ([push](push.md)).
2. Each ringing device prepares its offer and starts gathering ICE candidates while it rings. It sends nothing yet.
3. The device that answers sends `call.answer` with an `offer` payload. The other devices get `call.ended` with `answered_elsewhere`.
4. The caller gets `call.answered`, runs the checks below, sets the remote description and sends `call.signal` with an `answer` payload. Before the answer, several callee devices can send `call.signal` to the caller, and each carries its `fromDeviceID`. The caller buffers those signals per `fromDeviceID`. When `call.answered` arrives, it keeps only the buffer of the device named there and discards the rest. A signal from a device that is not the answering one is never applied.
5. Both sides trickle candidates with `call.signal`. Ending a call uses `call.hangup` and `call.decline`, which carry no payload.

## What the receiver must check

A receiver runs these checks, in order, on every call payload. A payload that fails one is dropped and never reaches the media engine.

1. **Decryption.** The payload decrypts as an MLS application message with a `callsig` body. Call frames travel outside the inbox, so a payload can be made at an epoch that the device has not reached yet. It then cannot be decrypted, and the call fails ([push](push.md#ios-voip-pushes) says what happens to a ring).
2. **Sender.** The account in the credential identity of the MLS sender is the peer the receiver expects: the account named in `call.ring`, or the callee account for `call.answered` and `call.signal`. A receiver checks the MLS credential, never the `fromAccountID` or `deviceID` that the server sent. Every server-sent `call.signal` also carries `fromDeviceID`, because several callee devices can signal the caller before the answer. The device in the credential identity MUST equal the device that made the offer (`deviceID` in `call.answered`), and a signal whose credential device differs from `fromDeviceID` is dropped.
3. **Call.** `p.callID` equals the `callID` of the frame, and `kind` is allowed in the call's current state.
4. **Fingerprint.** For an `offer` or an `answer`, `dtlsFingerprint` is present and every `a=fingerprint` line in the SDP equals it. Comparison lowercases the hash name and uppercases the hex. In a `renegotiate` or `renegotiateAnswer`, the `a=fingerprint` lines MUST equal the fingerprint that the call started with.

A mismatch at step 4 is an attack or a bug. The receiver MUST abort the call: it never calls `setRemoteDescription` with that SDP, ends the call as `failed`, sends `call.hangup`, and does not retry the same payload.

The fingerprint is trustworthy because it arrived inside an MLS message from the peer. A relay or server that swapped it in the SDP would otherwise sit in the middle of the media. The check is only as strong as the peer's MLS identity: a server that substitutes KeyPackages can pass it ([OPEN-6](../security/threat-model.md#open-6-no-contact-or-device-verification), TRN-T-02).

## Early video

Early video lets a callee see the caller's live video while the call rings, before Accept. It applies only to video calls between saved contacts. The caller's video streams only while a callee device is online and ringing, and stops when ringing ends. Design and decisions: [early caller video](../superpowers/specs/2026-12-07-early-caller-video.md).

Both sides use their own "Show video before answering" setting, which is on by default. Turning it off stops both directions.

**Caller rules**

1. The caller sets `preview: true` in `ring` only when the call is video, the callee is one of the caller's saved contacts, the setting is on, and video does not start off (`VideoLadder.startsOff`).
2. The new kinds go only to peers that advertised `preview`: a callee device sends `previewOffer` only after a `ring` with `preview: true`, and the caller answers only a device that sent `previewOffer`. An older receiver rejects an unknown `kind`, and this rule keeps it from ever seeing one.
3. Each `previewOffer` before `call.answered` gets its own peer connection, keyed by `fromDeviceID`, up to 4 devices. The caller checks it as any `offer` (fingerprint pinned), sets the remote description and replies with `previewAnswer` carrying `toDeviceID`. A second offer from the same device, or an offer past the cap, is ignored.
4. Until `call.answered`, the caller sends `candidate` signals with `toDeviceID` for each preview connection. The caller sends video only, never audio, until `call.answered`.
5. On `previewStop` from a device, the caller stops sending video on that device's connection.
6. On `call.answered`, the caller closes every preview connection except the answering device's. If the answering device has a preview connection whose fingerprint matches, the caller keeps it as the call's media and sends no new answer. Otherwise it takes the normal path in [Call setup](#call-setup). On `call.ended`, `call.hangup` or `call.decline`, it closes all of them.

**Callee rules**

1. A callee device sends `previewOffer` only when `ring.preview` is true, its own setting is on, the call is video, the caller is a saved contact and not blocked, and the platform can show the preview now (for example the app is open and unlocked). `previewOffer` is the ringing acknowledgement: it tells the caller that this device is online and ringing. It carries the SDP and `dtlsFingerprint` the device prepared while ringing, and the device then sends its buffered candidates.
2. The device sends `previewOffer` later if it becomes able to show the preview during the ring. It sends `previewStop` if it becomes unable.
3. The device drops a `previewAnswer` or a caller `candidate` whose `toDeviceID` is not its own device ID.
4. The device sends no media before Accept: no video track, no audio track, and remote audio stays disabled.
5. On Accept, the device sends `call.answer` with an `offer` payload carrying the same SDP and fingerprint as its `previewOffer`. No renegotiation follows, and audio and video open on the existing connection. On Decline, it sends `call.decline` and closes the connection.

**Checks.** The checks in [What the receiver must check](#what-the-receiver-must-check) apply to the new kinds. The fingerprint is pinned at `previewOffer` and `previewAnswer`, and a mismatch ends the call as `failed`, as for `offer`. A `previewOffer` and a `previewAnswer` are valid only before `call.answered`.

**Interop.** An older caller sends no `preview`, so no preview happens. An older callee ignores `preview` and never sends `previewOffer`, and the call runs as before. The server relays the new kinds as ordinary `call.signal` frames and needs no change.

Vectors: [call-signal-preview.json](test-vectors/call-signal-preview.json).

## Relay policy

The user's IP-hiding setting decides whether a device may offer its own addresses. Each side applies its own setting, because hiding protects its own address ([GOAL §6](../../GOAL.md#call-relay-privacy)).

| Setting | `iceTransportPolicy` |
|---|---|
| `never` | `all` |
| `nonContacts` | `relay` when the peer is not a saved contact (a sender of a message request is not a contact), otherwise `all` |
| `always` | `relay` |

With `relay`, a device gathers and sends only relay candidates. No host or server-reflexive candidate leaves the device. The server's default for new users is `policy.defaultIPHiding` in its info document.

## TURN credentials

A device calls `GET /v1/turn` and gets `{"iceServers":[{"urls":[…],"username":"…","credential":"…"}],"ttl":43200}`, or `calls_disabled`. The URLs and the relay health rules are in the server design.

- **Lifetime: 12 hours** (`ttl` is 43200 seconds).
- **Username:** `<unix expiry>:<8 random hex>`. It never contains an account or device ID.
- **Credential:** `base64(HMAC-SHA1(secret, username))`, standard base64 with padding. This is coturn's shared-secret scheme. The secret is `APP_TURN_SECRET`, on the app server and on every relay.
- **Not bound to a device.** A leaked credential works until it expires ([threat model](../security/threat-model.md#57-turn-and-coturn), TRN-S-01).
- **Reuse:** coturn checks the credential on every allocation refresh, so it must outlive the call (server design §2 item 7). The server forgets an answered call after 4 hours. A device therefore reuses a cached response only while at least 4 hours of its lifetime remain, and fetches a new one otherwise.

## ICE restarts and reconnection

| Moment | What the call does |
|---|---|
| ICE state `disconnected` | Show "Reconnecting" at once. |
| Still disconnected after 2.5 s, or ICE state `failed`, or the network path changes during the call | Restart ICE. GOAL §6 says 2 to 3 seconds. |
| Still disconnected, 5 s after the last restart | Restart ICE again. |
| ICE state `connected` | Clear "Reconnecting". |
| 30 s after the first `disconnected`, with no recovery | Give up: end the call locally as `connectionLost` and send `call.hangup`. |

- The device keeps gathering candidates for the whole call (`gatherContinually`).
- The caller starts a restart by sending `renegotiate` with a new offer, and the callee answers with `renegotiateAnswer`. A callee that needs a restart sends `renegotiate` without `sdp`, which asks the caller to start one.
- If both sides send `renegotiate` at once, the caller's offer wins and the callee rolls back.
- A bitrate-only change needs no renegotiation. The sender just changes its encoder limit.

## Threats

The signaling rows are in [section 5.2](../security/threat-model.md#52-websocket) and the relay rows in [section 5.7](../security/threat-model.md#57-turn-and-coturn) of the threat model. The server still sees that a call happened, between which accounts and when ([OPEN-11](../security/threat-model.md#open-11-the-operator-sees-the-social-graph-and-timing)). Nothing limits how fast a client can send `call.invite` ([OPEN-14](../security/threat-model.md#open-14-no-limits-on-websocket-frames-and-no-http-timeouts)).

## Open points

- **The ICE restart request:** plan 8 says the callee "asks for one with `renegotiate`" but does not define that payload. This document says `renegotiate` without `sdp`.
- **TURN reuse:** plan 8 caches TURN servers until 10 minutes before their `ttl` ends. That is shorter than the 4 hours above, so a long call that starts on cached credentials can lose its relay.
- **Group calls** (Phase 2) will derive SFrame keys from the MLS group and are not covered here.

Test vectors: [turn-credential.json](test-vectors/turn-credential.json), [call-signal-preview.json](test-vectors/call-signal-preview.json).
