package identity_test

import (
	"context"
	"testing"
	"time"
)

func TestSweepDeletesExpiredSignups(t *testing.T) {
	e := newSignupEnv(t)
	id, _ := e.startOK(t, "ana", "ana@example.org")
	count := func() int {
		var n int
		if err := e.d.DB.QueryRow(context.Background(), `select count(*) from signups where id = $1`, id).Scan(&n); err != nil {
			t.Fatal(err)
		}
		return n
	}
	if err := e.m.SweepOnce(context.Background()); err != nil || count() != 1 {
		t.Fatalf("live sign-up swept early: err %v, count %d", err, count())
	}
	e.f.Clock.Advance(24 * time.Hour)
	if err := e.m.SweepOnce(context.Background()); err != nil || count() != 0 {
		t.Fatalf("expired sign-up kept: err %v, count %d", err, count())
	}
}
