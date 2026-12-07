# Early caller video (video preview before answer)

Status: decisions made; owner code review before merge. The code changes the call protocol state machine and the WebRTC media setup (AGENTS.md, human review).

## Decisions (owner, 2026-12-07)
1. On an incoming **video** call, the callee sees the caller's live video behind Decline and Accept before answering. This is the Google Duo "Knock Knock" model: the caller's video streams only while a callee device is online and actually ringing, and stops the moment ringing ends.
2. **Contacts both ways.** The callee previews only when the caller is one of its saved contacts (not a message request, not blocked). The caller offers a preview only to its own saved contacts. Every other call behaves as today.
3. **Every ringing device** of the callee shows the preview, up to a cap of 4 devices (see Caller). When one device accepts, the other preview connections close at once.
4. **Android shows it only when unlocked**, never on the lock screen. The same holds on iPhone, where CallKit forces it.
5. **Privacy setting "Show video before answering"**, on by default. Turning it off stops both directions: no preview is shown to you, and none of your video is sent before the other person answers.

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
| `preview: true` field | `ring` | caller | "I can stream a preview." Set only on video calls to the caller's own saved contacts, with the caller's setting on, and only when video does not start off (`VideoLadder.startsOff`). |
| kind `previewOffer` | `call.signal` | callee device | The **ringing acknowledgement**: this device is online, has decrypted the ring, is ringing, can show video, and the caller is a contact. It carries the prewarmed SDP and `dtlsFingerprint`. |
| kind `previewAnswer` | `call.signal` | caller | The answer, with a new `toDeviceID` field. Callee devices drop it unless `toDeviceID` is their own ID. |
| `toDeviceID` on `candidate` | `call.signal` | caller, before `call.answered` | Lets each callee device keep only the caller candidates of its own preview connection. |
| kind `previewStop` | `call.signal` | callee device | The device can no longer show the preview (backgrounded, screen off, banner hidden). The caller detaches its video sender. |

No existing signal can serve as the ringing acknowledgement: today a ringing callee sends nothing until Accept. `previewOffer` is that acknowledgement, and it doubles as the offer. All receiver checks (MLS sender, call ID, fingerprint) apply to the new kinds. The fingerprint is pinned at `previewOffer`/`previewAnswer`. A mismatch ends the call as `failed`, as for `offer`.

## State changes
**Callee** (`incoming`, `answer`, `decline`, `remote`):
1. On `incoming`: as today, `configureMedia` and `makeOffer`. If `ring.preview == true`, the callee's "Show video before answering" setting is on, the call is video, the caller is a **saved contact** (strict check; note `LiveCallEngine.context(for:)` treats a nil contact ID as a contact, so preview must not use that default), the caller is not blocked, and the platform reports `canShowPreview`, then `localOffer` also emits `sendSignal(previewOffer)` plus the buffered local candidates. Set `previewSent`.
2. If `canShowPreview` turns true later in the ring (the app is opened), send it then. If it turns false, send `previewStop` and stop rendering.
3. `previewAnswer` addressed to this device: verify, `acceptAnswer`, apply candidates, set `remoteDescriptionSet`, publish `CallState.isPreviewing = true`. Remote audio stays disabled.
4. **Accept**: send `call.answer` with the same `offer` SDP (same fingerprint), then the new effect `openAudio` (attach mic and enable remote audio), then `setVideo` for the chosen camera state. No renegotiation is needed, because both lines are already `sendrecv`.
5. **Decline**: as today, `sendDecline` and `end(.declined)`, which emits `closeMedia` at once.

