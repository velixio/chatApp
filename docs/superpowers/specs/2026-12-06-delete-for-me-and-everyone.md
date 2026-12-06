# Delete for Me and Delete for Everyone

Status: approved by the owner on 2026-12-06 (2-day limit, build now, part of v0.2.0).
Platforms: iPhone, Mac, Android. No server change.

## Today
- Only the sender's own messages can be deleted, always for everyone, with no time limit
  (Apple `LiveChatStore.delete`, Android `LiveChatStore` ~line 1320, `MessageActions` on both).
- A receiver applies `delete` at any message age (`IncomingHandler` `.delete` / `ContentEnvelope.Delete`).
- `markDeleted` clears the envelope and search text but leaves downloaded media files on disk.

## Rules

### R1. Which options a message offers
| Message | Options in the delete dialog |
|---|---|
| Someone else's, any kind (text, photo, video, voice, file, poll) | Delete for Me |
| Mine, sent (queued to the server), `sentAt` no more than 2 days ago | Delete for Everyone, Delete for Me |
| Mine, older than 2 days | Delete for Me |
| Mine, never queued (failed or still uploading) | Delete for Me (removes it and its pending upload, as today) |

Excluded as today: messages already deleted, system rows, call rows, unsupported rows.
The limit is `DeleteRules.everyoneWindow = 172_800` seconds (2 days), one constant per platform
(`DeleteRules` in AppCore and in Android `core/chats`). The option is re-checked when the user
confirms: if the window closed while the dialog was open, Delete for Everyone does nothing and the
dialog closes (same pattern as `isStillApplicable` / `stillApplies`).

### R2. Delete for Everyone (sender)
Unchanged wire format: `ContentEnvelope.delete(target:)`. The sender's own other devices get it
through the chat as today and apply it.

### R3. Delete for Everyone (receiver check), protocol state, owner review
A received `delete` is applied only when all hold, otherwise ignored:
1. the target exists, is in the same chat, and its sender is the delete's sender (as today);
2. `delete.at - target.sentAt` is between 0 and `everyoneWindow + 300` seconds (5 min clock skew);
3. `now - target.receivedAt` is at most `everyoneWindow + 30 days` (server inbox retention), so a
   late delivery still applies, and a modified client cannot erase older history.
If the target has not arrived yet, ignore the delete (as today).

### R4. Delete for Me, local only
- Removes the message from this device: content, search text, reactions, reply-preview content,
  downloaded media, thumbnails and any pending upload. Cancels a running download of it.
- Keeps a tombstone (`hidden = 1` column via a new migration, or a `hidden_messages` table: builder's
  choice per platform) so the same message re-delivered from the inbox, or a later edit/react/receipt
  for it, is not shown again. Hidden rows are excluded from the chat, chat list preview, search,
  media gallery, unread counts and notifications.
- The chat list preview and time move to the newest remaining message.
- Nothing is sent to anyone. **Not synced to my other devices in this version.** The only channel to
  my own devices is the chat group, which the other person also receives; a private own-device
  channel is a separate, larger protocol change (logged as follow-up F1).
- A reply that quotes a hidden message shows the quote as "Message unavailable" (existing deleted-quote style if one exists).

### R5. Media is erased on every delete
Both Delete for Everyone (sender and receiver side) and Delete for Me erase the message's local
media files and thumbnails. Covers photo, video, voice and file.

### R6. UI
- One menu action "Delete" (existing label, icon, VoiceOver label). Tapping it opens:
  - iPhone/Mac: `confirmationDialog` with title "Delete message?", buttons in this order:
    "Delete for Everyone" (destructive, only when R1 allows), "Delete for Me" (destructive), Cancel.
    When only Delete for Me is offered, the message text is "It's removed from this device only."
  - Android: `AlertDialog` titled "Delete message?". When both options apply: stacked text buttons
    "Delete for everyone", "Delete for me", "Cancel" (Material sentence case). Only Delete for Me:
    body "It's removed from this device only.", buttons "Delete for me" and "Cancel".
- Removes the old string "Delete this message for everyone?" (Apple catalog) and
  `chat_delete_confirm` (Android). New strings go in the String Catalog / `strings.xml`.
- Multi-select delete is out of scope.
- No encryption wording, plain words only (AGENTS.md).

## Tests (each platform)
1. Actions: someone else's message offers Delete with only for-me; own message at 0 s, 2 d - 1 s offers both; at 2 d + 1 s only for-me; never-queued only for-me.
2. Receiver: delete within window applied; `delete.at - sentAt` = window + 301 s ignored; negative ignored; `receivedAt` 33 days ago ignored; wrong sender ignored.
3. Delete for Me: row hidden, media file gone, not shown after re-delivery of the same envelope, later edit/react ignored, chat preview moves to previous message, nothing sent (fake server sees no message).
4. Delete for Everyone erases the media file on both sides.
5. UI test (Apple CI, Android instrumented or Compose test where present): dialog shows the right buttons for own/other message.

## Follow-ups (not in this version)
- F1. Sync Delete for Me to my own devices over a private own-device channel.
- F2. Delete for Everyone in `server_readable` chats does not remove the server escrow copy.
- F3. Multi-select delete: specified below (lead, 2026-12-06), built after v0.4.1.

## F3. Multi-select delete (lead, 2026-12-06)
- Entry: the message menu gets "Select" (Android "Select"), which enters selection mode with that message selected.
  Mac also: ⌘-click a bubble toggles it.
- Selection mode: tapping a bubble toggles it; a selected bubble shows a filled check circle on the leading
  side (SF Symbol `checkmark.circle.fill` / Material check) and accentContainer tint. System, call, deleted and
  unsupported rows can't be selected. The top bar shows "%d selected" (plural rule from the String Catalog /
  `plurals`) and Cancel; the bottom bar shows one Delete button (trash icon, VoiceOver "Delete"), disabled at 0.
  Back / Escape / Cancel leaves selection mode. Leaving the chat clears it.
- Delete dialog, title "Delete %d messages?" (plural; "Delete message?" for 1):
  - every selected message passes R1 for Delete for Everyone → buttons Delete for Everyone, Delete for Me, Cancel;
  - otherwise only Delete for Me with the text "They're removed from this device only." (1: "It's removed from
    this device only.").
  Delete for Everyone sends one `delete` control per message; Delete for Me hides each (R4, R5 apply).
  Rules are re-checked at confirm: a message whose window closed meanwhile gets Delete for Me.
- New `DeleteRules.canDeleteForEveryone(all:)` style helper over the selection, unit-tested.
- Tests: selection toggling and limits, dialog options for mixed selections, window closing during the dialog,
  one UI test per platform.
