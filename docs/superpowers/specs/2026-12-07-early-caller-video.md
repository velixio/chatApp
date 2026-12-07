# Early caller video (video preview before answer)

Status: draft, 2026-12-07. **Needs the owner's review before merge**: it changes the call protocol state machine and the WebRTC media setup (AGENTS.md, human review).

## Decision
Owner, 2026-12-07: on an incoming **video** call, the callee sees the caller's live video behind Decline and Accept before answering. This is the Google Duo "Knock Knock" model: the caller's video streams only while a callee device is online and actually ringing, and stops the moment ringing ends.

Lead's rule: only when the caller is a **saved contact** of the callee (not a message request, not blocked). Every other call behaves as today.

**Privacy note (accepted by the owner).** Previewing means connecting before Accept. The caller learns that the callee is online and has a ringing device in front of them, even if the callee then declines or lets it ring out. Whether the caller also learns the callee's IP address depends on the callee's own "Hide my IP address in calls" setting (`IPHiding`, `RelayDecision.policy`, docs/protocol/calls.md "Relay policy"):

| Callee setting | Policy toward a saved contact | Exposed to the caller before Accept |
|---|---|---|
| `never` | `all` | host and public (server-reflexive) addresses |
| `nonContacts` (server default) | `all`, because the caller is a contact | host and public addresses |
| `always` | `relay` | only the TURN relay's address; online status still shows |

So with the default setting the preview **does** reveal the callee's IP to the caller, earlier than today (today it leaks only after Accept). Calls do not force relay. Nothing new is exposed to the server: it already relays every call frame.

## How calls work today (both platforms, same design)
- The **callee makes the offer**. The caller sends `call.invite` with a `ring` payload (no SDP, because a ring fits in a push). Each ringing callee device configures media and prewarms an offer while it rings, but **sends nothing**. On Accept it sends `call.answer` with the `offer`, the caller replies with `answer` in `call.signal`, and both trickle candidates. Apple: `CallSessionMachine.incoming/answer/sendAnswer/remote` (apps/apple/Packages/CallCore/Sources/CallCore/Session/CallSessionMachine.swift). Android: `CallMachine.incoming/answer/sendAnswer/remoteOffer` (apps/android/calls/src/main/kotlin/org/example/app/calls/session/CallMachine.kt).
- **Server** (server/internal/calls/machine.go `Call.Signal`): while ringing, callee signals go to the caller device and caller signals go to *every* callee device. So the server already relays everything early media needs. **No server change.**
- **Media**: `WebRTCMediaSession.configure` (apps/apple/Packages/CallMedia/.../WebRTCMediaSession.swift) and `WebRtcMediaSession.attach` (apps/android/calls-android/.../media/WebRtcMediaSession.kt) add audio and video with `addTrack`, which keeps both lines `sendrecv`. The video sender starts with `track = nil`, so no frames go out until `setVideo`. The **audio sender has its track attached from the start**.
- **iPhone audio**: `AudioSessionBridge` sets `useManualAudio = true` and `isAudioEnabled = false` until CallKit's `didActivate`, so nothing is captured or played before CallKit activates audio. **Mac and Android have no such gate.**

## Protocol changes (docs/protocol/calls.md; `CallSignalPayload` on both platforms)
| Addition | Where | Sender | Meaning |
|---|---|---|---|
| `preview: true` field | `ring` | caller | "I can stream a preview." Set only on video calls to the caller's own saved contacts, and only when video does not start off (`VideoLadder.startsOff`). |
| kind `previewOffer` | `call.signal` | callee device | The **ringing acknowledgement**: this device is online, has decrypted the ring, is ringing, can show video, and the caller is a contact. It carries the prewarmed SDP and `dtlsFingerprint`. |
| kind `previewAnswer` | `call.signal` | caller | The answer, with a new `toDeviceID` field. Callee devices drop it unless `toDeviceID` is their own ID. |
| `toDeviceID` on `candidate` | `call.signal` | caller, before `call.answered` | Lets other callee devices drop caller candidates meant for the preview device. |
| kind `previewStop` | `call.signal` | callee device | The device can no longer show the preview (backgrounded, screen off, banner hidden). The caller detaches its video sender. |

No existing signal can serve as the ringing acknowledgement: today a ringing callee sends nothing until Accept. `previewOffer` is that acknowledgement, and it doubles as the offer. All receiver checks (MLS sender, call ID, fingerprint) apply to the new kinds. The fingerprint is pinned at `previewOffer`/`previewAnswer`. A mismatch ends the call as `failed`, as for `offer`.

