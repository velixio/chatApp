# Device health metrics (heat and battery)

Owner decision, 2026-12-07: collect heat and battery data from every device, on for everyone,
linked to the device ID, stored on our server so we can optimise energy use later.

## What a device records
One sample every 5 minutes while the app is in the foreground, plus one at each of these
events: app to foreground, app to background, call start, call end, thermal state change.

| Field | Type | iPhone | Mac | Android |
|---|---|---|---|---|
| `at` | RFC 3339 time | yes | yes | yes |
| `event` | `tick`, `foreground`, `background`, `call_start`, `call_end`, `thermal` | yes | yes | yes |
| `activity` | `idle`, `chat`, `call_audio`, `call_video` | yes | yes | yes |
| `thermal` | 0 nominal, 1 fair, 2 serious, 3 critical | `ProcessInfo.thermalState` | `ProcessInfo.thermalState` | `PowerManager.currentThermalStatus` mapped 0-1 to 0, 2-3 to 1, 4 to 2, 5-6 to 3 |
| `battery_pct` | 0-100 or null | `UIDevice.batteryLevel` | IOKit power source, null on desktops | `BatteryManager.BATTERY_PROPERTY_CAPACITY` |
| `charging` | bool or null | `UIDevice.batteryState` | IOKit | `BatteryManager.isCharging` |
| `low_power` | bool | `isLowPowerModeEnabled` | `isLowPowerModeEnabled` | `PowerManager.isPowerSaveMode` |
| `battery_temp_c` | number or null | null | null | `EXTRA_TEMPERATURE` / 10 |
| `cpu_ms` | app CPU time since the previous sample | `task_info` / `getrusage` | same | `Process.getElapsedCpuTime` delta |
| `mem_mb` | app resident memory | `task_vm_info.phys_footprint` | same | `Debug.getPss` / 1024 |
| `call_bytes_sent` | integer >= 0, optional | bytes sent in the call so far, with packet overhead (the same count as "Data used") | same | not yet |
| `call_bytes_received` | integer >= 0, optional | bytes received in the call so far, same count | same | not yet |
| `call_seconds` | integer >= 0, optional | call length so far, in seconds | same | not yet |

The three `call_*` fields are totals for the current call. They are sent on `call_end` samples and on
ticks during a call, and left out of every other sample. The server stores them only when present.

iPhone and Mac also send each MetricKit daily payload (`MXMetricPayload.jsonRepresentation()`,
and `MXDiagnosticPayload` for hangs and CPU exceptions) as `kind: "metrickit"`. MetricKit is a
system framework, not a new dependency.

Never recorded: location, contacts, message data, names, IP addresses, other apps.

## Upload
- Samples queue on the device (cap 2,000; drop the oldest).
- Upload when the app goes to background and at most once an hour while in the foreground,
  in batches of at most 200 samples.
- Failures stay queued; no retries faster than every 5 minutes.

## Server
- `POST /v1/diagnostics/device` (device session). Body:
  `{"platform","model","os","appVersion","appBuild","samples":[...],"metrickit":[...]}`.
- Validates every field against the table above; unknown fields are dropped, not stored.
  Body cap 512 KiB; rate limit 30 requests an hour per device.
- Table `device_metrics(device_id, at, kind, platform, model, os, app_version, data jsonb)`,
  `kind` is `sample` or `metrickit`. Rows older than 30 days are deleted daily.
- Returns 204. Rejected bodies return 400 with code `bad_request`.
- Logs one line per upload: dev (short), sample count, metrickit count.

## Disclosure (owner)
- Privacy policy: "Diagnostics: battery level, charging state, device temperature state, app
  CPU and memory use, linked to your device, kept 30 days."
- App Store privacy label: Diagnostics, Performance Data, linked to the user, not used for
  tracking. Play Data safety: the same.

## Later (not in this change)
Admin dashboard charts; per-version energy reports.
