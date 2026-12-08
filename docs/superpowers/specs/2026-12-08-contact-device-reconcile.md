# Every device of a contact gets chats and calls

Owner decision, 2026-12-08: a person may use the app on several devices, and reinstalling makes a
new device. Nobody has to sign out anywhere. Every active device of every member gets the
messages, and every active device rings on a call; the first device to answer takes the call and
the others stop ringing (the server already does this: `calls/machine.go` Answer).

## The gap today
`DeviceSync` adds only the user's **own** new devices to conversations, and only from another
own device. A contact's new device (or a reinstall with no other own device) is never added to the
existing direct and group conversations, so it gets no messages, and call rings, sealed with the
conversation's keys, cannot be opened on it. Example 2026-12-08: account `android` has device
70131a22 (old install, in 3 conversations, 3 undelivered) and bec8c1c7 (new, in none).

## Server
1. **Active device**: not revoked and `last_seen_at` within 30 days. A device not seen for 30
   days is *stale*.
2. `GET /v1/conversations/{id}` (direct and group) adds `missingDevices: [deviceID]`: active
   devices of current member accounts that are not in `conversation_devices`, and
   `staleDevices: [deviceID]`: devices in `conversation_devices` that are stale, revoked or
   deleted. Both empty when nothing to do.
3. When an account gets a new device (signup on a new device, sign-in, reinstall), every device
   that shares a conversation with that account gets a realtime event (and a stored inbox item, no
   push) `devices.changed` `{accountID, conversations:[id]}` naming the conversations to fix.
4. Sending a message to a conversation that has `missingDevices` still succeeds (no delivery is
   blocked), and the response carries `missingDevices` so the sender fixes it right away.
5. Calls ring only active devices of the callee account.
6. Commits: the existing rules already let a member device add devices of member accounts and,
   in a direct conversation, remove any device. Groups: also allow removing a stale, revoked or
   deleted device of a member account (today only own devices or non-members). Concurrent fixes
   are resolved by the existing epoch check (`409 stale_epoch`).
7. Admin: on the account page, each device shows last seen and an "active/stale" label, and a
   **Remove device** button (audited) that revokes it.

## Apps (iPhone, Mac, Android; same rules)
1. Reconcile a conversation when: `devices.changed` names it, a send response has
   `missingDevices`, the app starts (all conversations, at most once an hour), and before
   placing a call to a contact.
2. Reconcile = fetch the conversation; for `missingDevices` claim one KeyPackage each and commit
   an add (with Welcome); for `staleDevices` commit a remove. One commit may do both. On
   `409 stale_epoch`: process pending commits, fetch again, retry (at most 3 times); if the other
   side already fixed it, nothing to do. A device with no KeyPackage is skipped and retried at the
   next trigger.
3. Only one device does it at a time per conversation: wait a random 0–3 s before committing so two
   members don't race; the epoch check settles any race left.
4. The new device joins from the Welcome as today. It does not get older messages (no history
   transfer in this change); it gets everything sent after it was added.
5. The chat shows nothing about devices being added (no encryption labels in the chat). The chat
   info page keeps its device list.
6. Calls: when a ring arrives on several devices, all ring; the first to answer connects; the
   others stop with "Answered on another device". Two near-simultaneous answers: the server keeps
   the first; the second device gets `call.ended` `answered_elsewhere` and stops.

## Tests
Server: missing/stale lists, the event fan-out, send response, ring only active devices, group
removal of a stale member device, admin remove. Apps: reconcile on each trigger with a fake server
(new contact device added, stale removed, stale_epoch retry, no KeyPackage skip, both members
racing), and a call ringing two devices where the second answer ends with answered elsewhere.

## Review
Protocol state and MLS membership: owner review list; an independent review of each part before
merge.
