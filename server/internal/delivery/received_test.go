package delivery_test

import (
	"context"
	"encoding/json"
	"sync"
	"testing"

	"github.com/drag0n-flyer/myApp/server/internal/core"
	"github.com/drag0n-flyer/myApp/server/internal/delivery"
)

func (w world) received(t *testing.T, p core.Principal, conv string, seqs ...int64) int {
	t.Helper()
	msgs := []map[string]any{}
	for _, s := range seqs {
		msgs = append(msgs, map[string]any{"conversationID": conv, "seq": s})
	}
	return w.c.Do(&p, "POST", "/v1/inbox/received", map[string]any{"messages": msgs}).Status
}

type deliveredRow struct {
	Seq      int64
	Account  string
	Device   string
	ClientID string
}

// deliveredFor lists the "delivered" inbox rows of a device.
func (w world) deliveredFor(t *testing.T, p core.Principal, conv string) []deliveredRow {
	t.Helper()
	rows, err := w.d.DB.Query(context.Background(),
		`select seq, sender_account::text, sender_device::text, payload from inbox
		 where device_id = $1 and kind = 'delivered' and conversation_id = $2 order by cursor`, p.DeviceID, conv)
	if err != nil {
		t.Fatal(err)
	}
	defer rows.Close()
	var out []deliveredRow
	for rows.Next() {
		var r deliveredRow
		var pl []byte
		if err := rows.Scan(&r.Seq, &r.Account, &r.Device, &pl); err != nil {
			t.Fatal(err)
		}
		var j struct {
			ClientMsgID string `json:"clientMsgID"`
		}
		_ = json.Unmarshal(pl, &j)
		r.ClientID = j.ClientMsgID
		out = append(out, r)
	}
	return out
}

func TestReceivedDirectHappyPath(t *testing.T) {
	w := newWorld(t)
	w.setVersion(t, w.ana1, "0.4.4")
	id := w.joined(t)
	seq := w.seqOf(t, w.post(t, w.ana1, id, 1, "hi", "m1", nil))
	if st := w.received(t, w.bob1, id, seq); st != 204 {
		t.Fatalf("status %d", st)
	}
	got := w.deliveredFor(t, w.ana1, id)
	if len(got) != 1 || got[0].Seq != seq || got[0].Account != w.bob1.AccountID || got[0].Device != w.bob1.DeviceID || got[0].ClientID != "m1" {
		t.Fatalf("got %+v", got)
	}
	// The sender's other device gets nothing; neither does the recipient.
	if n := len(w.deliveredFor(t, w.ana2, id)) + len(w.deliveredFor(t, w.bob1, id)) + len(w.deliveredFor(t, w.bob2, id)); n != 0 {
		t.Fatalf("%d stray events", n)
	}
	// The live event is an inbox event without a push.
	evs := w.f.Notify.Events(w.ana1.DeviceID)
	last := evs[len(evs)-1]
	item, ok := last.Data.(delivery.InboxItem)
	if last.Type != "inbox" || last.Push != core.PushNone || !ok || item.Kind != "delivered" {
		t.Fatalf("event = %+v", last)
	}
}

func TestReceivedIdempotentAndOncePerAccount(t *testing.T) {
	w := newWorld(t)
	w.setVersion(t, w.ana1, "0.4.4")
	id := w.joined(t)
	seq := w.seqOf(t, w.post(t, w.ana1, id, 1, "hi", "m1", nil))
	for i := 0; i < 2; i++ {
		if st := w.received(t, w.bob1, id, seq, seq); st != 204 {
			t.Fatalf("status %d", st)
		}
	}
	// A second device of the same recipient account is the same account.
	if st := w.received(t, w.bob2, id, seq); st != 204 {
		t.Fatalf("status %d", st)
	}
	if got := w.deliveredFor(t, w.ana1, id); len(got) != 1 {
		t.Fatalf("got %+v", got)
	}
}

