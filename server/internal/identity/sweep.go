package identity

import (
	"context"
	"fmt"
	"time"
)

// sweepEvery is how often Run clears expired sign-ups and passkey challenges.
const sweepEvery = time.Hour

// Run sweeps expired rows once an hour until ctx is cancelled.
func (m *Module) Run(ctx context.Context) {
	t := time.NewTicker(sweepEvery)
	defer t.Stop()
	for {
		if err := m.SweepOnce(ctx); err != nil && ctx.Err() == nil {
			// Only the error's Go type is logged, never its text.
			m.d.Log.Error("identity sweep failed", "errType", fmt.Sprintf("%T", err))
		}
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

// SweepOnce deletes sign-ups that were never finished and passkey challenges
// that were never used, once they have expired, so the addresses of people who
// gave up do not stay on the server.
func (m *Module) SweepOnce(ctx context.Context) error {
	now := m.d.Now()
	if _, err := m.d.DB.Exec(ctx, `delete from signups where expires_at <= $1`, now); err != nil {
		return err
	}
	_, err := m.d.DB.Exec(ctx, `delete from webauthn_challenges where expires_at <= $1`, now)
	return err
}
