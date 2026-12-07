# Crash and error reports (plan)

Date: 2026-12-07. Owner's request: send crash and error reports from the apps and the server to
the project's Supermetry project ("App Monitoring"), so faults are seen without the owner finding
them by hand. Status of each part is at the end.

## Decisions

| # | Decision | Made by |
|---|---|---|
| 1 | Reports go to the Supermetry project the owner gave (hosted, project 32). | Owner |
| 2 | No Sentry SDK. Each platform has a small sender of its own that speaks the Sentry envelope format, which Supermetry accepts. Reason: no new dependency in a privacy app, and we control every field that leaves the device. | Lead, reversible |
| 3 | Off by default in the apps. One switch in Settings: "Send crash reports". | Lead, awaiting the owner's confirmation |
| 4 | The address (DSN) is build configuration, never in the repository: repository variable `CRASH_REPORT_DSN`, passed to the builds. A build without it has no reporting code path active and shows no switch. Forks and self-built apps therefore report nowhere. | Lead, follows the config-out-of-repo rule |
| 5 | The server reports only when its operator sets `CRASH_REPORT_DSN` in the server environment. Default: off. | Lead |

## What a report may contain (allow-list)

Only these fields, on every platform. Anything not listed is not sent.

- kind: `crash` or `error`; an error code from a fixed list in code (for example `mls_engine_unavailable`, `send_rejected:no_peer_device`). Never a free-text error description from the system or the server.
- exception type or signal name; stack frames as module, function, file name, line (app and library symbols only).
- app version and build, platform (`ios`, `macos`, `android`, `server`), OS version, device model (for example `iPhone16,2`).
- time of the event, rounded to the minute.
- a random report ID.

Never sent: message text, chat or contact names, account, device or conversation IDs, usernames,
phone numbers, emails, keys, tokens, server host name, IP-derived data added by us, log lines,
file paths under the user's home folder (frames carry the file's base name only).
No user ID and no install ID: reports cannot be linked to a person or to each other.

## Wire format

- DSN: `https://<key>@<host>/<project>`. Endpoint: `POST https://<host>/api/<project>/envelope/`.
- Header: `X-Sentry-Auth: Sentry sentry_version=7, sentry_key=<key>, sentry_client=app-reporter/1`;
  `Content-Type: application/x-sentry-envelope`.
- Body, three lines of JSON separated by `\n`:
  1. `{"event_id":"<32 hex>","sent_at":"<RFC 3339>"}`
  2. `{"type":"event","length":<bytes of line 3>}`
  3. the event: `event_id`, `timestamp`, `platform` (`native` for iPhone and Mac, `java` for Android, `go` for the server), `level` (`fatal` for a
     crash, `error` otherwise), `release` (`app@<version>+<build>`; `server@<version>` for the server), `environment` (`release` or
     `debug`), `tags` (`{"app.platform": ..., "report.kind": ..., "report.code": ...}`),
     `contexts` (`os`: name, version; `device`: model), and
     `exception.values[0]`: `type`, `value` (the code, or the signal name), `stacktrace.frames`
     (oldest first, the crash site last, at most 64 frames on every platform, the frames nearest the crash are kept; omitted when there are none; each `module`, `function`, `filename`, `lineno` (omitted when unknown), `in_app`).
- One attempt per report plus one retry at next launch; then the report is dropped. Queue limit:
  20 reports, 64 KB each, kept in the app's own storage, deleted after sending or after 7 days.
- Rate limit: at most one error report per code per app launch and at most 5 error reports per launch
  in total. Crashes are not limited by this.
- Crashes from before the switch was turned on are not sent (the date is stored when it goes on
  and cleared when it goes off).
- Redirects are not followed. `sent_at` and `timestamp` are rounded down to the minute.
- A non-2xx answer or no network never affects the app. No report is ever sent while the switch
  is off, including reports queued earlier: turning the switch off deletes the queue.

## Parts

### A. Shared rules (Swift, `AppCore/Reports`)
`ReportDSN` (parse and validate: https only, key, host, numeric project), `ReportEvent` (the
allow-listed fields), `ReportEnvelope.encode(event, dsn, now)`, `ReportCode` (the fixed list),
`ReportQueue` rules (limits, expiry). Unit tests run on Linux.

### B. iPhone and Mac
- `CrashReportDSN` in Info.plist from the build setting `CRASH_REPORT_DSN` (empty by default in
  `project.yml`), read in `AppConfig`.
- Crashes: MetricKit (`MXMetricManager`, `MXCrashDiagnostic`), delivered by the system on a later
  launch. Frames come from the diagnostic's call stack tree (binary name, offset; symbol names
  where the system gives them).
- Errors: `Reporter.report(_ code: ReportCode)` at a few places only: messaging engine could not
  start; a send ended `failed` with a server code; a call ended with a setup failure.
- Settings: a "Send crash reports" switch with the footnote "Sends technical details about
  crashes and errors to the developers. Never your messages, contacts or keys." Hidden when the
  build has no DSN. Strings in the String Catalog; VoiceOver label on the switch.

### C. Android
- `BuildConfig.CRASH_REPORT_DSN` from the Gradle property or environment variable of the same
  name (empty by default).
- Crashes: a default uncaught-exception handler that writes the allow-listed report to the queue
  and then calls the previous handler. Sent at next launch. Native crashes are out of scope.
- Errors and the Settings switch as in B, with the same strings.

### D. Server
- `CRASH_REPORT_DSN` in the environment (documented in `deploy/.env.example`, empty).
- A recover wrapper around the HTTP handlers and the background workers reports a panic (type,
  frames, server version) and then lets the existing behaviour continue. No request data.

### E. Build wiring (needs the owner's approval: workflow edits)
- Owner sets the repository variable `CRASH_REPORT_DSN` to the address given on 2026-12-07.
- `ios-testflight.yml`, `mac-developer-id.yml`, `mac-build.yml`, `ios-build.yml`,
  `android-build.yml`: pass the variable to the build, validated the same way `SERVER_HOST` is.

### F. Documents
- Privacy note and the admin guide: what is sent, to whom, how to turn it off; the copy deck gets
  the two new strings.

## Review and release
- Parts A to D get one independent review focused on what leaves the device (the allow-list).
- Ships in the release after v0.4.2. Until part E is approved and the variable is set, no build
  reports anything.

## Status
- [x] A shared rules
- [x] B iPhone and Mac (not yet compiled in CI)
- [x] C Android (not yet compiled in CI). Hooks for rejected sends and failed call setup are not in this version (they need changes inside messaging and call state code).
- [x] D server
- [x] E build wiring (owner approved the workflow edits and set the variable on 2026-12-07)
- [x] F documents (the threat model has a Crash reports paragraph; the privacy policy line is the owner's text and still says TO BE FILLED IN; copy deck strings not checked here)
- [ ] review

## Owner's checklist
1. Set the repository variable `CRASH_REPORT_DSN`.
2. Approve the workflow edits (part E).
3. In the Supermetry project, turn on the setting that prevents storing IP addresses. Then open one
   stored event from each platform (iPhone or Mac, Android, server) and confirm it has no IP address
   and no user.
