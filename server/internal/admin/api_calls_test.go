package admin

import (
	"math"
	"testing"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/core"
	"github.com/drag0n-flyer/myApp/server/internal/testkit"
)

type callsOut struct {
	Calls []struct {
		ID         int64
		StartedAt  time.Time
		DeviceID   string
		Platform   string
		AppVersion string
		Outcome    string
		Video      bool
		PathLocal  *string
	}
	Page    int
	HasMore bool
}

type summaryOut struct {
	Days int
	Rows []struct {
		Platform       string
		AppVersion     string
		Calls          int
		ConnectedPct   float64
		SetupMedianMs  *float64
		SetupP90Ms     *float64
		RelayPct       *float64
		FreezeCallsPct float64
	}
}

func insCall(t *testing.T, d core.Deps, p core.Principal, ago time.Duration, plat, ver, outcome string, video bool, setup any, local, remote any, freezes int) {
	t.Helper()
	mustExec(t, d, `insert into call_records (device_id, account_id, platform, app_version, received_at, started_at, role, video,
		outcome, end_reason, setup_ms, duration_s, path_local, path_remote, path_changes, ice_disconnects, freeze_count, freeze_ms,
		tier_changes, capture_restarts, network, data_mode)
		values ($1,$2,$3,$4,now(),$5,'caller',$6,$7,'hangup',$8,10,$9,$10,0,0,$11,0,0,0,'wifi','balanced')`,
		p.DeviceID, p.AccountID, plat, ver, d.Now().Add(-ago), video, outcome, setup, local, remote, freezes)
}

func callsFixture(t *testing.T) (*Module, core.Deps, core.Principal, core.Principal) {
	m, d, _ := newAccountEnv(t)
	ana := testkit.Account(t, d, "ana")
	bob := testkit.Account(t, d, "bob")
	// iphone 0.5.0: four calls, setup 1000, 2000, 3000, 4000 (one connected without a path);
	// one relay, one direct, one direct, one without a path.
	insCall(t, d, ana, time.Hour, "iphone", "0.5.0", "connected", true, 1000, "relay", "srflx", 2)
	insCall(t, d, ana, 2*time.Hour, "iphone", "0.5.0", "connected", true, 2000, "host", "host", 0)
	insCall(t, d, ana, 3*time.Hour, "iphone", "0.5.0", "connected", false, 3000, "srflx", "relay", 0)
	insCall(t, d, ana, 4*time.Hour, "iphone", "0.5.0", "failed", false, nil, nil, nil, 0)
	// android 0.5.0: one missed call.
	insCall(t, d, bob, 5*time.Hour, "android", "0.5.0", "missed", false, nil, nil, nil, 0)
	// older than the 7-day default, inside 30 days.
	insCall(t, d, bob, 10*24*time.Hour, "iphone", "0.4.0", "connected", true, 500, "host", "host", 1)
	return m, d, ana, bob
}

func TestCallsSummaryNumbers(t *testing.T) {
	m, _, _, _ := callsFixture(t)
	rec := call(t, m, "GET", "/admin/api/calls/summary", nil)
	if rec.Code != 200 {
		t.Fatalf("%d %s", rec.Code, rec.Body.String())
	}
	var o summaryOut
	decodeBody(t, rec, &o)
	if o.Days != 7 || len(o.Rows) != 2 {
		t.Fatalf("%+v", o)
	}
	near := func(a *float64, want float64) bool { return a != nil && math.Abs(*a-want) < 0.01 }
	// android first (sorted by platform)
	a, i := o.Rows[0], o.Rows[1]
	if a.Platform != "android" || a.Calls != 1 || a.ConnectedPct != 0 || a.SetupMedianMs != nil || a.RelayPct != nil {
		t.Fatalf("android %+v", a)
	}
	if i.Platform != "iphone" || i.AppVersion != "0.5.0" || i.Calls != 4 || i.ConnectedPct != 75 ||
		!near(i.SetupMedianMs, 2000) || !near(i.SetupP90Ms, 2800) || !near(i.RelayPct, 2.0/3*100) || i.FreezeCallsPct != 25 {
		t.Fatalf("iphone %+v", i)
	}
	rec = call(t, m, "GET", "/admin/api/calls/summary?days=30", nil)
	var o30 summaryOut
	decodeBody(t, rec, &o30)
	if len(o30.Rows) != 3 {
		t.Fatalf("30 days: %+v", o30)
	}
	for _, q := range []string{"?days=0", "?days=91", "?days=x"} {
		if r := call(t, m, "GET", "/admin/api/calls/summary"+q, nil); r.Code != 400 {
			t.Errorf("%s: %d", q, r.Code)
		}
	}
}

