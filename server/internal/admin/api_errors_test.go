package admin

import (
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/testkit"
)

type errGroupsOut struct {
	Groups []struct {
		Key         string
		Kind        string
		Signature   string
		Platform    string
		AppVersions []string
		Count       int
		Devices     int
		Accounts    int
	}
	Versions []string
}

func TestErrorGroupsAndOccurrences(t *testing.T) {
	m, d, _ := newAccountEnv(t)
	ana := testkit.Account(t, d, "ana")
	bob := testkit.Account(t, d, "bob")
	now := m.d.Now()
	ins := func(dev, acc string, ago time.Duration, level, cat, msg, plat, ver string) {
		mustExec(t, d, `insert into device_logs (device_id, account_id, at, level, cat, msg, platform, app_version, received_at)
			values ($1,$2,$3,$4,$5,$6,$7,$8,now())`, dev, acc, now.Add(-ago), level, cat, msg, plat, ver)
	}
	ins(ana.DeviceID, ana.AccountID, time.Hour, "crash", "app.crash", "EXC_BREAKPOINT · resume · App+0x43e7e4\nframe 1\nframe 2", "iphone", "0.5.0")
	ins(bob.DeviceID, bob.AccountID, 2*time.Hour, "crash", "app.crash", "EXC_BREAKPOINT · resume · App+0x99aa11\nother stack", "iphone", "0.5.1")
	ins(ana.DeviceID, ana.AccountID, 3*time.Hour, "error", "app.messenger/call", "call 6f1c2d3e-0000-4000-8000-123456789abc failed", "iphone", "0.5.0")
	ins(bob.DeviceID, bob.AccountID, 4*time.Hour, "error", "app.messenger/call", "call 11111111-2222-4333-8444-555555555555 failed", "iphone", "0.5.0")
	ins(ana.DeviceID, ana.AccountID, 5*time.Hour, "error", "com.apple.network", "system noise", "iphone", "0.5.0")
	ins(ana.DeviceID, ana.AccountID, 6*time.Hour, "info", "app.x", "just info", "iphone", "0.5.0")
	ins(ana.DeviceID, ana.AccountID, 24*10*time.Hour, "crash", "app.crash", "old crash", "iphone", "0.4.0")
	ins(ana.DeviceID, ana.AccountID, time.Hour, "fault", "app.x", "android thing", "android", "0.5.0")

	get := func(q string) errGroupsOut {
		t.Helper()
		rec := call(t, m, "GET", "/admin/api/errors"+q, nil)
		if rec.Code != 200 {
			t.Fatalf("%s: %d %s", q, rec.Code, rec.Body.String())
		}
		var o errGroupsOut
		decodeBody(t, rec, &o)
		return o
	}
	all := get("")
	if len(all.Groups) != 3 {
		t.Fatalf("%+v", all)
	}
	g := all.Groups[0]
	if g.Kind != "crash" || g.Platform != "iphone" || g.Signature != "EXC_BREAKPOINT · resume · App+0x#" ||
		g.Count != 2 || g.Devices != 2 || g.Accounts != 2 || len(g.AppVersions) != 2 {
		t.Fatalf("crash group %+v", g)
	}
	var call3 int
	for _, x := range all.Groups {
		if x.Kind == "error" && x.Signature == "call <id> failed" {
			call3 = x.Count
		}
		if strings.Contains(x.Signature, "noise") || x.Signature == "just info" || x.Signature == "old crash" {
			t.Errorf("must not be listed: %+v", x)
		}
	}
	if call3 != 2 {
		t.Fatalf("uuid normalising: %+v", all)
	}
	if len(all.Versions) != 2 {
		t.Fatalf("versions %v", all.Versions)
	}
	if o := get("?platform=android"); len(o.Groups) != 1 || o.Groups[0].Kind != "fault" {
		t.Fatalf("platform %+v", o)
	}
	if o := get("?version=0.5.1"); len(o.Groups) != 1 || o.Groups[0].Count != 1 {
		t.Fatalf("version %+v", o)
	}
	if o := get("?days=30"); len(o.Groups) != 4 {
		t.Fatalf("days %+v", o)
	}
	for _, q := range []string{"?platform=palm", "?days=0", "?days=91", "?days=x"} {
		if rec := call(t, m, "GET", "/admin/api/errors"+q, nil); rec.Code != 400 {
			t.Errorf("%s: %d", q, rec.Code)
		}
	}

	rec := call(t, m, "GET", "/admin/api/errors/occurrences?key="+url.QueryEscape(g.Key), nil)
	if rec.Code != 200 {
		t.Fatalf("%d %s", rec.Code, rec.Body.String())
	}
	var occ struct {
		Occurrences []struct{ DeviceID, AccountID, AppVersion, Msg, LogsLink string }
	}
	decodeBody(t, rec, &occ)
	if len(occ.Occurrences) != 2 || !strings.Contains(occ.Occurrences[0].Msg, "frame 2") ||
		!strings.HasPrefix(occ.Occurrences[0].LogsLink, "logs.html?id="+ana.AccountID+"&device="+ana.DeviceID+"&since=") {
		t.Fatalf("%+v", occ)
	}
	for _, q := range []string{"", "?key=nope", "?key=info|iphone|x"} {
		if rec := call(t, m, "GET", "/admin/api/errors/occurrences"+q, nil); rec.Code != 400 {
			t.Errorf("%s: %d", q, rec.Code)
		}
	}
}

