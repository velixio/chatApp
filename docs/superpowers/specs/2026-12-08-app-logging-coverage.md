# App logging coverage

Owner request 2026-12-08: collect the data needed to find bugs in every part of the app, not only
calls. Research the same day found that outside calls the apps log almost nothing of their own, so
failures in sign-in, messaging, sync, push, attachments and the database are invisible.

## One log shape on both platforms
Every line from our own code is an event:

    <area>.<operation> <outcome> key=value key=value

- `outcome` is `ok`, `fail` or `retry`. `ok` only for operations worth timing or counting.
- Level: `fail` is error, `retry` is warning (default level on Apple, `Log.w` on Android), `ok` is
  info.
- Common keys: `ms` (duration), `code` (HTTP status or our error code), `err` (the error's type
  name or domain and code, never its message text if it can hold user data), `n` (count),
  `attempt`, `bytes`.
- Apple: `Logger(subsystem: "app.messenger", category: <area>)`. Android: tag `Yapp.<area>`.

Never logged: message text, names, phone numbers, emails, file names, chat or group titles, keys,
tokens, push payloads, IP addresses, account IDs, chat IDs, or other people's device IDs. A message
or attachment may be referred to only by the first 8 characters of its own ID.

## Areas and the events each must log
| Area | Events |
|---|---|
| `signin` | request code, verify, register device, restore session, sign out; each `ok`/`fail` with `ms`, `code` |
| `socket` | connect (`ms`), disconnect (`code`, clean or not), reconnect (`attempt`, wait), ping timeout, resume |
| `sync` | inbox fetch (`n`, `ms`), ack, gap detected, history catch-up |
| `send` | queued, sent (`ms` from queue to server ack), `retry`, `fail` (`code`), given up |
| `receive` | decrypt `ok`/`fail` (`err`), duplicate dropped, stored |
| `crypto` | group join, commit applied or rejected, key package upload, epoch mismatch; error kinds only, never key material |
| `push` | permission state, token received, register `ok`/`fail`, push received (kind), notification shown, extension ran out of time, extension decrypt `fail` |
| `media` | attachment upload and download (`bytes`, `ms`, `code`), encode or decode `fail`, voice note record `fail` |
| `db` | open (`ms`), migration (from, to, `ms`), write `fail`, corruption or unlock `fail` |
| `app` | launch (`ms` to first screen, cold or warm), foreground, background, memory warning, version and OS once per launch |

`calls` keeps its present lines.

## The notification extension and the Android push service
They run in their own process, so today their lines are never uploaded. Each keeps its lines in a
small file in the shared container (Apple app group; Android app files), at most 500 lines, and the
app adds them to its next log upload with the original times. No new upload path.

## Upload
Unchanged (spec 2026-12-08-app-logs-upload.md), with one cut: Apple uploads lines from other
subsystems only at fault level, so system noise stops crowding out our own lines.

## Server and admin
- The Errors page counts error-level lines from every category of ours: `app.messenger/*` and
  Android `Yapp.*`, plus crashes.
- Crash and error occurrences show the OS version and device model the server already stores for
  the device.

## Tests
The formatter is one pure function per platform with unit tests, including a test that the
forbidden kinds of value cannot be passed (typed keys, no free-form dictionary).