**Caller** (`start`, `remote`, `server(.answered)`):
1. `start` adds `preview` to the ring. The camera already runs locally for the self view; nothing is sent.
2. **One preview connection per ringing callee device**, keyed by `fromDeviceID`. Each `previewOffer` before `call.answered`, up to **`maxPreviewDevices = 4`**, gets its own peer connection: the new effects `.previewAccept(device:, sdp:)`, which the engine answers with a `previewAnswer` carrying `toDeviceID`, `.previewVideo(device:, on:)` and `.previewClose(device:)`. Each connection pins its own fingerprint and applies its own device's candidates at once. All connections use the caller's own relay policy and carry tracks from **one camera source** (one capturer, one track per connection), sent at `p180`. Offers past the cap are ignored, and those devices show the avatar.
   - **Why 4:** each connection runs its own encoder and upload, so cost grows with every device. Four covers a phone, a tablet, a Mac and one more. It stays under the existing `maxEarlyDevices = 8` buffering cap, and four 180p encodes fit an older iPhone.
   - **Data cost:** `p180` peaks at 100 kbps (`VideoLadder`), so each previewing device costs up to about 560 KB over a 45 s ring. At the cap that is 400 kbps of upload and about 2.3 MB per unanswered call. That is acceptable on Wi-Fi. On cellular with Data Saver (`ceiling <= .dataSaver`) the caller sets `preview` only when `VideoLadder.startsOff` is false, as today.
3. Audio is **never sent before `call.answered`**: `openAudio` runs only after `call.answered`, for every call. On `previewStop` from a device, `.previewVideo(device, on: false)`.
4. `call.answered` from a device: **close every other preview connection at once** (`.previewClose` for each). If the answering device has a preview connection with the pinned fingerprint, **promote** it to the call's media session (`.previewPromote(device:)`), skip `acceptOffer`, then `openAudio` and continue as today. A device with no preview connection (an old app, past the cap, or one that never previewed) takes the normal path on a fresh media session.
5. `call.ended` (declined, missed, answered_elsewhere) or the caller's own hangup: close every connection at once. A `call.decline` from any one device ends the whole call (server `Decline`), so all previews close.

The caller-side engine (Apple `LiveCallEngine`/`MediaSeam`, Android `LiveCallEngine.kt`) holds `[deviceID: MediaSession]` for previews next to the call's session.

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
- **Android**: self-managed Telecom. The full-screen intent opens `LockScreenCallActivity` (`showWhenLocked`, `turnScreenOn`) or `IncomingCallScreen`, and either can show video. **Owner decision: unlocked only.** `canShowPreview` is false while `KeyguardManager.isKeyguardLocked` is true or the screen is off. When the user unlocks mid-ring, the device sends `previewOffer` then. If full-screen intents are not allowed (`CallNotifications.canFullScreen` false), only a heads-up notification shows, so there is no preview until the user opens the screen.

## Interop (older apps must keep working)
- Old caller → new callee: the ring has no `preview` field, so there is no preview.
- New caller → old callee: the old app ignores the unknown field (calls.md: "A receiver ignores fields it does not know") and never sends `previewOffer`. The call runs as today. The only change is that caller audio waits for `call.answered`, which is invisible to the callee.
- Mixed callee devices: new devices preview, and old ones ring as today. If an old device answers, caller step 4 closes every preview and takes the normal path.
- The new kinds are sent only to peers that advertised `preview`. An old decoder would reject an unknown `kind`, and this rule keeps it from ever seeing one.
- Server: unchanged, so any server version works.

## Tests
Unit (`swift test` in CallCore; Android `:calls:test`):
- Callee: `previewOffer` only when all of these hold: preview flag, setting on, video call, contact, not blocked, `canShowPreview`. Any one missing sends none.
- Caller: no `preview` flag when the setting is off, the callee is not a saved contact, or the call is audio.
- Callee: no `openAudio` and no `setVideo(tier)` before `answer`. Decline while previewing gives `sendDecline` and `closeMedia`. A `previewAnswer` for another device is dropped.
- Caller: `openAudio` never runs before `call.answered`. Three devices' `previewOffer`s → three `.previewAccept`. A fifth device is ignored (cap 4). A device's second offer is ignored. `previewStop` → `.previewVideo(device, on: false)`. Answered by a previewing device → `.previewPromote` plus `.previewClose` for the others in the same effect list, with no `acceptOffer`. Answered by a non-previewing device → all closed, normal path. Fingerprint mismatch → `failed`. Every end reason closes every connection.
- Interop: a ring without `preview` and an old-style `offer`-only exchange pass the existing tests unchanged. New payload vectors in docs/protocol/test-vectors are decoded on both platforms.
- Media: audio sender track is nil after `configure`, and outbound audio bytes stay 0 until `setAudioOpen(true)` (raw stats).

