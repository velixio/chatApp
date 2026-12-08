package diagnostics_test

import (
	"context"
	"strings"
	"testing"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/testkit"
)

const callPath = "/v1/diagnostics/call"

func (e env) callBody(started time.Time) map[string]any {
	return map[string]any{
		"startedAt": started.UTC().Format(time.RFC3339), "role": "caller", "video": true, "outcome": "connected",
		"endReason": "hangup", "setupMs": 1800, "durationS": 62, "pathLocal": "relay", "pathRemote": "srflx",
		"relayProto": "udp", "pathChanges": 1, "iceDisconnects": 0, "rttMs": 40, "lossPct": 1.5,
		"freezeCount": 2, "freezeMs": 900, "tierChanges": 3, "captureRestarts": 0, "topTier": "p720",
		"lowTier": "p360", "limit": "bandwidth", "network": "wifi", "dataMode": "balanced",
	}
}

func (e env) postCall(b any) *testkit.Response {
	return e.c.DoHeader(testkit.Token(e.dev), "POST", callPath, b, "X-App-Version", "ios/0.5.0 (12)")
}

func (e env) callCount(t *testing.T) int {
	t.Helper()
	var n int
	if err := e.d.DB.QueryRow(context.Background(), `select count(*) from call_records`).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func TestCallValidUpload(t *testing.T) {
	e := newEnv(t)
	b := e.callBody(e.d.Now().Add(-time.Minute))
	b["callID"] = "secret-id"
	b["ip"] = "10.0.0.1"
	if r := e.postCall(b); r.Status != 204 {
		t.Fatalf("status: %s", r)
	}
	var plat, ver, acc, role, path, proto, limit string
	var setup, freeze int
	var loss float64
	if err := e.d.DB.QueryRow(context.Background(),
		`select platform, app_version, account_id::text, role, path_local, relay_proto, send_limit, setup_ms, freeze_count, loss_pct from call_records`).
		Scan(&plat, &ver, &acc, &role, &path, &proto, &limit, &setup, &freeze, &loss); err != nil {
		t.Fatal(err)
	}
	if plat != "iphone" || ver != "0.5.0" || acc != e.dev.AccountID || role != "caller" || path != "relay" ||
		proto != "udp" || limit != "bandwidth" || setup != 1800 || freeze != 2 || loss != 1.5 {
		t.Fatalf("stored %s %s %s %s %s %s %s %d %d %v", plat, ver, acc, role, path, proto, limit, setup, freeze, loss)
	}
	if strings.Contains(e.log.String(), "secret-id") {
		t.Fatal("log has body")
	}
}

func TestCallOptionalFieldsAndMacHeader(t *testing.T) {
	e := newEnv(t)
	b := e.callBody(e.d.Now())
	for _, k := range []string{"setupMs", "pathLocal", "pathRemote", "relayProto", "rttMs", "lossPct", "topTier", "lowTier", "limit"} {
		delete(b, k)
	}
	if r := e.c.DoHeader(testkit.Token(e.dev), "POST", callPath, b, "X-App-Version", "macos/0.5.0"); r.Status != 204 {
		t.Fatalf("status: %s", r)
	}
	var plat string
	var setup *int
	if err := e.d.DB.QueryRow(context.Background(), `select platform, setup_ms from call_records`).Scan(&plat, &setup); err != nil {
		t.Fatal(err)
	}
	if plat != "mac" || setup != nil {
		t.Fatalf("%s %v", plat, setup)
	}
}

func TestCallInvalidRejected(t *testing.T) {
	e := newEnv(t)
	now := e.d.Now()
	cases := map[string]func(b map[string]any){
		"bad role":            func(b map[string]any) { b["role"] = "host" },
		"bad outcome":         func(b map[string]any) { b["outcome"] = "ok" },
		"bad endReason":       func(b map[string]any) { b["endReason"] = "x" },
		"bad path":            func(b map[string]any) { b["pathLocal"] = "turn" },
		"bad proto":           func(b map[string]any) { b["relayProto"] = "quic" },
		"proto without relay": func(b map[string]any) { b["pathLocal"] = "host" },
		"bad tier":            func(b map[string]any) { b["topTier"] = "p480" },
		"bad limit":           func(b map[string]any) { b["limit"] = "battery" },
		"bad network":         func(b map[string]any) { b["network"] = "5g" },
		"bad dataMode":        func(b map[string]any) { b["dataMode"] = "low" },
		"negative setup":      func(b map[string]any) { b["setupMs"] = -1 },
		"huge setup":          func(b map[string]any) { b["setupMs"] = 99999999 },
		"huge rtt":            func(b map[string]any) { b["rttMs"] = 70000 },
		"loss 101":            func(b map[string]any) { b["lossPct"] = 100.5 },
		"loss negative":       func(b map[string]any) { b["lossPct"] = -1 },
		"negative freezes":    func(b map[string]any) { b["freezeCount"] = -1 },
		"float count":         func(b map[string]any) { b["pathChanges"] = 1.5 },
		"wrong type":          func(b map[string]any) { b["video"] = "yes" },
		"missing video":       func(b map[string]any) { delete(b, "video") },
		"missing duration":    func(b map[string]any) { delete(b, "durationS") },
		"missing network":     func(b map[string]any) { delete(b, "network") },
		"missing startedAt":   func(b map[string]any) { delete(b, "startedAt") },
		"bad startedAt":       func(b map[string]any) { b["startedAt"] = "today" },
		"31 days back":        func(b map[string]any) { b["startedAt"] = now.Add(-31 * 24 * time.Hour).Format(time.RFC3339) },
		"11 minutes ahead":    func(b map[string]any) { b["startedAt"] = now.Add(11 * time.Minute).Format(time.RFC3339) },
	}
	for name, mut := range cases {
		b := e.callBody(now)
		mut(b)
		r := e.postCall(b)
		if r.Status != 400 || !strings.Contains(string(r.Body), "bad_request") {
			t.Errorf("%s: %s", name, r)
		}
	}
	// Window edges are accepted.
	for _, at := range []time.Time{now.Add(-29 * 24 * time.Hour), now.Add(9 * time.Minute)} {
		if r := e.postCall(e.callBody(at)); r.Status != 204 {
			t.Errorf("edge %v: %s", at, r)
		}
	}
	if n := e.callCount(t); n != 2 {
		t.Fatalf("rows = %d, want 2", n)
	}
}

func TestCallHeaderAndAuth(t *testing.T) {
	e := newEnv(t)
	b := e.callBody(e.d.Now())
	if r := e.c.Do(&e.dev, "POST", callPath, b); r.Status != 400 {
		t.Fatalf("no header: %s", r)
	}
	if r := e.c.DoHeader(testkit.Token(e.dev), "POST", callPath, b, "X-App-Version", "windows/1.0"); r.Status != 400 {
		t.Fatalf("bad header: %s", r)
	}
	if r := e.c.DoHeader("", "POST", callPath, b, "X-App-Version", "ios/0.5.0"); r.Status != 401 {
		t.Fatalf("no session: %s", r)
	}
}

func TestCallOversizeBody(t *testing.T) {
	e := newEnv(t)
	b := e.callBody(e.d.Now())
	b["pad"] = strings.Repeat("x", 5000)
	if r := e.postCall(b); r.Status != 400 {
		t.Fatalf("status: %s", r)
	}
	if e.callCount(t) != 0 {
		t.Fatal("stored")
	}
}

func TestCallRateLimit60PerHour(t *testing.T) {
	e := newEnv(t)
	b := e.callBody(e.d.Now())
	for i := 0; i < 60; i++ {
		if r := e.postCall(b); r.Status != 204 {
			t.Fatalf("%d: %s", i, r)
		}
	}
	if r := e.postCall(b); r.Status != 429 {
		t.Fatalf("61st: %s", r)
	}
	other := testkit.Account(t, e.d, "bob")
	if r := e.c.DoHeader(testkit.Token(other), "POST", callPath, b, "X-App-Version", "ios/0.5.0"); r.Status != 204 {
		t.Fatalf("other device: %s", r)
	}
}

func TestCallPurge(t *testing.T) {
	e := newEnv(t)
	now := e.d.Now()
	_ = e.postCall(e.callBody(now.Add(-29*24*time.Hour - 23*time.Hour)))
	if _, err := e.d.DB.Exec(context.Background(),
		`update call_records set started_at = $1`, now.Add(-31*24*time.Hour)); err != nil {
		t.Fatal(err)
	}
	if r := e.postCall(e.callBody(now.Add(-24 * time.Hour))); r.Status != 204 {
		t.Fatalf("%s", r)
	}
	if err := e.m.PurgeOnce(context.Background()); err != nil {
		t.Fatal(err)
	}
	if n := e.callCount(t); n != 1 {
		t.Fatalf("rows = %d, want 1", n)
	}
}

func TestCallRecordsDeletedWithDeviceAndAccount(t *testing.T) {
	e := newEnv(t)
	bob := testkit.Account(t, e.d, "bob")
	b := e.callBody(e.d.Now())
	_ = e.postCall(b)
	_ = e.c.DoHeader(testkit.Token(bob), "POST", callPath, b, "X-App-Version", "ios/0.5.0")
	if e.callCount(t) != 2 {
		t.Fatal("setup")
	}
	if _, err := e.d.DB.Exec(context.Background(), `delete from devices where id = $1`, e.dev.DeviceID); err != nil {
		t.Fatal(err)
	}
	if e.callCount(t) != 1 {
		t.Fatalf("after device delete rows = %d", e.callCount(t))
	}
	if _, err := e.d.DB.Exec(context.Background(), `delete from accounts where id = $1`, bob.AccountID); err != nil {
		t.Fatal(err)
	}
	if e.callCount(t) != 0 {
		t.Fatalf("after account delete rows = %d", e.callCount(t))
	}
}
