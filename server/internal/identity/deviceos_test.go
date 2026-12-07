package identity_test

import (
	"context"
	"strings"
	"testing"

	"github.com/drag0n-flyer/myApp/server/internal/identity"
)

func TestParseDeviceOS(t *testing.T) {
	ok := []struct{ in, os, model string }{
		{"iOS 27.1; iPhone15,2", "iOS 27.1", "iPhone15,2"},
		{"macOS 27.0; Mac15,6", "macOS 27.0", "Mac15,6"},
		{"  Android 16 ;  Pixel 9  ", "Android 16", "Pixel 9"},
		{"x; " + strings.Repeat("a", 64), "x", strings.Repeat("a", 64)},
	}
	for _, c := range ok {
		o, m, good := identity.ParseDeviceOS(c.in)
		if !good || o != c.os || m != c.model {
			t.Errorf("%q: %q %q %v", c.in, o, m, good)
		}
	}
	bad := []string{"", "iOS 27.1", "; x", "x;", "x; ", strings.Repeat("a", 65) + "; m", "o; " + strings.Repeat("a", 65),
		"iOS\x00; m", "iOS; m\tx", "iOS é; m", "a; b; c"}
	for _, in := range bad {
		if _, _, good := identity.ParseDeviceOS(in); good {
			t.Errorf("%q accepted", in)
		}
	}
}

func TestRecordsDeviceOSOnAuthedRequest(t *testing.T) {
	e := newSignupEnv(t)
	d, _ := e.signUp(t, "ana")
	get := func() (os, model *string) {
		if err := e.d.DB.QueryRow(context.Background(),
			`select os_version, device_model from devices where id = $1`, d.DeviceID).Scan(&os, &model); err != nil {
			t.Fatal(err)
		}
		return
	}
	if o, _ := get(); o != nil {
		t.Fatal("recorded before any header")
	}
	if r := e.c.DoHeader(d.SessionToken, "GET", "/v1/me", nil, "X-Device-OS", "junk"); r.Status != 200 {
		t.Fatalf("junk: %s", r)
	}
	if o, _ := get(); o != nil {
		t.Fatal("recorded junk")
	}
	if r := e.c.DoHeader(d.SessionToken, "GET", "/v1/me", nil, "X-Device-OS", "iOS 27.1; iPhone15,2"); r.Status != 200 {
		t.Fatalf("valid: %s", r)
	}
	if o, m := get(); o == nil || *o != "iOS 27.1" || *m != "iPhone15,2" {
		t.Fatalf("recorded %v %v", o, m)
	}
	if r := e.c.DoHeader(d.SessionToken, "GET", "/v1/me", nil, "X-Device-OS", "iOS 27.2; iPhone15,2"); r.Status != 200 {
		t.Fatalf("update: %s", r)
	}
	if o, _ := get(); *o != "iOS 27.2" {
		t.Fatalf("not updated: %s", *o)
	}
}
