// Package diagnostics stores device health samples (battery, heat, CPU and
// memory) that apps upload, and deletes them after 30 days.
package diagnostics

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"math"
	"net/http"
	"strconv"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/core"
	"github.com/drag0n-flyer/myApp/server/internal/httpx"
	"github.com/drag0n-flyer/myApp/server/internal/ratelimit"
	"github.com/jackc/pgx/v5"
)

const (
	maxBody        = 512 << 10
	maxSamples     = 200
	maxCallBytes   = int64(1e13) // 10 TB, far above any call
	maxCallSeconds = int64(1e7)  // about 115 days
	maxMetricKit   = 20
	maxMKEntry     = 128 << 10
	maxStringLen   = 64
	retention      = 30 * 24 * time.Hour
	maxFutureSkew  = 24 * time.Hour
)

// Module is the diagnostics module.
type Module struct {
	d          core.Deps
	limit      *ratelimit.Limiter // uploads: 30/hour per device
	mkLim      *ratelimit.Limiter // uploads with metrickit entries: 4/day per device
	logLimit   *ratelimit.Limiter // log uploads: 120/hour per device
	logBytes   *ratelimit.Limiter // stored log text: 16 MiB/day per device, in KiB
	crashBytes *ratelimit.Limiter // stored crash text: 4 MiB/day per device, in KiB
	callLim    *ratelimit.Limiter // call records: 60/hour per device
}

// New returns the diagnostics module.
func New(d core.Deps) *Module {
	return &Module{d: d, limit: ratelimit.New(30, time.Hour, d.Now), mkLim: ratelimit.New(4, 24*time.Hour, d.Now),
		logLimit: ratelimit.New(maxLogsHour, time.Hour, d.Now), logBytes: ratelimit.New(maxLogKiBDay, 24*time.Hour, d.Now), crashBytes: ratelimit.New(maxCrashKiBDay, 24*time.Hour, d.Now), callLim: ratelimit.New(maxCallsHour, time.Hour, d.Now)}
}

// Routes registers the diagnostics endpoint.
func (m *Module) Routes(r *httpx.Router) {
	r.Authed("POST /v1/diagnostics/device", m.upload)
	r.Authed("POST /v1/diagnostics/logs", m.uploadLogs)
	r.Authed("POST /v1/diagnostics/call", m.uploadCall)
}

// Run deletes rows older than 30 days once a day until ctx is cancelled.
func (m *Module) Run(ctx context.Context) {
	t := time.NewTicker(24 * time.Hour)
	defer t.Stop()
	for {
		if err := m.PurgeOnce(ctx); err != nil && ctx.Err() == nil {
			m.d.Log.Error("diagnostics purge failed")
		}
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

// PurgeOnce deletes metrics and log lines whose time is older than 30 days.
func (m *Module) PurgeOnce(ctx context.Context) error {
	cutoff := m.d.Now().Add(-retention)
	if _, err := m.d.DB.Exec(ctx, `delete from device_metrics where at < $1`, cutoff); err != nil {
		return err
	}
	if _, err := m.d.DB.Exec(ctx, `delete from device_logs where at < $1`, cutoff); err != nil {
		return err
	}
	_, err := m.d.DB.Exec(ctx, `delete from call_records where started_at < $1`, cutoff)
	return err
}

func bad(msg string) error { return httpx.Err("bad_request", msg) }

type body struct {
	Platform   string            `json:"platform"`
	Model      string            `json:"model"`
	OS         string            `json:"os"`
	AppVersion string            `json:"appVersion"`
	AppBuild   string            `json:"appBuild"`
	Samples    []json.RawMessage `json:"samples"`
	MetricKit  []json.RawMessage `json:"metrickit"`
}

type row struct {
	at   time.Time
	kind string
	data []byte
}

func (m *Module) upload(w http.ResponseWriter, r *http.Request) error {
	p := httpx.PrincipalFrom(r.Context())
	if ok, wait := m.limit.Allow(p.DeviceID); !ok {
		w.Header().Set("Retry-After", strconv.Itoa(int(wait.Seconds())+1))
		return httpx.Err("rate_limited", "too many uploads; try again later")
	}
	raw, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxBody))
	if err != nil {
		return bad("request body is over 512 KiB or unreadable")
	}
	var in body
	if err := json.Unmarshal(raw, &in); err != nil {
		return bad("request body is not valid JSON")
	}
	switch in.Platform {
	case "iphone", "mac", "android":
	default:
		return bad("platform must be iphone, mac or android")
	}
	for _, s := range []string{in.Model, in.OS, in.AppVersion, in.AppBuild} {
		if s == "" || len(s) > maxStringLen {
			return bad("model, os, appVersion and appBuild must be 1 to 64 characters")
		}
	}
	if len(in.Samples) > maxSamples || len(in.MetricKit) > maxMetricKit {
		return bad("too many samples")
	}
	if len(in.Samples)+len(in.MetricKit) == 0 {
		return bad("nothing to store")
	}
	now := m.d.Now()
	rows := make([]row, 0, len(in.Samples)+len(in.MetricKit))
	for _, s := range in.Samples {
		rw, err := parseSample(s, now)
		if err != nil {
			return err
		}
		rows = append(rows, rw)
	}
	for _, mk := range in.MetricKit {
		var obj map[string]json.RawMessage
		if err := json.Unmarshal(mk, &obj); err != nil || obj == nil {
			return bad("metrickit entries must be objects")
		}
		if len(mk) > maxMKEntry {
			return bad("a metrickit entry is over 128 KiB")
		}
		if bytes.Contains(mk, []byte(`\u0000`)) || bytes.IndexByte(mk, 0) >= 0 {
			return bad("a metrickit entry contains a NUL character")
		}
		rows = append(rows, row{at: now, kind: "metrickit", data: mk})
	}

	if len(in.MetricKit) > 0 {
		if ok, wait := m.mkLim.Allow(p.DeviceID); !ok {
			w.Header().Set("Retry-After", strconv.Itoa(int(wait.Seconds())+1))
			return httpx.Err("rate_limited", "too many metrickit uploads; try again later")
		}
	}
	if err := m.store(r.Context(), p.DeviceID, in, rows); err != nil {
		return err
	}
	// Never the body: only the device and the two counts.
	m.d.Log.Info("diagnostics", "dev", core.ShortID(p.DeviceID), "samples", len(in.Samples), "metrickit", len(in.MetricKit))
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (m *Module) store(ctx context.Context, deviceID string, in body, rows []row) error {
	tx, err := m.d.DB.Begin(ctx)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback(ctx) }()
	var b pgx.Batch
	for _, rw := range rows {
		b.Queue(`insert into device_metrics (device_id, at, kind, platform, model, os, app_version, app_build, data)
			values ($1, $2, $3, $4, $5, $6, $7, $8, $9)`,
			deviceID, rw.at, rw.kind, in.Platform, in.Model, in.OS, in.AppVersion, in.AppBuild, rw.data)
	}
	br := tx.SendBatch(ctx, &b)
	for range rows {
		if _, err := br.Exec(); err != nil {
			_ = br.Close()
			return err
		}
	}
	if err := br.Close(); err != nil {
		return err
	}
	return tx.Commit(ctx)
}

