package delivery

import (
	"net/http/httptest"
	"testing"

	"github.com/drag0n-flyer/myApp/server/internal/testkit"
)

// Normal use stays far below the budget: a 4 KiB message to 200 devices costs
// 800 KiB, so a 1 GiB hour allows more than a thousand of them.
func TestFanoutBudgetNormalUse(t *testing.T) {
	d, _ := testkit.NewDeps(t)
	m := New(d)
	charged := 0
	for i := 0; i < 1000; i++ {
		if err := m.chargeFanout(httptest.NewRecorder(), "acct", &charged, 4096*200); err != nil {
			t.Fatalf("message %d refused: %v", i, err)
		}
	}
	if charged != 1000*800 {
		t.Fatalf("charged %d KiB, want %d", charged, 1000*800)
	}
}

func TestFanoutBudgetRefusesAndRefunds(t *testing.T) {
	d, _ := testkit.NewDeps(t)
	m := New(d)
	charged := 0
	// One send that could never fit, then one just under the whole budget.
	if err := m.chargeFanout(httptest.NewRecorder(), "acct", &charged, 2<<30); err == nil {
		t.Fatal("2 GiB accepted")
	}
	if err := m.chargeFanout(httptest.NewRecorder(), "acct", &charged, 1<<30-1); err != nil {
		t.Fatalf("just under 1 GiB refused: %v", err)
	}
	rec := httptest.NewRecorder()
	if err := m.chargeFanout(rec, "acct", &charged, 1<<10+1); err == nil || rec.Header().Get("Retry-After") == "" {
		t.Fatalf("over budget not refused with Retry-After: %v", err)
	}
	m.fanoutBudget.Refund("acct", charged)
	charged = 0
	if err := m.chargeFanout(httptest.NewRecorder(), "acct", &charged, 1<<30); err != nil {
		t.Fatalf("refund did not restore the budget: %v", err)
	}
}
