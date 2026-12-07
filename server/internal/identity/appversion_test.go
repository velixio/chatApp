package identity_test

import (
	"context"
	"strings"
	"testing"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/identity"
)

func TestParseAppVersion(t *testing.T) {
	ok := []struct{ in, plat, ver, build string }{
		{"ios/0.4.3 (57)", "ios", "0.4.3", "57"},
		{"android/0.4.3 (403)", "android", "0.4.3", "403"},
		{"macos/1.2", "macos", "1.2", ""},
	}
	for _, c := range ok {
		p, v, b, good := identity.ParseAppVersion(c.in)
		if !good || p != c.plat || v != c.ver || b != c.build {
			t.Errorf("%q: %q %q %q %v", c.in, p, v, b, good)
		}
	}
	bad := []string{"", "windows/1.0", "ios/1", "ios/0.4.3 (x)", "ios/0.4.3 (57) ", "ios/0.4.3-beta", "ios/12345.1",
		"ios/0.4.3 (12345678901)", "ios/1.2.3.4.5", "ios/" + strings.Repeat("1.", 20) + "1", "<script>"}
	for _, in := range bad {
		if _, _, _, good := identity.ParseAppVersion(in); good {
			t.Errorf("%q accepted", in)
		}
	}
}

type appRow struct {
	plat, ver, build *string
	seen             *time.Time
}

func appOf(t *testing.T, e *signupEnv, dev string) (r appRow) {
	t.Helper()
	err := e.d.DB.QueryRow(context.Background(),
		`select app_platform, app_version, app_build, app_seen_at from devices where id = $1`, dev).
		Scan(&r.plat, &r.ver, &r.build, &r.seen)
	if err != nil {
		t.Fatal(err)
	}
	return r
}

func TestRecordsAppVersionOnAuthedRequest(t *testing.T) {
	e := newSignupEnv(t)
	d, _ := e.signUp(t, "ana")
	if r := appOf(t, e, d.DeviceID); r.plat != nil || r.seen != nil {
		t.Fatalf("recorded before any header: %+v", r)
	}
	// Invalid and absent headers are ignored, never an error.
	if r := e.c.DoHeader(d.SessionToken, "GET", "/v1/me", nil, "X-App-Version", "bogus"); r.Status != 200 {
		t.Fatalf("bad header: %s", r)
	}
	if r := e.c.DoToken(d.SessionToken, "GET", "/v1/me", nil); r.Status != 200 {
		t.Fatalf("no header: %s", r)
	}
	if r := appOf(t, e, d.DeviceID); r.plat != nil {
		t.Fatalf("recorded junk: %+v", r)
	}
	if r := e.c.DoHeader(d.SessionToken, "GET", "/v1/me", nil, "X-App-Version", "ios/0.4.3 (57)"); r.Status != 200 {
		t.Fatalf("valid: %s", r)
	}
	r := appOf(t, e, d.DeviceID)
	if r.plat == nil || *r.plat != "ios" || *r.ver != "0.4.3" || *r.build != "57" || r.seen == nil {
		t.Fatalf("recorded %+v", r)
	}
}

func TestAppVersionNoWriteWhenUnchanged(t *testing.T) {
	e := newSignupEnv(t)
	d, _ := e.signUp(t, "ana")
	h := func(v string) {
		t.Helper()
		if r := e.c.DoHeader(d.SessionToken, "GET", "/v1/me", nil, "X-App-Version", v); r.Status != 200 {
			t.Fatal(r)
		}
	}
	h("android/0.4.3 (403)")
	// Move app_seen_at back so a stray write would be visible.
	if _, err := e.d.DB.Exec(context.Background(), `update devices set app_seen_at = app_seen_at - interval '1 hour' where id = $1`, d.DeviceID); err != nil {
		t.Fatal(err)
	}
	marker := *appOf(t, e, d.DeviceID).seen
	h("android/0.4.3 (403)")
	h("android/0.4.3 (403)")
	if got := *appOf(t, e, d.DeviceID).seen; !got.Equal(marker) {
		t.Fatalf("repeat wrote: %v vs %v", got, marker)
	}
	h("android/0.4.4 (404)")
	r := appOf(t, e, d.DeviceID)
	if *r.ver != "0.4.4" || !r.seen.After(marker) {
		t.Fatalf("change not stored: %+v", r)
	}
}

func TestAppVersionLandsOnCallingDeviceOnly(t *testing.T) {
	e := newSignupEnv(t)
	d1, _ := e.signUp(t, "ana")
	d2 := e.emailSignIn(t, "ana@example.org")
	if r := e.c.DoHeader(d2.SessionToken, "GET", "/v1/me", nil, "X-App-Version", "macos/0.4.2"); r.Status != 200 {
		t.Fatal(r)
	}
	if r := appOf(t, e, d1.DeviceID); r.plat != nil || r.seen != nil {
		t.Fatalf("other device changed: %+v", r)
	}
	if r := appOf(t, e, d2.DeviceID); r.plat == nil || *r.plat != "macos" || r.build != nil {
		t.Fatalf("calling device: %+v", r)
	}
}

func TestAppVersionNotRecordedOnUnauthorized(t *testing.T) {
	e := newSignupEnv(t)
	d, _ := e.signUp(t, "ana")
	if r := e.c.DoHeader("not-a-token", "GET", "/v1/me", nil, "X-App-Version", "ios/0.4.3 (57)"); r.Status != 401 {
		t.Fatal(r)
	}
	if r := appOf(t, e, d.DeviceID); r.plat != nil {
		t.Fatalf("recorded on 401: %+v", r)
	}
}

func TestAppVersionDBErrorKeepsResponse(t *testing.T) {
	e := newSignupEnv(t)
	d, _ := e.signUp(t, "ana")
	if _, err := e.d.DB.Exec(context.Background(), `alter table devices rename column app_build to app_build_x`); err != nil {
		t.Fatal(err)
	}
	if r := e.c.DoHeader(d.SessionToken, "GET", "/v1/me", nil, "X-App-Version", "ios/0.4.3 (57)"); r.Status != 200 {
		t.Fatalf("recorder error leaked: %s", r)
	}
}
