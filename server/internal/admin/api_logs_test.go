package admin

import (
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/testkit"
)

type logsOut struct {
	Logs []struct {
		ID       int64
		DeviceID string
		At       time.Time
		Level    string
		Cat      string
		Msg      string
		Platform string
	}
}

func TestAccountLogsFilters(t *testing.T) {
	m, d, _ := newAccountEnv(t)
	ana := testkit.Account(t, d, "ana")
	pixel := testkit.Device(t, d, ana.AccountID, "android")
	bob := testkit.Account(t, d, "bob")
	t0 := time.Date(2026, 12, 8, 10, 0, 0, 0, time.UTC)
	ins := func(dev, acc string, min int, level, msg string) {
		mustExec(t, d, `insert into device_logs (device_id, account_id, at, level, cat, msg, platform, app_version, received_at)
			values ($1,$2,$3,$4,'cat',$5,'iphone','0.5.0',now())`, dev, acc, t0.Add(time.Duration(min)*time.Minute), level, msg)
	}
	ins(ana.DeviceID, ana.AccountID, 0, "info", "call started")
	ins(ana.DeviceID, ana.AccountID, 1, "error", "Call failed 100%")
	ins(pixel.DeviceID, ana.AccountID, 2, "info", "sync done")
	ins(bob.DeviceID, bob.AccountID, 3, "info", "bob only")
	get := func(q string) logsOut {
		t.Helper()
		rec := call(t, m, "GET", "/admin/api/accounts/"+ana.AccountID+"/logs"+q, nil)
		if rec.Code != 200 {
			t.Fatalf("%s: %d %s", q, rec.Code, rec.Body.String())
		}
		var o logsOut
		decodeBody(t, rec, &o)
		return o
	}
	all := get("")
	if len(all.Logs) != 3 || all.Logs[0].Msg != "sync done" || all.Logs[2].Msg != "call started" {
		t.Fatalf("%+v", all)
	}
	if o := get("?since=" + url.QueryEscape(t0.Add(30*time.Second).Format(time.RFC3339))); len(o.Logs) != 2 {
		t.Fatalf("since %+v", o)
	}
	if o := get("?device=" + pixel.DeviceID); len(o.Logs) != 1 || o.Logs[0].Msg != "sync done" {
		t.Fatalf("device %+v", o)
	}
	if o := get("?q=CALL"); len(o.Logs) != 2 {
		t.Fatalf("q %+v", o)
	}
	if o := get("?q=" + url.QueryEscape("%")); len(o.Logs) != 1 {
		t.Fatalf("bare percent must match literally %+v", o)
	}
	if o := get("?limit=1"); len(o.Logs) != 1 || o.Logs[0].Msg != "sync done" {
		t.Fatalf("limit %+v", o)
	}
	for _, q := range []string{"?since=yesterday", "?device=nope", "?limit=0", "?limit=5001", "?limit=x", "?q=" + strings.Repeat("a", 201)} {
		if rec := call(t, m, "GET", "/admin/api/accounts/"+ana.AccountID+"/logs"+q, nil); rec.Code != 400 {
			t.Errorf("%s: %d", q, rec.Code)
		}
	}
	if rec := call(t, m, "GET", "/admin/api/accounts/nope/logs", nil); rec.Code != 404 {
		t.Errorf("bad id: %d", rec.Code)
	}
}

func TestAccountLogsNeedsSession(t *testing.T) {
	m, _ := newTestModule(t)
	w := serveReq(m.Handler(), req("GET", "/admin/api/accounts/00000000-0000-0000-0000-000000000000/logs", "", nil))
	if w.Code != 401 {
		t.Fatalf("status %d", w.Code)
	}
}
