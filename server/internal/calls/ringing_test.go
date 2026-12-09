package calls

import (
	"strings"
	"testing"

	"github.com/drag0n-flyer/myApp/server/internal/core"
	"github.com/drag0n-flyer/myApp/server/internal/httpx"
	"github.com/drag0n-flyer/myApp/server/internal/testkit"
)

func TestRingingLongCallID(t *testing.T) {
	w := setup(t)
	if _, err := w.call(t, w.bob1, "call.ringing", map[string]any{"callID": strings.Repeat("a", maxIDLen+1)}); code(err) != "bad_request" {
		t.Fatalf("%v", err)
	}
}

func TestRingingOtherCallerDeviceGetsNothing(t *testing.T) {
	w := setup(t)
	other := testkit.Device(t, w.m.d, w.ana.AccountID, "mac")
	w.fr.online[other.DeviceID] = true
	w.invite(t, "c1")
	w.ringing(t, w.bob1, "c1")
	if n := len(w.fr.to(other.DeviceID, "call.ringing")); n != 0 {
		t.Fatalf("got %d", n)
	}
	if n := len(w.fr.to(w.ana.DeviceID, "call.ringing")); n != 1 {
		t.Fatalf("got %d", n)
	}
}

func TestRingingCallerOfflineThenOnline(t *testing.T) {
	w := setup(t)
	w.invite(t, "c1")
	w.fr.online[w.ana.DeviceID] = false
	w.ringing(t, w.bob1, "c1")
	if n := len(w.fr.to(w.ana.DeviceID, "call.ringing")); n != 0 {
		t.Fatalf("got %d", n)
	}
	w.fr.online[w.ana.DeviceID] = true
	w.ringing(t, w.bob1, "c1")
	w.ringing(t, w.bob1, "c1")
	if n := len(w.fr.to(w.ana.DeviceID, "call.ringing")); n != 1 {
		t.Fatalf("got %d", n)
	}
}

func (w *world) ringing(t *testing.T, from core.Principal, id string) {
	t.Helper()
	if _, err := w.call(t, from, "call.ringing", map[string]any{"callID": id}); err != nil {
		t.Fatalf("ringing must always succeed: %v", err)
	}
}

func TestRingingForwardedToCallerOnly(t *testing.T) {
	w := setup(t)
	w.invite(t, "c1")
	w.ringing(t, w.bob1, "c1")
	r := w.fr.to(w.ana.DeviceID, "call.ringing")
	if len(r) != 1 || r[0].Data["callID"] != "c1" || len(r[0].Data) != 1 {
		t.Fatalf("%v", r)
	}
	for _, p := range []core.Principal{w.bob1, w.bob2, w.carol} {
		if n := len(w.fr.to(p.DeviceID, "call.ringing")); n != 0 {
			t.Fatalf("%s got %d", p.DeviceID, n)
		}
	}
	st, _ := w.call(t, w.ana, "call.status", map[string]any{"callID": "c1"})
	if st.(map[string]any)["state"] != "ringing" {
		t.Fatal("state changed")
	}
}

func TestRingingIgnored(t *testing.T) {
	w := setup(t)
	w.ringing(t, w.bob1, "nope") // unknown call
	w.invite(t, "c1")
	w.ringing(t, w.carol, "c1") // not the callee's device
	w.ringing(t, w.ana, "c1")   // the caller itself
	w.invite(t, "c2")
	w.call(t, w.bob1, "call.answer", map[string]any{"callID": "c2", "payload": httpx.Bytes("a")})
	w.ringing(t, w.bob2, "c2") // answered
	w.invite(t, "c3")
	w.call(t, w.bob1, "call.decline", map[string]any{"callID": "c3"})
	w.ringing(t, w.bob1, "c3") // ended
	w.invite(t, "c4")
	w.f.Clock.Advance(ringTimeout)
	w.ringing(t, w.bob1, "c4") // ring time is up
	if n := len(w.fr.to(w.ana.DeviceID, "call.ringing")); n != 0 {
		t.Fatalf("forwarded %d", n)
	}
}

func TestRingingBlockedNotForwarded(t *testing.T) {
	w := setup(t)
	w.f.Blocks.Block(w.bob1.AccountID, w.ana.AccountID)
	w.invite(t, "c1")
	w.ringing(t, w.bob1, "c1")
	if n := len(w.fr.to(w.ana.DeviceID, "call.ringing")); n != 0 {
		t.Fatalf("forwarded %d", n)
	}
}

func TestRingingOncePerDevice(t *testing.T) {
	w := setup(t)
	w.invite(t, "c1")
	w.ringing(t, w.bob1, "c1")
	w.ringing(t, w.bob1, "c1")
	if n := len(w.fr.to(w.ana.DeviceID, "call.ringing")); n != 1 {
		t.Fatalf("got %d", n)
	}
	w.ringing(t, w.bob2, "c1")
	w.ringing(t, w.bob2, "c1")
	if n := len(w.fr.to(w.ana.DeviceID, "call.ringing")); n != 2 {
		t.Fatalf("got %d", n)
	}
	w.invite(t, "c2") // a new call starts clean
	w.ringing(t, w.bob1, "c2")
	if n := len(w.fr.to(w.ana.DeviceID, "call.ringing")); n != 3 {
		t.Fatalf("got %d", n)
	}
}

func TestRingingBadFrame(t *testing.T) {
	w := setup(t)
	if _, err := w.call(t, w.bob1, "call.ringing", map[string]any{}); code(err) != "bad_request" {
		t.Fatalf("%v", err)
	}
}