UI (CI, `macos-26` and Android instrumented): the Mac banner with a fake remote feed, the iPhone in-app incoming screen while previewing, Android `IncomingCallScreen` with preview, and VoiceOver/TalkBack labels. Real devices: no orange or green mic/camera dot on the callee before Accept, no preview on a locked iPhone, and the caller's upload stops within 1 s of Decline.

## Risks
- The IP and online leak to contacts (accepted). Contacts can probe "is X at their phone right now" by calling and hanging up.
- A caller's video reaching a device the callee isn't looking at (an unlocked but unattended Mac or tablet).
- Caller data and battery use: up to 4 parallel 180p encodes and about 2.3 MB per unanswered call (Caller, step 2).
- Gating audio in `configure` touches every call. A bug here means silent calls, so it needs a green CI run and a real-device call on all three platforms.
- Several connections at once on the caller, and promoting one of them, are new code on the call-setup critical path.

## Copy deck (String Catalog and strings.xml; Privacy screen, after "Hide my IP address in calls")
| Key (Android) | Text |
|---|---|
| `privacy_video_before_answer` | Show video before answering |
| `privacy_video_before_answer_footer` | When a contact video calls you, see them while it rings. They can tell you're online, and may see your IP address unless you hide it. Turning this off also stops your video showing before others answer. |

The toggle has the same text as its VoiceOver/TalkBack label. The setting is `UserSettings.showVideoBeforeAnswering` (Apple `AppCore/Settings/UserSettings.swift`, Android `core/settings/UserSettings.kt`), default `true`, and it is synced like `ipHiding`.

## Builder tasks (each its own worktree; Sonnet, medium)
- **P1 Protocol doc (shared, small, first)**: the "Early video" section in docs/protocol/calls.md (the table and caller and callee rules above) and the JSON vectors in docs/protocol/test-vectors for `ring` with `preview`, `previewOffer`, `previewAnswer`, `previewStop`, and `candidate` with `toDeviceID`.
- **A Apple (after P1)**: `CallSignalPayload` fields and kinds; `CallSessionMachine` caller and callee rules with the cap; effects `openAudio`, `previewAccept`, `previewVideo`, `previewClose` and `previewPromote`; `CallState.isPreviewing`; `WebRTCMediaSession.setAudioOpen` with audio gated in `configure`; a per-device preview session map in `LiveCallEngine`/`MediaSeam`; a strict contact check; `canShowPreview` from scene phase (iPhone) and banner visibility (Mac); the setting in `UserSettings` and `PrivacyView`; the Mac `IncomingCallBanner` and iPhone incoming screen with video. CallCore unit tests, plus green `macos-26` UI runs. Mockups get owner approval before the UI part.
- **D Android (after P1, in parallel with A)**: the same rules in `CallMachine`, `CallEffect`, `CallEvent` and the payload; `WebRtcMediaSession.setAudioOpen` with audio gated in `attach`; a preview session map in `LiveCallEngine.kt`; `canShowPreview` from the keyguard and screen state; the setting in `UserSettings` and `PrivacyScreen.kt`; preview in `IncomingCallScreen`/`LockScreenCallActivity`, unlocked only. `:calls:test`, a Compose test and an instrumented test.
- If A or D runs long, split it at the UI boundary (machine and media first, UI second). Each is one builder by default.
- Review: one Opus reviewer per task, plus an independent second check of the machine and media changes (WebRTC, protocol state), then the owner's code review before merge.
