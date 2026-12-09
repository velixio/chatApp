package delivery_test

import (
	"testing"
)

func (w world) inboxRows(t *testing.T) int {
	t.Helper()
	var n int
	if err := w.d.DB.QueryRow(t.Context(), `select count(*) from inbox`).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func TestFanoutBudgetRefusesMessages(t *testing.T) {
	w := newWorld(t)
	id := w.joined(t) // ana1 sends to bob1, bob2, ana2: 3 devices
	w.dl.SetFanoutBudgetKiB(10)
	big := string(make([]byte, 2048)) // 2 KiB x 3 devices = 6 KiB
	if r := w.post(t, w.ana1, id, 1, big, "a", nil); r.Status != 200 {
		t.Fatalf("first: %s", r)
	}
	before := w.inboxRows(t)
	r := w.post(t, w.ana1, id, 1, big, "b", nil)
	if r.Status != 429 || r.Header.Get("Retry-After") == "" {
		t.Fatalf("over budget: %s", r)
	}
	if got := w.inboxRows(t); got != before {
		t.Fatalf("refused message stored rows: %d -> %d", before, got)
	}
	// A repeat of the accepted message is not charged again.
	if r := w.post(t, w.ana1, id, 1, big, "a", nil); r.Status != 200 {
		t.Fatalf("duplicate: %s", r)
	}
	// The budget is per account: bob is unaffected.
	if r := w.post(t, w.bob1, id, 1, big, "c", nil); r.Status != 200 {
		t.Fatalf("bob: %s", r)
	}
}

func TestFanoutBudgetCoversCommits(t *testing.T) {
	w := newWorld(t)
	id := w.newConvo(t)
	w.dl.SetFanoutBudgetKiB(1)
	// A commit of 2 KiB to the devices already in the conversation does not fit.
	body := map[string]any{"epoch": 0, "commit": b64.EncodeToString(make([]byte, 2048))}
	before := w.inboxRows(t)
	r := w.c.Do(&w.ana1, "POST", "/v1/conversations/"+id+"/commits", body)
	if r.Status != 429 || r.Header.Get("Retry-After") == "" {
		t.Fatalf("big commit: %s", r)
	}
	if w.inboxRows(t) != before {
		t.Fatal("refused commit stored rows")
	}
	// The refusal rolled the epoch back: a small commit at epoch 0 still works.
	if r := w.commit(t, w.ana1, id, 0, []string{w.bob1.DeviceID}, nil, true); r.Status != 200 {
		t.Fatalf("small commit: %s", r)
	}
}

func TestCommitRateLimit(t *testing.T) {
	w := newWorld(t)
	id := w.newConvo(t)
	for i := 1; i <= 600; i++ {
		// A stale epoch is refused with 409 but still counts.
		if r := w.commit(t, w.ana1, id, 99, nil, nil, false); r.Status == 429 {
			t.Fatalf("commit %d limited: %s", i, r)
		}
	}
	r := w.commit(t, w.ana1, id, 99, nil, nil, false)
	if r.Status != 429 || r.Header.Get("Retry-After") == "" {
		t.Fatalf("601st: %s", r)
	}
	// Another device has its own bucket.
	if r := w.commit(t, w.bob1, id, 99, nil, nil, false); r.Status == 429 {
		t.Fatalf("other device limited: %s", r)
	}
}
