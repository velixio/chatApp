package delivery

import (
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/ratelimit"
)

// SetFanoutBudgetKiB replaces the fan-out budget with a smaller one.
func (m *Module) SetFanoutBudgetKiB(kib int) {
	m.fanoutBudget = ratelimit.New(kib, time.Hour, m.d.Now)
}