func TestReceivedOnlyForOwnMessages(t *testing.T) {
	w := newWorld(t)
	w.setVersion(t, w.ana1, "0.4.4")
	id := w.joined(t)
	seq := w.seqOf(t, w.post(t, w.ana1, id, 1, "hi", "m1", nil))
	// Same answer for a stranger, a wrong seq, an unknown conversation.
	for _, c := range []struct {
		p    core.Principal
		conv string
		seq  int64
	}{
		{w.carol, id, seq},
		{w.bob1, id, seq + 5},
		{w.bob1, "00000000-0000-4000-8000-000000000000", seq},
	} {
		if st := w.received(t, c.p, c.conv, c.seq); st != 204 {
			t.Fatalf("status %d", st)
		}
	}
	if got := w.deliveredFor(t, w.ana1, id); len(got) != 0 {
		t.Fatalf("got %+v", got)
	}
	// After a probe, the real recipient can still confirm.
	w.received(t, w.bob1, id, seq)
	if got := w.deliveredFor(t, w.ana1, id); len(got) != 1 {
		t.Fatalf("got %+v", got)
	}
}

func TestReceivedBadRequests(t *testing.T) {
	w := newWorld(t)
	id := w.joined(t)
	if st := w.received(t, w.bob1, id); st != 204 {
		t.Fatalf("empty: %d", st)
	}
	seqs := make([]int64, 101)
	for i := range seqs {
		seqs[i] = int64(i + 1)
	}
	if st := w.received(t, w.bob1, id, seqs...); st != 400 {
		t.Fatalf("101 items: %d", st)
	}
	r := w.c.Do(&w.bob1, "POST", "/v1/inbox/received", map[string]any{"messages": []map[string]any{{"conversationID": "x", "seq": 1}}})
	if r.Status != 400 {
		t.Fatalf("bad id: %d", r.Status)
	}
}

func TestReceivedOfflineSenderGetsItLater(t *testing.T) {
	w := newWorld(t)
	w.setVersion(t, w.ana1, "0.4.4")
	id := w.joined(t)
	seq := w.seqOf(t, w.post(t, w.ana1, id, 1, "hi", "m1", nil))
	w.received(t, w.bob1, id, seq)
	// ana1 never connected: the item waits in its inbox, readable over HTTP.
	r := w.c.Do(&w.ana1, "GET", "/v1/inbox", nil)
	var out struct {
		Items []struct {
			Kind, ConversationID, SenderAccountID string
			Seq                                   int64
		}
	}
	r.Decode(t, &out)
	found := false
	for _, it := range out.Items {
		if it.Kind == "delivered" && it.ConversationID == id && it.Seq == seq && it.SenderAccountID == w.bob1.AccountID {
			found = true
		}
	}
	if !found {
		t.Fatalf("inbox = %s", r)
	}
}

func TestReceivedSendersOwnDeviceDoesNotTrigger(t *testing.T) {
	w := newWorld(t)
	w.setVersion(t, w.ana1, "0.4.4")
	id := w.joined(t)
	seq := w.seqOf(t, w.post(t, w.ana1, id, 1, "hi", "m1", nil))
	// ana2 holds a copy of the message but is the sender's own account.
	if len(w.messages(t, w.ana2)) != 1 {
		t.Fatal("ana2 should hold the message")
	}
	if st := w.received(t, w.ana2, id, seq); st != 204 {
		t.Fatalf("status %d", st)
	}
	if got := w.deliveredFor(t, w.ana1, id); len(got) != 0 {
		t.Fatalf("got %+v", got)
	}
	// And it did not use up bob's one event.
	w.received(t, w.bob1, id, seq)
	if got := w.deliveredFor(t, w.ana1, id); len(got) != 1 {
		t.Fatalf("got %+v", got)
	}
}

func TestReceivedGroupOneEventPerAccount(t *testing.T) {
	w := newGroupWorld(t)
	w.setVersion(t, w.ana1, "0.4.4")
	id := w.group(t)
	seq := w.seqOf(t, w.post(t, w.ana1, id, 1, "hi", "g1", nil))
	w.received(t, w.bob1, id, seq)
	w.received(t, w.bob2, id, seq)
	w.received(t, w.carol, id, seq)
	got := w.deliveredFor(t, w.ana1, id)
	if len(got) != 2 {
		t.Fatalf("got %+v", got)
	}
	accts := map[string]bool{got[0].Account: true, got[1].Account: true}
	if !accts[w.bob1.AccountID] || !accts[w.carol.AccountID] {
		t.Fatalf("accounts %v", accts)
	}
	// Other members see nothing about it.
	if len(w.deliveredFor(t, w.carol, id))+len(w.deliveredFor(t, w.bob1, id)) != 0 {
		t.Fatal("stray events")
	}
}

