# Calling, then Ringing

Owner decision 2026-12-09: when a call starts the caller's screen says **Calling…**; when the other
person's device is really ringing it changes to **Ringing…**. Today it says "Ringing…" from the tap,
whether or not anything rings.

## Behaviour
- From the tap until a device of the other person reports that it is ringing: **Calling…**
- From that report until the answer: **Ringing…**
- After the answer: as today ("Connecting…", then the timer).
- If no device ever reports ringing, the screen stays on "Calling…" until the call ends as today
  ("No answer" and the existing timeouts are unchanged).
- Same on iPhone, Mac and Android, audio and video calls, including the video call overlay.

## How the caller learns it
- A device that starts ringing for an incoming call (ring UI shown: CallKit report on iPhone, the
  call window on Mac, the incoming call notification on Android; from the socket or from a push)
  tells the server once per call: "ringing".
- The server passes it to the caller's device that placed the call, only while the call is still
  ringing. It changes no call state on the server: it is a notice, not a state. A ringing report for
  a call that is answered, ended or unknown is ignored without an error to the peer.
- Old apps that never send it: the caller stays on "Calling…". Old callers ignore the notice.
- The notice carries the call ID only. Nothing new is stored or logged beyond the existing call log
  line style (no peer, no addresses).
- The exact frame names are fixed by the server change and recorded below.

## Wire
- **Request** (client to server): frame `call.ringing`, data `{callID}`. Sent by a callee device
  when its ring UI shows, once per call. Reply: the normal `ack`. A missing or over-long `callID`
  (over 128 characters) is `bad_request`; nothing else is ever an error.
- **Event** (server to the caller's device that placed the call): `call.ringing`, data `{callID}`
  only. No device ID, no payload.
- **Forwarded only if** the sender's account is the callee account of that call, the call is
  still `ringing` (and inside the 45 s ring time), the callee has not blocked the caller, and this
  device has not already sent one for this call. In every other case (unknown, answered, ended,
  blocked, sender not the callee's, repeat) the reply is the same `ack` and nothing is sent, so
  nothing is learned about calls the sender is not part of.
- **State:** none changes. The once-per-device set is kept in memory on the call entry and goes
  when the server forgets the call (60 s after it ends, 4 h after the answer). It is not stored.
- **Rate limit:** call frames have no per-device limit today, so none is reused. The
  once-per-device-per-call rule caps forwarded notices at one per callee device per call.
- **Log:** one existing-style call line (`call ringing`: short call and device IDs, `delivered`).

## Strings
"Calling…" is new; "Ringing…" exists. String Catalog / `strings.xml` and the copy deck.

## Tests
Server: forwarded only to the caller and only while ringing; ignored otherwise; one per device per
call. Clients: pure machine tests for Calling → Ringing → Connecting, and that a late ringing notice
after the answer changes nothing.

## Review
Call signaling and server call handling: independent review, then the owner's word before merge.
