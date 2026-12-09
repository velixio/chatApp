package delivery_test

import (
	"fmt"
	"testing"

	"github.com/drag0n-flyer/myApp/server/internal/testkit"
)

// A message nobody receives still writes rows, so it is charged one copy.
func TestFanoutBudgetChargesZeroRecipientSends(t *testing.T) {
	w := newWorld(t)
	var c convo
	w.createGroup(t, w.ana1, w.bob1.AccountID).Decode(t, &c)
	if r := w.removeAcct(t, w.ana1, c.ConversationID, w.bob1.AccountID); r.Status != 200 {
		t.Fatalf("remove: %s", r)
	}
	w.dl.SetFanoutBudgetKiB(4)
	one := string(make([]byte, 1024))
	for i := 0; i < 4; i++ {
		if r := w.post(t, w.ana1, c.ConversationID, 0, one, fmt.Sprint("m", i), nil); r.Status != 200 {
			t.Fatalf("send %d: %s", i, r)
		}
	}
	if r := w.post(t, w.ana1, c.ConversationID, 0, one, "m5", nil); r.Status != 429 {
		t.Fatalf("5th zero-recipient send: %s", r)
	}
}

// Commits are limited far above any real burst, because the apps cannot yet
// recover from a refused one.
func TestCommitBurstAcrossChatsAccepted(t *testing.T) {
	w := newWorld(t)
	for i := 0; i < 200; i++ {
		peer := testkit.Account(t, w.d, fmt.Sprint("peer", i))
		var c convo
		w.create(t, w.ana1, peer.AccountID).Decode(t, &c)
		if r := w.commit(t, w.ana1, c.ConversationID, 0, []string{peer.DeviceID}, nil, true); r.Status != 200 {
			t.Fatalf("commit %d: %s", i, r)
		}
	}
}

func TestRoleChangeLimit(t *testing.T) {
	w := newGroupWorld(t)
	id := w.group(t) // bob is an admin; that promotion was change 1
	for i := 0; i < 59; i++ {
		role := "member"
		if i%2 == 1 {
			role = "admin"
		}
		if r := w.setRole(t, w.ana1, id, w.bob1.AccountID, role); r.Status != 200 {
			t.Fatalf("change %d: %s", i, r)
		}
	}
	// Bob is a member again; the 61st real change is refused.
	if r := w.setRole(t, w.ana1, id, w.bob1.AccountID, "admin"); r.Status != 429 || r.Header.Get("Retry-After") == "" {
		t.Fatalf("over the limit: %s", r)
	}
}