var events = map[string]bool{"tick": true, "foreground": true, "background": true, "call_start": true, "call_end": true, "thermal": true}
var activities = map[string]bool{"idle": true, "chat": true, "call_audio": true, "call_video": true}

// parseSample validates one sample and returns it with unknown fields dropped.
func parseSample(raw json.RawMessage, now time.Time) (row, error) {
	var s struct {
		At           *string  `json:"at"`
		Event        *string  `json:"event"`
		Activity     *string  `json:"activity"`
		Thermal      *int     `json:"thermal"`
		BatteryPct   *float64 `json:"battery_pct"`
		Charging     *bool    `json:"charging"`
		LowPower     *bool    `json:"low_power"`
		BatteryTempC *float64 `json:"battery_temp_c"`
		CPUMs        *float64 `json:"cpu_ms"`
		MemMB        *float64 `json:"mem_mb"`
		CallSent     *int64   `json:"call_bytes_sent"`
		CallReceived *int64   `json:"call_bytes_received"`
		CallSeconds  *int64   `json:"call_seconds"`
	}
	if err := json.Unmarshal(raw, &s); err != nil {
		return row{}, bad("a sample has a field of the wrong type")
	}
	if s.At == nil || s.Event == nil || s.Activity == nil || s.Thermal == nil ||
		s.LowPower == nil || s.CPUMs == nil || s.MemMB == nil {
		return row{}, bad("a sample is missing a required field")
	}
	at, err := time.Parse(time.RFC3339, *s.At)
	if err != nil || at.After(now.Add(maxFutureSkew)) {
		return row{}, bad("a sample has a bad time")
	}
	switch {
	case !events[*s.Event]:
		return row{}, bad("a sample has an unknown event")
	case !activities[*s.Activity]:
		return row{}, bad("a sample has an unknown activity")
	case *s.Thermal < 0 || *s.Thermal > 3:
		return row{}, bad("thermal must be 0 to 3")
	case s.BatteryPct != nil && !inRange(*s.BatteryPct, 0, 100):
		return row{}, bad("battery_pct must be 0 to 100")
	case s.BatteryTempC != nil && !inRange(*s.BatteryTempC, -50, 150):
		return row{}, bad("battery_temp_c is out of range")
	case !inRange(*s.CPUMs, 0, 1e12):
		return row{}, bad("cpu_ms is out of range")
	case !inRange(*s.MemMB, 0, 1e6):
		return row{}, bad("mem_mb is out of range")
	case s.CallSent != nil && (*s.CallSent < 0 || *s.CallSent > maxCallBytes):
		return row{}, bad("call_bytes_sent is out of range")
	case s.CallReceived != nil && (*s.CallReceived < 0 || *s.CallReceived > maxCallBytes):
		return row{}, bad("call_bytes_received is out of range")
	case s.CallSeconds != nil && (*s.CallSeconds < 0 || *s.CallSeconds > maxCallSeconds):
		return row{}, bad("call_seconds is out of range")
	}
	out := map[string]any{
		"at": at.UTC().Format(time.RFC3339), "event": *s.Event, "activity": *s.Activity, "thermal": *s.Thermal,
		"battery_pct": s.BatteryPct, "charging": s.Charging, "low_power": *s.LowPower,
		"battery_temp_c": s.BatteryTempC, "cpu_ms": *s.CPUMs, "mem_mb": *s.MemMB,
	}
	if s.CallSent != nil {
		out["call_bytes_sent"] = *s.CallSent
	}
	if s.CallReceived != nil {
		out["call_bytes_received"] = *s.CallReceived
	}
	if s.CallSeconds != nil {
		out["call_seconds"] = *s.CallSeconds
	}
	data, err := json.Marshal(out)
	if err != nil {
		return row{}, err
	}
	return row{at: at, kind: "sample", data: data}, nil
}

func inRange(v, lo, hi float64) bool { return !math.IsNaN(v) && v >= lo && v <= hi }
