package calls

import (
	"context"
	"fmt"
	"testing"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/core"
	"github.com/drag0n-flyer/myApp/server/internal/httpx"
	"github.com/drag0n-flyer/myApp/server/internal/testkit"
)

type blockPusher struct{ release chan struct{} }

func (p blockPusher) Push(context.Context, string, core.PushKind, []byte) error {
	<-p.release
	return nil
}

func TestInviteRateLimitedPerPair(t *testing.T) {
	w := setup(t)
	for i := 0; i < invitesPerPairPerMinute; i++ {
		if err := w.invite(t, fmt.Sprintf("ok%d", i)); err != nil {
			t.Fatal(err)
		}
	}
	rings := len(w.fr.to(w.bob1.DeviceID, "call.ring"))
	if err := w.invite(t, "flood"); code(err) != "rate_limited" {
		t.Fatalf("want rate_limited, got %v", err)
	}
	if got := len(w.fr.to(w.bob1.DeviceID, "call.ring")); got != rings {
		t.Fatalf("refused invite rang: %d -> %d", rings, got)
	}
	w.m.mu.Lock()
	_, stored := w.m.calls["flood"]
	w.m.mu.Unlock()
	if stored {
		t.Fatal("refused invite was stored")
	}
	// Another callee is still allowed, and the window reopens.
	if _, err := w.call(t, w.ana, "call.invite", map[string]any{"callID": "carol1", "to": w.carol.AccountID, "payload": httpx.Bytes("o")}); err != nil {
		t.Fatal(err)
	}
	w.f.Clock.Advance(time.Minute + time.Second)
	if err := w.invite(t, "again"); err != nil {
		t.Fatal(err)
	}
}

func TestInviteRateLimitedPerDevice(t *testing.T) {
	w := setup(t)
	for i := 0; i < invitesPerDevicePerMinute; i++ {
		p := testkit.Account(t, w.m.d, fmt.Sprintf("victim%d", i))
		if _, err := w.call(t, w.ana, "call.invite", map[string]any{"callID": fmt.Sprintf("c%d", i), "to": p.AccountID, "payload": httpx.Bytes("o")}); err != nil {
			t.Fatalf("invite %d: %v", i, err)
		}
	}
	p := testkit.Account(t, w.m.d, "victimlast")
	_, err := w.call(t, w.ana, "call.invite", map[string]any{"callID": "over", "to": p.AccountID, "payload": httpx.Bytes("o")})
	if code(err) != "rate_limited" {
		t.Fatalf("want rate_limited, got %v", err)
	}
	w.m.mu.Lock()
	_, stored := w.m.calls["over"]
	w.m.mu.Unlock()
	if stored {
		t.Fatal("refused invite was stored")
	}
}

func TestInviteDuplicateNotCharged(t *testing.T) {
	w := setup(t)
	if err := w.invite(t, "same"); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 10; i++ {
		if err := w.invite(t, "same"); code(err) != "bad_request" {
			t.Fatalf("want duplicate bad_request, got %v", err)
		}
	}
	if err := w.invite(t, "next"); err != nil {
		t.Fatal(err)
	}
}

func TestPushRingBounded(t *testing.T) {
	release := make(chan struct{})
	w := setup(t)
	w.m.d.Push = blockPusher{release}
	for i := 0; i < maxRingPushes+10; i++ {
		w.m.pushRing(w.bob1.DeviceID, []byte("x"))
	}
	if got := len(w.m.pushSem); got != maxRingPushes {
		t.Fatalf("in flight %d, want %d", got, maxRingPushes)
	}
	close(release)
	w.m.WaitBackground()
}
