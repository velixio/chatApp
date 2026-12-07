# Set up this device again (design, for the owner's approval)

Date: 2026-12-07. Status: **proposed**. Touches keys and device registration, so it is on the
owner's review list before and after it is built.

## Problem

Each device signs its encryption messages with its own signing key. When that key is gone but the
device still holds its chat state, the apps today quietly make a new key and carry on
(Apple `LiveMLSEngine.swift:26-32`, Android `SigningKeys.kt:15-31`). Every existing chat then
breaks silently: the device's messages are refused by the other side, or it cannot read theirs,
and nothing tells the user. This is the same symptom as the lost messages fixed in v0.4.2.

When it happens: the Keychain or Keystore entry is lost while the app's files survive, for
example a device restored or migrated from a backup, a Keychain reset, or (on Android) the
Keystore wrapping key being lost (`SecretsLost`, which has no handler today).

A safeguard that only refuses to start was built and then held back in v0.4.2, because it left
the user stuck on "Your chats couldn't be opened" with no way out. This design adds the way out.

## Decision proposed

When the key is gone but chat state exists, the app does not make a new key. It shows one
screen that lets the user set the device up again. Setting up again is the existing sign-out
followed straight away by the existing sign-in, so there is no new protocol and no new server
endpoint.

### Detection (both platforms)

At messaging start, before the engine opens:

| Signing key | Chat state on disk | Today | Proposed |
|---|---|---|---|
| present | any | start | start (no change) |
| not found | none (first launch) | make a key | make a key (no change) |
| not found | present | make a key silently | **stop: "set up again" screen** |
| unreadable (other Keychain or Keystore error) | any | Apple: "couldn't be opened"; Android: unhandled | "couldn't be opened, Try again" (no wipe: the error may be temporary) |
| Android `SecretsLost` | any | unhandled | **"set up again" screen** |

"Chat state present" means the MLS folder holds anything besides its lock file (the reviewer
confirmed the key is saved before the engine writes anything, so an interrupted first launch
cannot trigger this).

### The screen

Full screen, not an alert, shown instead of the chat list. Proposed words (owner to approve;
they go into the copy deck):

- Title: **Set up this device again**
- Text: **This device can't open your chats anymore. Set it up again to keep using [App]. Messages
  on this device are removed; you can restore them only from a backup.**
- Primary button: **Set up again**
- Secondary text button: **Not now** (closes the screen; the chat list shows an empty state
  with the same button, so the way back is always visible)

No technical words ("key", "keychain", "encryption") appear, per AGENTS.md.

### What "Set up again" does

1. Remove this device from the account on the server (`DELETE /v1/devices/{own}`), exactly as
   sign-out does. If the server can't be reached, nothing is wiped and the screen says
   "Couldn't reach the server. Try again." (existing sign-out behaviour).
2. Wipe local data with the existing sign-out wipe (database, media, MLS folder, and on Android
   the secrets).
3. Open sign-in with the account's email filled in (kept from before the wipe, in memory only).
4. Signing in creates a new device, as on a new phone. The user's other devices add it to every
   chat, and contacts see "added a new device" and "Safety number changed", as for any new
   device. This visibility is required (threat model OPEN-7).

### Also fixed as part of this

- Apple sign-out does not delete the signing key from the Keychain today
  (`LiveMessaging.deleteSigningKey` is an empty stub, `LiveMessaging.swift:66-68`). It must
  delete it, so no stale key is left behind.
- Android: an engine start failure is not caught at all (`AppGraph.kt:550`). It gets the same
  "couldn't be opened, Try again" handling Apple has.
- A crash report code `device_setup_needed` (sent only if the user has crash reports on), so we
  learn how often this happens.

## What the user loses, said plainly

Messages on this device. Their account, contacts, groups and their other devices are unaffected.
This matches GOAL.md: email recovery restores the account, not message history.

## Tests

- Unit (both platforms): the detection table above, row by row, with fake key stores and a
  temporary MLS folder.
- Unit: "Set up again" with the server down wipes nothing; with the server up, removes the
  device, wipes, and lands on sign-in with the email filled in.
- UI test (iPhone and Mac): a debug-only switch that deletes the signing key, then launch: the
  screen appears, "Not now" shows the empty state, "Set up again" reaches sign-in.
- Apple sign-out leaves no signing key in the Keychain.

## Out of scope

- Restoring history from a backup (separate feature).
- Detecting a key that is present but wrong (no case seen).

## Open points for the owner

1. The screen's words above.
2. Whether "Not now" should exist. Recommended: yes, so the user can still read their settings
   and decide; nothing works until they set up again.
3. Approval to build it, after which it gets an independent review because it touches keys.
