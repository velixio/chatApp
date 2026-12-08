# App logs on the server

Owner decision, 2026-12-08: every app sends its own log lines to our server, so call and sync
problems can be read there without asking the user to copy logs. On for everyone, linked to the
device, for now (the same rule as device metrics; it will be reduced later).

## What is sent
- iPhone and Mac: the app process's own log entries, read with `OSLogStore(scope:
  .currentProcessIdentifier)` (OSLog is a system framework, not a new dependency). Keep entries
  whose subsystem is the bundle identifier, `app.messenger`, or starts with the bundle
  identifier, plus every entry of level error or fault from any subsystem of the process
  (WebRTC and system frameworks included). Read from the last uploaded entry date onward.
- Android: the app process's own lines from `logcat -d -v epoch,uid --pid=<own pid>` (allowed for
  an app's own process; no permission). Every line of the process, WebRTC native logs included.
- Each line: `{"at": RFC 3339 with milliseconds, "level": "debug|info|notice|error|fault",
  "cat": "<subsystem/category or Android tag>", "msg": "<text>"}`. `msg` is cut at 2,000
  characters. Lines are sent as the logging code wrote them: the existing rule stays that code
  never logs message text, names, keys or tokens; the redacted `<private>` values stay redacted.
- Not sent: anything from other apps or the system log outside the app's process, and the
  notification service extension (a separate process).

## When
- Collected into an on-device queue (cap 20,000 lines; drop the oldest).
- Uploaded every 2 minutes while the app is in the foreground and there is something new, at
  app to background, and 10 seconds after a call ends. Batches of at most 2,000 lines.
- Failures stay queued; no retry faster than 1 minute.

## Server
- `POST /v1/diagnostics/logs` (device session). Body: `{"platform","appVersion","appBuild",
  "lines":[...]}`, gzip allowed (`Content-Encoding: gzip`). Body cap 2 MiB after decompression;
  at most 2,000 lines; rate limit 120 requests an hour per device. 204 on success; 400
  `bad_request` on a bad body; 413 `too_large`.
- Migration `6008_device_logs.sql`: table `device_logs(id bigserial, device_id, account_id,
  at timestamptz, level text, cat text, msg text, platform text, app_version text, received_at
  timestamptz)`, indexes on `(device_id, at)` and `(account_id, at)`. Rows older than 30 days
  are deleted daily (the existing diagnostics purge job). Unknown fields are dropped.
- Admin: `GET /admin/api/accounts/{id}/logs?since=<RFC 3339>&device=<id>&q=<substring>&limit=<n,
  max 5,000>`, newest first, plain JSON. A "Logs" link on the account detail page shows them in
  a monospace table (time in IST, level, cat, msg) with a search box and device filter.
- Server log: one line per upload (dev short, line count). Never the lines themselves.

## Disclosure (owner)
Privacy policy: "Diagnostics: the app's own technical log (connection and call events, errors),
linked to your device, kept 30 days. It never contains your messages or contacts."

## Review
Authenticated API and diagnostics data: owner review list.