func TestReceivedServerReadable(t *testing.T) {
	w := newWorld(t)
	w.setVersion(t, w.ana1, "0.4.4")
	id := w.joined(t)
	if _, err := w.d.DB.Exec(context.Background(), `update conversations set mode = 'server_readable' where id = $1`, id); err != nil {
		t.Fatal(err)
	}
	esc := "escrow"
	seq := w.seqOf(t, w.post(t, w.ana1, id, 1, "hi", "m1", &esc))
	w.received(t, w.bob1, id, seq)
	if got := w.deliveredFor(t, w.ana1, id); len(got) != 1 {
		t.Fatalf("got %+v", got)
	}
}

func (w world) setVersion(t *testing.T, p core.Principal, v string) {
	t.Helper()
	var arg any
	if v != "" {
		arg = v
	}
	if _, err := w.d.DB.Exec(context.Background(), `update devices set app_platform = 'ios', app_version = $2 where id = $1`, p.DeviceID, arg); err != nil {
		t.Fatal(err)
	}
}

func (w world) receiptRows(t *testing.T) int {
	t.Helper()
	var n int
	if err := w.d.DB.QueryRow(context.Background(), `select count(*) from delivered_receipts`).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func TestReceivedVersionGate(t *testing.T) {
	for _, c := range []struct {
		version string
		want    int
	}{{"0.4.3", 0}, {"0.4.10", 1}, {"0.4.4", 1}, {"1.0", 1}, {"0.3.99", 0}, {"", 0}} {
		w := newWorld(t)
		id := w.joined(t)
		w.setVersion(t, w.ana1, c.version)
		seq := w.seqOf(t, w.post(t, w.ana1, id, 1, "hi", "m1", nil))
		if st := w.received(t, w.bob1, id, seq); st != 204 {
			t.Fatalf("status %d", st)
		}
		if got := w.deliveredFor(t, w.ana1, id); len(got) != c.want {
			t.Fatalf("version %q: got %+v", c.version, got)
		}
		if n := w.receiptRows(t); n != c.want {
			t.Fatalf("version %q: %d receipt rows", c.version, n)
		}
	}
}

func TestReceivedAfterAckIgnored(t *testing.T) {
	w := newWorld(t)
	w.setVersion(t, w.ana1, "0.4.4")
	id := w.joined(t)
	seq := w.seqOf(t, w.post(t, w.ana1, id, 1, "hi", "m1", nil))
	if _, err := w.d.DB.Exec(context.Background(), `delete from inbox where device_id = $1`, w.bob1.DeviceID); err != nil {
		t.Fatal(err)
	}
	if st := w.received(t, w.bob1, id, seq); st != 204 {
		t.Fatalf("status %d", st)
	}
	if got := w.deliveredFor(t, w.ana1, id); len(got) != 0 {
		t.Fatalf("got %+v", got)
	}
}

func TestReceivedConcurrentBatchesOppositeOrder(t *testing.T) {
	w := newWorld(t)
	w.setVersion(t, w.ana1, "0.4.4")
	w.setVersion(t, w.ana2, "0.4.4")
	id := w.joined(t)
	// Messages from two different sender devices, both held by bob1.
	s1 := w.seqOf(t, w.post(t, w.ana1, id, 1, "a", "m1", nil))
	s2 := w.seqOf(t, w.post(t, w.ana2, id, 1, "b", "m2", nil))
	for round := 0; round < 10; round++ {
		var wg sync.WaitGroup
		sts := make([]int, 2)
		for i, order := range [][]int64{{s1, s2}, {s2, s1}} {
			wg.Add(1)
			go func() { defer wg.Done(); sts[i] = w.received(t, w.bob1, id, order...) }()
		}
		wg.Wait()
		if sts[0] != 204 || sts[1] != 204 {
			t.Fatalf("statuses %v", sts)
		}
	}
	if len(w.deliveredFor(t, w.ana1, id)) != 1 || len(w.deliveredFor(t, w.ana2, id)) != 1 {
		t.Fatal("expected one event each")
	}
}
