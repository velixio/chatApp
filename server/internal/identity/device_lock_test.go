package identity_test

import (
	"bytes"
	"context"
	"regexp"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/testkit"
)

// Two sign-ins at the same moment for an account with 9 devices must not both
// get in. The lab command signs in through the same issueSession as the
// public routes.
func TestConcurrentSignInsRespectDeviceLimit(t *testing.T) {
	d, _, cmd := labCmd(t, true)
	ctx := context.Background()
	args := []string{"--username", "ana", "--device", "d", "--platform", "iphone"}
	var out bytes.Buffer
	if err := cmd(ctx, args, &out); err != nil {
		t.Fatal(err)
	}
	account, _, _ := strings.Cut(out.String(), " ")
	for round := 0; round < 20; round++ {
		if _, err := d.DB.Exec(ctx, `delete from devices where account_id = $1`, account); err != nil {
			t.Fatal(err)
		}
		for i := 0; i < 9; i++ {
			testkit.Device(t, d, account, "mac")
		}
		start := make(chan struct{})
		var wg sync.WaitGroup
		for i := 0; i < 2; i++ {
			wg.Add(1)
			go func() {
				defer wg.Done()
				<-start
				_ = cmd(ctx, args, &bytes.Buffer{}) // one may be refused
			}()
		}
		close(start)
		wg.Wait()
		var n int
		if err := d.DB.QueryRow(ctx, `select count(*) from devices where account_id = $1`, account).Scan(&n); err != nil {
			t.Fatal(err)
		}
		if n > 10 {
			t.Fatalf("round %d: account ended with %d devices", round, n)
		}
	}
}

// Issuing a session must lock the account row exclusively: with a shared lock
// two sign-ins can both count 9 devices and both insert. A transaction that
// holds a shared lock on the account therefore blocks a sign-in until it ends.
func TestSignInWaitsForAccountLock(t *testing.T) {
	e := newSignupEnv(t)
	first, _ := e.signUp(t, "ana")
	if r := e.emailStart(t, "ana@example.org"); r.Status != 202 {
		t.Fatal(r)
	}
	code := regexp.MustCompile(`is (\d{6})\.`).FindStringSubmatch(e.f.Mail.Last().Body)[1]

	ctx := context.Background()
	tx, err := e.d.DB.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback(ctx) //nolint:errcheck // no-op after commit
	var one int
	if err := tx.QueryRow(ctx, `select 1 from accounts where id = $1 for share`, first.AccountID).Scan(&one); err != nil {
		t.Fatal(err)
	}
	done := make(chan int, 1)
	go func() {
		_, r := e.emailFinish(t, "ana@example.org", code)
		done <- r.Status
	}()
	select {
	case st := <-done:
		t.Fatalf("sign-in finished (%d) while another transaction held the account row", st)
	case <-time.After(500 * time.Millisecond):
	}
	if err := tx.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	select {
	case st := <-done:
		if st != 200 {
			t.Fatalf("sign-in after release: %d", st)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("sign-in still blocked after the lock was released")
	}
}