func TestCallsListFiltersAndPaging(t *testing.T) {
	m, _, ana, _ := callsFixture(t)
	get := func(q string) callsOut {
		t.Helper()
		rec := call(t, m, "GET", "/admin/api/calls"+q, nil)
		if rec.Code != 200 {
			t.Fatalf("%s: %d %s", q, rec.Code, rec.Body.String())
		}
		var o callsOut
		decodeBody(t, rec, &o)
		return o
	}
	all := get("")
	if len(all.Calls) != 6 || all.HasMore || all.Calls[0].Outcome != "connected" || all.Calls[0].PathLocal == nil ||
		!all.Calls[0].StartedAt.After(all.Calls[1].StartedAt) {
		t.Fatalf("%+v", all)
	}
	for q, want := range map[string]int{
		"?platform=android":       1,
		"?platform=iphone":        5,
		"?version=0.4.0":          1,
		"?outcome=connected":      4,
		"?outcome=failed":         1,
		"?path=relay":             2,
		"?path=direct":            4,
		"?video=true":             3,
		"?video=false":            3,
		"?device=" + ana.DeviceID: 4,
		"?platform=iphone&outcome=connected&path=direct": 2,
	} {
		if n := len(get(q).Calls); n != want {
			t.Errorf("%s: %d, want %d", q, n, want)
		}
	}
	for _, q := range []string{"?platform=x", "?outcome=x", "?path=x", "?video=x", "?device=nope", "?page=0", "?page=x"} {
		if r := call(t, m, "GET", "/admin/api/calls"+q, nil); r.Code != 400 {
			t.Errorf("%s: %d", q, r.Code)
		}
	}
}

func TestCallsPaging50(t *testing.T) {
	m, d, _ := newAccountEnv(t)
	ana := testkit.Account(t, d, "ana")
	for i := 0; i < 55; i++ {
		insCall(t, d, ana, time.Duration(i+1)*time.Minute, "mac", "0.5.0", "connected", false, 100, nil, nil, 0)
	}
	var p1, p2 callsOut
	decodeBody(t, call(t, m, "GET", "/admin/api/calls?page=1", nil), &p1)
	decodeBody(t, call(t, m, "GET", "/admin/api/calls?page=2", nil), &p2)
	if len(p1.Calls) != 50 || !p1.HasMore || len(p2.Calls) != 5 || p2.HasMore || p2.Page != 2 {
		t.Fatalf("%d %v %d %v", len(p1.Calls), p1.HasMore, len(p2.Calls), p2.HasMore)
	}
	if !p1.Calls[49].StartedAt.After(p2.Calls[0].StartedAt) {
		t.Fatal("order across pages")
	}
}

func TestCallsNeedSession(t *testing.T) {
	m, _ := newTestModule(t)
	for _, p := range []string{"/admin/api/calls", "/admin/api/calls/summary", "/admin/calls.html"} {
		w := serveReq(m.Handler(), req("GET", p, "", nil))
		if p == "/admin/calls.html" {
			if w.Code != 200 {
				t.Errorf("%s: %d", p, w.Code)
			}
			continue
		}
		if w.Code != 401 {
			t.Errorf("%s: %d", p, w.Code)
		}
	}
}