## State changes
**Callee** (`incoming`, `answer`, `decline`, `remote`):
1. On `incoming`: as today, `configureMedia` and `makeOffer`. If `ring.preview == true`, the call is video, the caller is a **saved contact** (strict check; note `LiveCallEngine.context(for:)` treats a nil contact ID as a contact, so preview must not use that default), the caller is not blocked, and the platform reports `canShowPreview`, then `localOffer` also emits `sendSignal(previewOffer)` plus the buffered local candidates. Set `previewSent`.
2. If `canShowPreview` turns true later in the ring (the app is opened), send it then. If it turns false, send `previewStop` and stop rendering.
3. `previewAnswer` addressed to this device: verify, `acceptAnswer`, apply candidates, set `remoteDescriptionSet`, publish `CallState.isPreviewing = true`. Remote audio stays disabled.
4. **Accept**: send `call.answer` with the same `offer` SDP (same fingerprint), then the new effect `openAudio` (attach mic and enable remote audio), then `setVideo` for the chosen camera state. No renegotiation is needed, because both lines are already `sendrecv`.
5. **Decline**: as today, `sendDecline` and `end(.declined)`, which emits `closeMedia` at once.

**Caller** (`start`, `remote`, `server(.answered)`):
1. `start` adds `preview` to the ring. The camera already runs locally for the self view; nothing is sent.
2. The **first** `previewOffer` before `call.answered` is accepted (`acceptOffer`, then `previewAnswer` with `toDeviceID`, and candidates from that device applied at once). Then `setVideo(previewTier)`, capped at the `dataSaver` tier. Offers from other devices are ignored. Those devices show the avatar.
3. Audio is **never sent before `call.answered`**: `openAudio` runs only after `call.answered`, for every call. On `previewStop`, `setVideo(nil)`.
4. `call.answered` from the preview device with the pinned fingerprint: skip `acceptOffer`, then `openAudio` and continue as today. From a **different** device: `closeMedia`, a fresh `configureMedia`, and the normal path. `configure` must work again after `close`.
5. `call.ended` (declined, missed, answered_elsewhere) or the caller's own hangup: `closeMedia` at once.

New effect on both platforms: `openAudio`, the `MediaSession.setAudioOpen(Bool)` method. `configure` now starts with the audio sender's track set to nil and remote audio tracks disabled. This applies to **all** calls, so neither side sends audio before setup.

## Guarantees
- The callee sends **no media before Accept**: video sender track nil (existing), audio sender track nil (new), and on iPhone the audio unit stays off until CallKit activates it.
- The caller sends **video only, no audio**, and only after a callee device sent `previewOffer` and ICE connected. Nothing is uploaded while the push is pending or the callee is offline.
- **Decline** sends `call.decline` and closes the peer connection in the same handler. The caller stops sending when `call.ended` arrives.
- **Timeouts**: the preview lives inside the ring. The server rings for 45 s and the caller's `ringDeadline` is 50 s, after which `closeMedia` runs. If the preview fails to connect, the call never fails: the callee shows the avatar, and after Accept the normal ICE-restart policy applies.
- A malicious caller that sends audio early is not heard: remote audio stays disabled until `openAudio`.

## Platform UI limits
- **iPhone (CallKit)**: every ring, by VoIP push or WebSocket, is reported to CallKit (`VoIPPushCenter`, `CallKitController.reportIncoming`). The system UI cannot show app video. Locked or in the background: the system UI only, `canShowPreview = false`, so **no previewOffer, no connection, and no IP or online leak**. In the foreground and unlocked: iOS shows its compact call banner over the app. The app's own incoming screen (`CallView`, phase `.incoming`) shows the preview under the banner with its own Decline and Accept, which run through `CXAnswerCallAction`/`CXEndCallAction` as today. If the user expands the system banner, the preview is hidden. Background → `previewStop`.
- **Mac**: no CallKit. `MacRinger` posts a notification and `MacRootView.IncomingCallBanner` shows a 264 pt card. The preview needs a larger card with video behind the buttons (mockup first, per the UI pass rule). `canShowPreview` holds only while the app is active and the banner's window is visible. A notification alone gives no preview.
- **Android**: self-managed Telecom. The full-screen intent opens `LockScreenCallActivity` (`showWhenLocked`, `turnScreenOn`) or `IncomingCallScreen`, which can show video, **including on the lock screen**. If full-screen intents are not allowed (`CallNotifications.canFullScreen` false), only a heads-up notification shows, so there is no preview until the user opens the screen. Screen off → `canShowPreview = false`.

