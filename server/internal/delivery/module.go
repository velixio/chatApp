// Package delivery is lane B: KeyPackages, conversations, commits, messages,
// inbox and escrow.
package delivery

import (
	"context"
	"fmt"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/core"
	"github.com/drag0n-flyer/myApp/server/internal/httpx"
	"github.com/drag0n-flyer/myApp/server/internal/ratelimit"
	"github.com/drag0n-flyer/myApp/server/internal/realtime"
)

// Commit limits. The apps cannot yet recover from a refused (429) commit: they
// keep the pending commit and block later adds and removes in that chat. So
// these are set far above any real burst (a new device makes one add commit per
// chat, with retries) and are a flood guard only.
const (
	commitsPerMinute = 600  // per device
	commitsPerHour   = 3000 // per account
)

// roleChangesPerHour limits role changes per account; each one writes a
// members row to every device in the group.
const roleChangesPerHour = 60

// Module is the delivery module.
type Module struct {
	d                core.Deps
	claimLimit       *ratelimit.Limiter // KeyPackage claims: 100/hour per account
	msgLimit         *ratelimit.Limiter // messages: 600/minute per device
	groupCreateLimit *ratelimit.Limiter // group creates: 20/hour per account
	groupAddLimit    *ratelimit.Limiter // accounts named in add-accounts: 200/hour per account
	commitLimit      *ratelimit.Limiter // commits: commitsPerMinute per device
	commitAcctLimit  *ratelimit.Limiter // commits: commitsPerHour per account
	roleLimit        *ratelimit.Limiter // role changes: roleChangesPerHour per account
	fanoutBudget     *ratelimit.Limiter // stored KiB: fanoutBudgetKiB, refilling over an hour, per account

	frames   realtime.FrameRouter // set by HandleFrames (ephemeral.go)
	ephLimit *ratelimit.Limiter   // conv.ephemeral: 30/minute per device and conversation
	ephTotal *ratelimit.Limiter   // conv.ephemeral: 120/minute per device
}

// New returns the delivery module.
func New(d core.Deps) *Module {
	return &Module{
		d:                d,
		claimLimit:       ratelimit.New(100, time.Hour, d.Now),
		msgLimit:         ratelimit.New(600, time.Minute, d.Now),
		groupCreateLimit: ratelimit.New(20, time.Hour, d.Now),
		groupAddLimit:    ratelimit.New(200, time.Hour, d.Now),
		commitLimit:      ratelimit.New(commitsPerMinute, time.Minute, d.Now),
		commitAcctLimit:  ratelimit.New(commitsPerHour, time.Hour, d.Now),
		roleLimit:        ratelimit.New(roleChangesPerHour, time.Hour, d.Now),
		fanoutBudget:     ratelimit.New(fanoutBudgetKiB, time.Hour, d.Now),
	}
}

// Routes registers the delivery endpoints.
func (m *Module) Routes(r *httpx.Router) {
	m.keyPackageRoutes(r)
	m.conversationRoutes(r)
	m.groupRoutes(r)
	m.messageRoutes(r)
	m.inboxRoutes(r)
	m.receivedRoutes(r)
}

// Run prunes expired rows every hour until ctx is cancelled.
func (m *Module) Run(ctx context.Context) {
	t := time.NewTicker(time.Hour)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			if err := m.PruneOnce(ctx); err != nil && ctx.Err() == nil {
				// The error text is not logged (section 8); the type is enough.
				m.d.Log.Error("delivery prune failed", "errType", errType(err))
			}
		}
	}
}

// errType names the Go type of err for logs. For an errors.Join result it names
// the first joined error, since the join type itself says nothing.
func errType(err error) string {
	for {
		j, ok := err.(interface{ Unwrap() []error })
		if !ok {
			break
		}
		errs := j.Unwrap()
		if len(errs) == 0 {
			break
		}
		err = errs[0]
	}
	return fmt.Sprintf("%T", err)
}
