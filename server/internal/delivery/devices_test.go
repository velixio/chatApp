package delivery_test

import (
	"context"
	"encoding/json"
	"reflect"
	"sort"
	"testing"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/core"
	"github.com/drag0n-flyer/myApp/server/internal/delivery"
	"github.com/drag0n-flyer/myApp/server/internal/testkit"
)

type reconcileView struct {
	MissingDevices []string `json:"missingDevices"`
	StaleDevices   []string `json:"staleDevices"`
}

func (w world) view(t *testing.T, p core.Principal, id string) reconcileView {
	t.Helper()
	r := w.c.Do(&p, "GET", "/v1/conversations/"+id, nil)
	if r.Status != 200 {
		t.Fatalf("get: %s", r)
	}
	var v reconcileView
	r.Decode(t, &v)
	if v.MissingDevices == nil || v.StaleDevices == nil {
		t.Fatalf("lists must be [] not null: %s", r.Body)
	}
	return v
}

func (w world) makeStale(t *testing.T, p core.Principal) {
	t.Helper()
	_, err := w.d.DB.Exec(context.Background(), `update devices set last_seen_at = $2 where id = $1`,
		p.DeviceID, w.f.Clock.Now().Add(-31*24*time.Hour))
	if err != nil {
		t.Fatal(err)
	}
}

func (w world) newDevice(t *testing.T, acct string) core.Principal {
	t.Helper()
	return testkit.Device(t, w.d, acct, "iphone")
}

func TestMissingAndStaleDirect(t *testing.T) {
	w := newWorld(t)
	id := w.joined(t) // ana1 ana2 bob1 bob2 in
	v := w.view(t, w.ana1, id)
	if len(v.MissingDevices) != 0 || len(v.StaleDevices) != 0 {
		t.Fatalf("nothing to do: %+v", v)
	}
	bob3 := w.newDevice(t, w.bob1.AccountID)
	if v := w.view(t, w.ana1, id); !reflect.DeepEqual(v.MissingDevices, []string{bob3.DeviceID}) {
		t.Fatalf("missing: %+v", v)
	}
	// A device not seen for 30 days is stale, and is not missing either.
	w.makeStale(t, w.bob2)
	staleNew := w.newDevice(t, w.ana1.AccountID)
	w.makeStale(t, staleNew)
	v = w.view(t, w.ana1, id)
	if !reflect.DeepEqual(v.StaleDevices, []string{w.bob2.DeviceID}) || !reflect.DeepEqual(v.MissingDevices, []string{bob3.DeviceID}) {
		t.Fatalf("stale/missing: %+v", v)
	}
}

func TestMissingAndStaleGroup(t *testing.T) {
	w := newGroupWorld(t)
	id := w.group(t)
	v := w.view(t, w.ana1, id)
	if len(v.MissingDevices) != 0 || len(v.StaleDevices) != 0 {
		t.Fatalf("nothing to do: %+v", v)
	}
	carol2 := w.newDevice(t, w.carol.AccountID)
	w.makeStale(t, w.dan)
	v = w.view(t, w.bob1, id)
	if !reflect.DeepEqual(v.MissingDevices, []string{carol2.DeviceID}) || !reflect.DeepEqual(v.StaleDevices, []string{w.dan.DeviceID}) {
		t.Fatalf("%+v", v)
	}
	// A device of a non-member account is never missing.
	w.newDevice(t, w.eve.AccountID)
	if v := w.view(t, w.bob1, id); len(v.MissingDevices) != 1 {
		t.Fatalf("%+v", v)
	}
}

func TestSendReportsMissingDevices(t *testing.T) {
	w := newWorld(t)
	id := w.joined(t)
	r := w.post(t, w.ana1, id, 1, "hi", "c1", nil)
	var out struct {
		Seq            int64
		MissingDevices []string
	}
	r.Decode(t, &out)
	if r.Status != 200 || out.MissingDevices == nil || len(out.MissingDevices) != 0 {
		t.Fatalf("clean send: %s", r)
	}
	bob3 := w.newDevice(t, w.bob1.AccountID)
	r = w.post(t, w.ana1, id, 1, "hi2", "c2", nil)
	r.Decode(t, &out)
	if r.Status != 200 || out.Seq != 2 || !reflect.DeepEqual(out.MissingDevices, []string{bob3.DeviceID}) {
		t.Fatalf("send with a missing device: %s", r)
	}
	// Delivery was not blocked.
	if n := len(w.messages(t, w.bob1)); n != 2 {
		t.Fatalf("bob1 got %d messages", n)
	}
	// A repeated clientMsgID still reports.
	r = w.post(t, w.ana1, id, 1, "hi2", "c2", nil)
	r.Decode(t, &out)
	if !reflect.DeepEqual(out.MissingDevices, []string{bob3.DeviceID}) {
		t.Fatalf("duplicate send: %s", r)
	}
}

