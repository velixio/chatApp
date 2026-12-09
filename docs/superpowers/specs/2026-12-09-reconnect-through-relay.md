# Reconnect through the relay

Owner decision 2026-12-09 ("yes, do all"). Calls between a phone on mobile data and a Mac on Wi-Fi
lost their direct path about 12 seconds in, the reconnect kept retrying the same kind of path, and
the Mac gave up after 30 seconds. A relay was offered in every call and never used.

## Behaviour (iPhone, Mac, Android; same numbers)
- A reconnect still starts as today: the first restart 2.5 seconds after the connection drops, then
  one every 5 seconds, giving up at 30 seconds.
- **New:** after the second restart has failed, every further restart in that call uses the relay
  only (ICE transport policy `relay`). The call stays relay-only until it ends; it does not go back.
- If the server gave no relay for the call, nothing changes: restarts continue as today.
- The other device needs no change: a relay-only side still connects to any candidate of the peer.
- Nothing new is shown to the person. The call info page shows the route as it does today.

## Logging
- `calls.reconnect relayOnly attempt=N` when the switch happens. No addresses.
- A retry that is about to be tried again is logged at warning level, not error, on the socket
  (`socket.disconnect retry`, `socket.reconnect retry`) and hang-up (`calls.hangup retry`) lines.
  The final failure (`… fail …`) stays an error. The admin Errors page then lists only what failed.

## Not in this change
- The relay's secure address on port 443 is correct for a separate relay host (`deploy/relay`); on a
  single host the web server owns 443. It is fixed by running the relay on its own public host, not
  by a code change.

## Tests
Pure tests of the reconnect policy on both platforms: attempts 1 and 2 use the normal policy;
attempt 3 onward is relay-only; no relay offered means never relay-only; the switch is logged once.

## Review
Call connection settings: independent review before merge.