func TestErrorsCoverAndroidAndOccurrenceDevice(t *testing.T) {
	m, d, _ := newAccountEnv(t)
	ana := testkit.Account(t, d, "ana")
	now := m.d.Now()
	ins := func(level, cat, msg, plat string) {
		mustExec(t, d, `insert into device_logs (device_id, account_id, at, level, cat, msg, platform, app_version, received_at)
			values ($1,$2,$3,$4,$5,$6,$7,'0.5.0',now())`, ana.DeviceID, ana.AccountID, now.Add(-time.Hour), level, cat, msg, plat)
	}
	ins("error", "LiveSession", "android live error", "android")
	ins("error", "AppGraph", "android graph error", "android")
	ins("error", "Yapp.socket", "socket error", "android")
	ins("error", "com.apple.network", "apple noise", "iphone")
	ins("error", "OkHttp", "vendor noise", "android")
	ins("crash", "AndroidRuntime", "android crash", "android")

	rec := call(t, m, "GET", "/admin/api/errors", nil)
	if rec.Code != 200 {
		t.Fatalf("%d %s", rec.Code, rec.Body.String())
	}
	var o errGroupsOut
	decodeBody(t, rec, &o)
	got := map[string]bool{}
	for _, g := range o.Groups {
		got[g.Signature] = true
	}
	for _, want := range []string{"android live error", "android graph error", "socket error", "android crash"} {
		if !got[want] {
			t.Errorf("missing %q: %+v", want, o.Groups)
		}
	}
	for _, no := range []string{"apple noise", "vendor noise"} {
		if got[no] {
			t.Errorf("must not be listed: %q", no)
		}
	}

	occ := func(key string) []map[string]any {
		t.Helper()
		rec := call(t, m, "GET", "/admin/api/errors/occurrences?key="+url.QueryEscape(key), nil)
		if rec.Code != 200 {
			t.Fatalf("%d %s", rec.Code, rec.Body.String())
		}
		var out struct{ Occurrences []map[string]any }
		decodeBody(t, rec, &out)
		return out.Occurrences
	}
	// Missing values render as empty strings, not null.
	mustExec(t, d, `update devices set os_version = null, device_model = null where id = $1`, ana.DeviceID)
	oc := occ("error|android|socket error")
	if len(oc) != 1 || oc[0]["osVersion"] != "" || oc[0]["deviceModel"] != "" {
		t.Fatalf("empty: %+v", oc)
	}
	mustExec(t, d, `update devices set os_version = 'Android 15', device_model = 'Pixel 9' where id = $1`, ana.DeviceID)
	oc = occ("crash|android|android crash")
	if len(oc) != 1 || oc[0]["osVersion"] != "Android 15" || oc[0]["deviceModel"] != "Pixel 9" {
		t.Fatalf("device: %+v", oc)
	}
	if len(occ("error|android|vendor noise")) != 0 || len(occ("error|iphone|apple noise")) != 0 {
		t.Fatal("noise occurrences listed")
	}
}

func TestErrorsNeedSession(t *testing.T) {
	m, _ := newTestModule(t)
	for _, p := range []string{"/admin/api/errors", "/admin/api/errors/occurrences?key=a|b|c"} {
		if w := serveReq(m.Handler(), req("GET", p, "", nil)); w.Code != 401 {
			t.Errorf("%s: %d", p, w.Code)
		}
	}
}
