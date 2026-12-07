package diagnostics_test

import (
	"bytes"
	"context"
	"encoding/json"
	"log/slog"
	"strings"
	"testing"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/core"
	"github.com/drag0n-flyer/myApp/server/internal/diagnostics"
	"github.com/drag0n-flyer/myApp/server/internal/testkit"
)

type env struct {
	d   core.Deps
	c   *testkit.Client
	m   *diagnostics.Module
	dev core.Principal
	log *bytes.Buffer
}

func newEnv(t *testing.T) env {
	t.Helper()
	buf := &bytes.Buffer{}
	d, _ := testkit.NewDeps(t, func(d *core.Deps) { d.Log = slog.New(slog.NewTextHandler(buf, nil)) })
	m := diagnostics.New(d)
	return env{d, testkit.Serve(t, d, m), m, testkit.Account(t, d, "ana"), buf}
}

func (e env) sample(at time.Time) map[string]any {
	return map[string]any{
		"at": at.UTC().Format(time.RFC3339), "event": "tick", "activity": "chat", "thermal": 1,
		"battery_pct": 80, "charging": false, "low_power": false, "battery_temp_c": nil,
		"cpu_ms": 120, "mem_mb": 95.5,
	}
}

func (e env) body(samples ...map[string]any) map[string]any {
	ss := []any{}
	for _, s := range samples {
		ss = append(ss, s)
	}
	return map[string]any{"platform": "iphone", "model": "iPhone16,1", "os": "27.0", "appVersion": "0.5.0",
		"appBuild": "12", "samples": ss, "metrickit": []any{map[string]any{"a": 1}}}
}

