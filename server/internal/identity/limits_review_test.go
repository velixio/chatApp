package identity_test

import (
	"fmt"
	"testing"

	"github.com/drag0n-flyer/myApp/server/internal/testkit"
)

// Retries for one address that is over its own limit must not spend the IP's
// sends: someone else behind the same IP can still get a code.
func TestEmailRefusedRetriesDoNotSpendTheIP(t *testing.T) {
	e := newSignupEnv(t)
	e.signUp(t, "ana")
	e.signUp(t, "bob")
	for i := 0; i < 10; i++ {
		e.emailStart(t, "ana@example.org")
	}
	e.f.Mail.Sent = nil
	if r := e.emailStart(t, "bob@example.org"); r.Status != 202 {
		t.Fatal(r)
	}
	if n := len(e.f.Mail.Sent); n != 1 {
		t.Fatalf("%d mails for bob after ana's retries, want 1", n)
	}
}

func TestIPLimitIsCheckedBeforeEmailLimit(t *testing.T) {
	e := newSignupEnv(t)
	e.signUp(t, "ana") // 1 of 3 sends for ana@, 1 of 10 for this IP
	for i := 0; i < 9; i++ {
		e.emailStart(t, fmt.Sprintf("other%d@example.org", i))
	}
	// This IP is spent. Its refused starts must not use up ana's email budget.
	for i := 0; i < 3; i++ {
		e.emailStart(t, "ana@example.org")
		if r := e.start(t, e.code, "ana2", "ana@example.org"); r.Status != 429 {
			t.Fatalf("signup over IP limit: %s", r)
		}
	}
	e.f.Mail.Sent = nil
	other := testkit.Serve(t, e.d, e.m, testkit.WithVerifier(e.m), testkit.WithRemoteAddr("192.0.2.88:1234"))
	if r := other.Do(nil, "POST", "/v1/signin/email/start", map[string]string{"email": "ana@example.org"}); r.Status != 202 {
		t.Fatalf("start: %s", r)
	}
	e.m.WaitBackground()
	if n := len(e.f.Mail.Sent); n != 1 {
		t.Fatalf("%d mails for ana from another IP, want 1", n)
	}
}
