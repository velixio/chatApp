# Call quality record

Owner decision 2026-12-08: collect one quality record per call from each device, shown on an admin
Calls page, kept 30 days, without storing who the other person was.

## Why
Call problems (flicker, slow connect, relay instead of direct) are found today by reading raw device
logs. One small record per call makes them countable: how many calls connect, how fast, on which
path, with how many freezes, per platform and app version.

## What a device records (one record when a call ends)
| Field | Type | Values |
|---|---|---|
| `startedAt` | RFC 3339 time | when the user tapped call, or the call started ringing |
| `role` | string | `caller`, `callee` |
| `video` | bool | the call had video at any time |
| `outcome` | string | `connected`, `failed`, `missed`, `declined`, `cancelled`, `busy` |
| `endReason` | string | `hangup`, `remoteHangup`, `iceFailed`, `timeout`, `signalingLost`, `localError`, `other` |
| `setupMs` | int, optional | tap (caller) or answer (callee) to media connected |
| `durationS` | int | connected time; 0 when never connected |
| `pathLocal`, `pathRemote` | string, optional | `host`, `srflx`, `prflx`, `relay` (last selected pair) |
| `relayProto` | string, optional | `udp`, `tcp`, `tls` (only when `pathLocal` is `relay`) |
| `pathChanges` | int | selected pair changes after the first |
| `iceDisconnects` | int | times ICE left connected during the call |
| `rttMs` | int, optional | median round-trip time |
| `lossPct` | number, optional | highest 10-second packet loss, 0 to 100 |
| `freezeCount`, `freezeMs` | int | incoming video freezes and their total time |
| `tierChanges` | int | video quality changes sent |
| `captureRestarts` | int | camera restarts after the first start |
| `topTier`, `lowTier` | string, optional | `p180`, `p360`, `p540`, `p720`, `p1080` |
| `limit` | string, optional | most common limit while sending video: `none`, `bandwidth`, `cpu` |
| `network` | string | `wifi`, `cellular`, `wired`, `other` (at call start) |
| `dataMode` | string | `high`, `balanced`, `dataSaver` |

Never recorded: the other person's account, device or name; the call ID; the chat; IP addresses,
ports or candidate strings; anything from the media.

## Upload
- `POST /v1/diagnostics/call` (device session), JSON body with the fields above. Sent when the call
  ends; if that fails, kept (at most 20 records) and sent with the next log upload.
- The server takes the platform, app version, device and account from the session and headers, as
  the log upload does.

## Server
- Table `call_records`: `id`, `device_id`, `account_id`, `platform`, `app_version`, `received_at`,
  and one column per field above. Index on `started_at`.
- Validates every field against the table: unknown fields are dropped, a value outside its set or
  range rejects the record with `bad_request`. `startedAt` must be within 30 days back and 10
  minutes ahead. Body limit 4 KiB. Rate limit: 60 records per device per hour.
- Rows older than 30 days are deleted daily, with the device logs. Deleting a device or account
  deletes its records.
- Module: `server/internal/diagnostics` (next to the logs).

## Admin
- `GET /admin/api/calls`: newest first, 50 per page, filters `platform`, `version`, `outcome`,
  `path` (`direct` = neither side `relay`; `relay`), `video`, `device`.
- `GET /admin/api/calls/summary?days=7`: calls, connected %, median and 90th percentile `setupMs`,
  relay %, calls with a freeze %, grouped by platform and app version.
- Calls page in the admin web (linked in the nav after Errors): the summary as a table, then the
  list. Same look and components as the Errors page. The page shows the device as the other admin
  pages do.

## Disclosure (owner)
The two devices of one call each upload a record at about the same time. The records do not name
each other, but matching times could link them. This is accepted for now, like the device logs.
Privacy policy line owed before a store release: "Call quality data (connection time, network
path type, freezes), linked to your device, kept 30 days. Never who you called."

## Order of work
1. Server and admin (this spec, now).
2. Apple and Android clients, after `fix/apple-video-flicker` and `fix/android-video-flicker`
   merge: they add the path and freeze numbers the record needs.