func (e env) count(t *testing.T) int {
	t.Helper()
	var n int
	if err := e.d.DB.QueryRow(context.Background(), `select count(*) from device_metrics`).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func TestValidUploadStoresAndDropsUnknownFields(t *testing.T) {
	e := newEnv(t)
	s := e.sample(e.d.Now())
	s["contacts"] = "secret"
	b := e.body(s)
	b["extra"] = "x"
	if r := e.c.Do(&e.dev, "POST", "/v1/diagnostics/device", b); r.Status != 204 {
		t.Fatalf("status: %s", r)
	}
	if n := e.count(t); n != 2 {
		t.Fatalf("rows = %d, want 2", n)
	}
	var data []byte
	var model string
	if err := e.d.DB.QueryRow(context.Background(),
		`select data, model from device_metrics where kind='sample'`).Scan(&data, &model); err != nil {
		t.Fatal(err)
	}
	var got map[string]any
	_ = json.Unmarshal(data, &got)
	if _, ok := got["contacts"]; ok || got["event"] != "tick" || got["mem_mb"] != 95.5 || model != "iPhone16,1" {
		t.Fatalf("stored %v %s", got, model)
	}
	if !strings.Contains(e.log.String(), "diagnostics") || strings.Contains(e.log.String(), "iPhone16") ||
		strings.Contains(e.log.String(), "secret") {
		t.Fatalf("log = %s", e.log)
	}
}

func TestCallFieldsStoredWhenPresent(t *testing.T) {
	e := newEnv(t)
	s := e.sample(e.d.Now())
	s["event"] = "call_end"
	s["call_bytes_sent"] = 1200000
	s["call_bytes_received"] = 3400000
	s["call_seconds"] = 61
	plain := e.sample(e.d.Now())
	if r := e.c.Do(&e.dev, "POST", "/v1/diagnostics/device", e.body(s, plain)); r.Status != 204 {
		t.Fatalf("status: %s", r)
	}
	rows, err := e.d.DB.Query(context.Background(), `select data from device_metrics where kind='sample' order by at, data::text`)
	if err != nil {
		t.Fatal(err)
	}
	defer rows.Close()
	withCall, without := 0, 0
	for rows.Next() {
		var data []byte
		_ = rows.Scan(&data)
		var got map[string]any
		_ = json.Unmarshal(data, &got)
		if got["event"] == "call_end" {
			if got["call_bytes_sent"] != float64(1200000) || got["call_bytes_received"] != float64(3400000) || got["call_seconds"] != float64(61) {
				t.Fatalf("stored %v", got)
			}
			withCall++
		} else {
			for _, k := range []string{"call_bytes_sent", "call_bytes_received", "call_seconds"} {
				if _, ok := got[k]; ok {
					t.Fatalf("%s stored on a sample without it", k)
				}
			}
			without++
		}
	}
	if withCall != 1 || without != 1 {
		t.Fatalf("rows with=%d without=%d", withCall, without)
	}
}

func TestInvalidRejected(t *testing.T) {
	e := newEnv(t)
	now := e.d.Now()
	cases := map[string]func(b map[string]any, s map[string]any){
		"bad event":       func(b, s map[string]any) { s["event"] = "nope" },
		"bad activity":    func(b, s map[string]any) { s["activity"] = "x" },
		"thermal 4":       func(b, s map[string]any) { s["thermal"] = 4 },
		"battery 101":     func(b, s map[string]any) { s["battery_pct"] = 101 },
		"bad time":        func(b, s map[string]any) { s["at"] = "yesterday" },
		"future time":     func(b, s map[string]any) { s["at"] = now.Add(48 * time.Hour).Format(time.RFC3339) },
		"missing cpu":     func(b, s map[string]any) { delete(s, "cpu_ms") },
		"neg mem":         func(b, s map[string]any) { s["mem_mb"] = -1 },
		"neg call bytes":  func(b, s map[string]any) { s["call_bytes_sent"] = -1 },
		"frac call bytes": func(b, s map[string]any) { s["call_bytes_received"] = 1.5 },
		"huge call secs":  func(b, s map[string]any) { s["call_seconds"] = 1e12 },
		"str call secs":   func(b, s map[string]any) { s["call_seconds"] = "9" },
		"charging str":    func(b, s map[string]any) { s["charging"] = "yes" },
		"platform":        func(b, s map[string]any) { b["platform"] = "palm" },
		"long model":      func(b, s map[string]any) { b["model"] = strings.Repeat("a", 65) },
		"metrickit":       func(b, s map[string]any) { b["metrickit"] = []any{"str"} },
		"201 samples": func(b, s map[string]any) {
			ss := []any{}
			for i := 0; i < 201; i++ {
				ss = append(ss, e.sample(now))
			}
			b["samples"] = ss
		},
		"nul in metrickit": func(b, s map[string]any) { b["metrickit"] = []any{map[string]any{"a": "x\u0000y"}} },
		"metrickit 129k": func(b, s map[string]any) {
			b["metrickit"] = []any{map[string]any{"blob": strings.Repeat("a", 128*1024)}}
		},
		"empty": func(b, s map[string]any) { b["samples"] = []any{}; b["metrickit"] = []any{} },
	}
	for name, mut := range cases {
		s := e.sample(now)
		b := e.body(s)
		mut(b, s)
		if r := e.c.Do(&e.dev, "POST", "/v1/diagnostics/device", b); r.Status != 400 || r.Code() != "bad_request" {
			t.Errorf("%s: %s", name, r)
		}
	}
	if r := e.c.Do(&e.dev, "POST", "/v1/diagnostics/device", []byte("{nope")); r.Status != 400 {
		t.Errorf("bad json: %s", r)
	}
	if n := e.count(t); n != 0 {
		t.Fatalf("rows = %d", n)
	}
}

func TestBodyOverCapRejected(t *testing.T) {
	e := newEnv(t)
	b := e.body(e.sample(e.d.Now()))
	b["metrickit"] = []any{map[string]any{"blob": strings.Repeat("a", 512*1024)}}
	enc, _ := json.Marshal(b)
	if r := e.c.Do(&e.dev, "POST", "/v1/diagnostics/device", enc); r.Status != 400 {
		t.Fatalf("status: %s", r)
	}
	if n := e.count(t); n != 0 {
		t.Fatalf("rows = %d", n)
	}
}

func TestUnauthenticated(t *testing.T) {
	e := newEnv(t)
	if r := e.c.Do(nil, "POST", "/v1/diagnostics/device", e.body(e.sample(e.d.Now()))); r.Status != 401 {
		t.Fatalf("status: %s", r)
	}
}

func TestRateLimit(t *testing.T) {
	e := newEnv(t)
	for i := 0; i < 30; i++ {
		if r := e.c.Do(&e.dev, "POST", "/v1/diagnostics/device", e.samplesOnly()); r.Status != 204 {
			t.Fatalf("call %d: %s", i, r)
		}
	}
	if r := e.c.Do(&e.dev, "POST", "/v1/diagnostics/device", e.samplesOnly()); r.Status != 429 {
		t.Fatalf("31st: %s", r)
	}
}

func (e env) samplesOnly() map[string]any {
	b := e.body(e.sample(e.d.Now()))
	b["metrickit"] = []any{}
	return b
}

func TestPurgeDeletesOlderThan30Days(t *testing.T) {
	e := newEnv(t)
	now := e.d.Now()
	old := e.sample(now.Add(-31 * 24 * time.Hour))
	fresh := e.sample(now.Add(-29 * 24 * time.Hour))
	if r := e.c.Do(&e.dev, "POST", "/v1/diagnostics/device", e.body(old, fresh)); r.Status != 204 {
		t.Fatalf("status: %s", r)
	}
	if n := e.count(t); n != 3 {
		t.Fatalf("rows = %d", n)
	}
	if err := e.m.PurgeOnce(context.Background()); err != nil {
		t.Fatal(err)
	}
	if n := e.count(t); n != 2 { // fresh sample and the metrickit row (at = now)
		t.Fatalf("after purge rows = %d, want 2", n)
	}
}

func TestMetricKitLimit4PerDay(t *testing.T) {
	e := newEnv(t)
	for i := 0; i < 4; i++ {
		if r := e.c.Do(&e.dev, "POST", "/v1/diagnostics/device", e.body(e.sample(e.d.Now()))); r.Status != 204 {
			t.Fatalf("call %d: %s", i, r)
		}
	}
	if r := e.c.Do(&e.dev, "POST", "/v1/diagnostics/device", e.body(e.sample(e.d.Now()))); r.Status != 429 {
		t.Fatalf("5th with metrickit: %s", r)
	}
	b := e.body(e.sample(e.d.Now()))
	b["metrickit"] = []any{}
	if r := e.c.Do(&e.dev, "POST", "/v1/diagnostics/device", b); r.Status != 204 {
		t.Fatalf("samples only: %s", r)
	}
}

func TestStoresAppBuild(t *testing.T) {
	e := newEnv(t)
	if r := e.c.Do(&e.dev, "POST", "/v1/diagnostics/device", e.body(e.sample(e.d.Now()))); r.Status != 204 {
		t.Fatalf("status: %s", r)
	}
	var n int
	if err := e.d.DB.QueryRow(context.Background(), `select count(*) from device_metrics where app_build = '12'`).Scan(&n); err != nil || n != 2 {
		t.Fatalf("app_build rows = %d err %v", n, err)
	}
}

func TestRunPurgesOnStart(t *testing.T) {
	e := newEnv(t)
	old := e.sample(e.d.Now().Add(-31 * 24 * time.Hour))
	b := e.body(old)
	b["metrickit"] = []any{}
	if r := e.c.Do(&e.dev, "POST", "/v1/diagnostics/device", b); r.Status != 204 {
		t.Fatalf("status: %s", r)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { e.m.Run(ctx); close(done) }()
	deadline := time.Now().Add(5 * time.Second)
	for e.count(t) != 0 && time.Now().Before(deadline) {
		time.Sleep(20 * time.Millisecond)
	}
	cancel()
	<-done
	if n := e.count(t); n != 0 {
		t.Fatalf("rows = %d, want 0", n)
	}
}