## Interop (older apps must keep working)
- Old caller → new callee: the ring has no `preview` field, so there is no preview.
- New caller → old callee: the old app ignores the unknown field (calls.md: "A receiver ignores fields it does not know") and never sends `previewOffer`. The call runs as today. The only change is that caller audio waits for `call.answered`, which is invisible to the callee.
- Mixed callee devices: an old device that answers takes the "different device" path (caller step 4).
- The new kinds are sent only to peers that advertised `preview`. An old decoder would reject an unknown `kind`, and this rule keeps it from ever seeing one.
- Server: unchanged, so any server version works.

## Tests
Unit (`swift test` in CallCore; Android `:calls:test`):
- Callee: `previewOffer` only when all of these hold: preview flag, video call, contact, not blocked, `canShowPreview`. Any one missing sends none.
- Callee: no `openAudio` and no `setVideo(tier)` before `answer`. Decline while previewing gives `sendDecline` and `closeMedia`. A `previewAnswer` for another device is dropped.
- Caller: `openAudio` never runs before `call.answered`. First `previewOffer` wins, the second is ignored. `previewStop` → `setVideo(nil)`. Answered by the preview device → no second `acceptOffer`. Answered by another device → close and reconfigure. Fingerprint mismatch → `failed`. Every end reason → `closeMedia`.
- Interop: a ring without `preview` and an old-style `offer`-only exchange pass the existing tests unchanged. New payload vectors in docs/protocol/test-vectors are decoded on both platforms.
- Media: audio sender track is nil after `configure`, and outbound audio bytes stay 0 until `setAudioOpen(true)` (raw stats).

UI (CI, `macos-26` and Android instrumented): the Mac banner with a fake remote feed, the iPhone in-app incoming screen while previewing, Android `IncomingCallScreen` with preview, and VoiceOver/TalkBack labels. Real devices: no orange or green mic/camera dot on the callee before Accept, no preview on a locked iPhone, and the caller's upload stops within 1 s of Decline.

## Risks
- The IP and online leak to contacts (accepted). Contacts can probe "is X at their phone right now" by calling and hanging up.
- A caller's video reaching a device the callee isn't looking at (Android lock screen, an unattended Mac).
- Caller data use: up to 45 s of video per unanswered call (capped tier).
- Gating audio in `configure` touches every call. A bug here means silent calls, so it needs a green CI run and a real-device call on all three platforms.
- The multi-device rebuild path (caller step 4) is new code on the call-setup critical path.

## Builder tasks (each its own worktree; Sonnet, medium)
- **P1 Protocol**: calls.md section, payload fields and kinds in Apple `AppCore/Calls/CallSignalPayload.swift` and the Android payload, test vectors.
- **A1 Apple machine**: `CallSessionMachine`, `CallEffect.openAudio`, `CallState.isPreviewing`, `canShowPreview` input, unit tests. Depends on P1.
- **A2 Apple media**: `WebRTCMediaSession.setAudioOpen`, audio gated in `configure`, reconfigure after `close`, `FakeMediaSession`, tests.
- **A3 Apple wiring and UI**: strict contact check in `LiveCallEngine`, `canShowPreview` from scene phase (iPhone) and window visibility (Mac), `previewStop`, Mac banner and iPhone incoming screen. Mockups need owner approval first.
- **D1 Android machine**: `CallMachine`, `CallEffect`, `CallEvent`, tests. Depends on P1.
- **D2 Android media**: `WebRtcMediaSession.setAudioOpen`, audio gated in `attach`, reconfigure, tests.
- **D3 Android UI**: `IncomingCallScreen`/`LockScreenCallActivity` preview, `canShowPreview` from screen state, instrumented test.
- Review: one Opus reviewer for P1, A1, A2, D1 and D2, plus an independent second check (WebRTC and protocol state). Then the owner.

## Open points for the owner
1. Should the caller also send `preview` only to its own saved contacts? Recommended: yes, so a stranger never gets your video unasked.
2. Android lock screen: show the preview while locked (as Duo did), or only when unlocked, to match iPhone? Recommended: unlocked only.
3. A Privacy setting "Show my video before people answer" (Duo had one)? Recommended: yes, default on. It adds strings.
4. One preview device per call (first wins) in v1? Recommended: yes.