type changedItem struct {
	Kind          string   `json:"kind"`
	AccountID     string   `json:"accountID"`
	Conversations []string `json:"conversations"`
	SenderDevice  string   `json:"senderDeviceID"`
}

func TestDeviceCreatedFansOutDevicesChanged(t *testing.T) {
	w := newWorld(t)
	c1 := w.joined(t) // ana1 ana2 bob1 bob2
	// A second conversation ana <-> carol.
	var cv convo
	w.create(t, w.ana1, w.carol.AccountID).Decode(t, &cv)
	if r := w.commit(t, w.ana1, cv.ConversationID, 0, []string{w.carol.DeviceID}, nil, true); r.Status != 200 {
		t.Fatal(r)
	}
	ana3 := w.newDevice(t, w.ana1.AccountID)
	w.dl.DeviceCreated(context.Background(), w.ana1.AccountID, ana3.DeviceID)

	want := func(p core.Principal, convs ...string) {
		t.Helper()
		sort.Strings(convs)
		var got []changedItem
		for _, ev := range w.f.Notify.Events(p.DeviceID) {
			if it, ok := ev.Data.(delivery.InboxItem); ok && it.Kind == "devices.changed" {
				got = append(got, changedItem{it.Kind, it.AccountID, it.Conversations, it.SenderDeviceID})
			}
		}
		if len(got) != 1 || got[0].AccountID != w.ana1.AccountID || got[0].SenderDevice != ana3.DeviceID || !reflect.DeepEqual(got[0].Conversations, convs) {
			t.Fatalf("device %s: %+v want %v", p.DeviceID[:8], got, convs)
		}
	}
	want(w.bob1, c1)
	want(w.bob2, c1)
	want(w.ana2, c1)
	want(w.carol, cv.ConversationID)
	want(w.ana1, c1, cv.ConversationID)
	// No events for the new device, and no push.
	if n := len(w.f.Notify.Events(ana3.DeviceID)); n != 0 {
		t.Fatalf("new device got %d events", n)
	}
	for _, ev := range w.f.Notify.Events(w.bob1.DeviceID) {
		if ev.Type == "inbox" && ev.Push != core.PushNone {
			if it, ok := ev.Data.(delivery.InboxItem); ok && it.Kind == "devices.changed" {
				t.Fatalf("devices.changed must not push: %v", ev.Push)
			}
		}
	}
	// Stored in the inbox and returned by GET /v1/inbox with the new fields.
	r := w.c.Do(&w.bob1, "GET", "/v1/inbox", nil)
	var in struct{ Items []json.RawMessage }
	r.Decode(t, &in)
	var found changedItem
	for _, raw := range in.Items {
		var it changedItem
		json.Unmarshal(raw, &it)
		if it.Kind == "devices.changed" {
			found = it
		}
	}
	if found.AccountID != w.ana1.AccountID || !reflect.DeepEqual(found.Conversations, []string{c1}) {
		t.Fatalf("inbox: %s", r)
	}
	// An account with no shared conversation changes nothing.
	n := len(w.f.Notify.Events(w.bob1.DeviceID))
	w.dl.DeviceCreated(context.Background(), w.carol.AccountID, w.newDevice(t, w.carol.AccountID).DeviceID)
	if len(w.f.Notify.Events(w.bob1.DeviceID)) != n {
		t.Fatal("bob1 notified about carol")
	}
}

func TestGroupRemovesStaleMemberDevice(t *testing.T) {
	w := newGroupWorld(t)
	id := w.group(t)
	// Fresh device of a member account: may not be removed by someone else.
	if r := w.commit(t, w.ana1, id, 1, nil, []string{w.carol.DeviceID}, false); r.Status != 403 {
		t.Fatalf("active member device: %s", r)
	}
	w.makeStale(t, w.carol)
	if r := w.commit(t, w.ana1, id, 1, nil, []string{w.carol.DeviceID}, false); r.Status != 200 {
		t.Fatalf("stale member device: %s", r)
	}
	if w.deviceIn(t, id, w.carol.DeviceID) {
		t.Fatal("still in conversation")
	}
	// A stale device that is not in the conversation is unknown to it.
	w.makeStale(t, w.eve)
	if r := w.commit(t, w.ana1, id, 2, nil, []string{w.eve.DeviceID}, false); r.Status != 403 {
		t.Fatalf("non-conversation device: %s", r)
	}
}
