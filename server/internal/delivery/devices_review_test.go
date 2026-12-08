package delivery_test

import (
	"context"
	"reflect"
	"slices"
	"testing"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/core"
	"github.com/drag0n-flyer/myApp/server/internal/delivery"
)

func (w world) devicesChanged(t *testing.T, p core.Principal) []delivery.InboxItem {
	t.Helper()
	var out []delivery.InboxItem
	for _, ev := range w.f.Notify.Events(p.DeviceID) {
		if it, ok := ev.Data.(delivery.InboxItem); ok && it.Kind == "devices.changed" {
			out = append(out, it)
		}
	}
	return out
}

func (w world) storedChanged(t *testing.T, p core.Principal) int {
	t.Helper()
	var n int
	if err := w.d.DB.QueryRow(context.Background(),
		`select count(*) from inbox where device_id = $1 and kind = 'devices.changed'`, p.DeviceID).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func TestBlockedDirectHidesDevicesFromBlocked(t *testing.T) {
	w := newWorld(t)
	id := w.joined(t)
	w.f.Blocks.Block(w.bob1.AccountID, w.ana1.AccountID) // bob blocked ana
	w.newDevice(t, w.bob1.AccountID)
	w.makeStale(t, w.bob2)
	if v := w.view(t, w.ana1, id); len(v.MissingDevices) != 0 || len(v.StaleDevices) != 0 {
		t.Fatalf("ana sees bob's devices: %+v", v)
	}
	var out struct{ MissingDevices []string }
	w.post(t, w.ana1, id, 1, "x", "c1", nil).Decode(t, &out)
	if len(out.MissingDevices) != 0 {
		t.Fatalf("send reports bob's devices: %v", out.MissingDevices)
	}
	// Bob is not blocked by ana, so he still sees ana's side.
	anaNew := w.newDevice(t, w.ana1.AccountID)
	if v := w.view(t, w.bob1, id); len(v.MissingDevices) != 2 || !slices.Contains(v.MissingDevices, anaNew.DeviceID) {
		t.Fatalf("bob: %+v", v)
	}
}

func TestDevicesChangedSkipsRemovedMemberStaleAndBlocked(t *testing.T) {
	w := newGroupWorld(t)
	id := w.group(t)
	// Carol's account is no longer a member but her device row lingers.
	if _, err := w.d.DB.Exec(context.Background(),
		`delete from conversation_accounts where conversation_id = $1 and account_id = $2`, id, w.carol.AccountID); err != nil {
		t.Fatal(err)
	}
	w.makeStale(t, w.dan)
	nd := w.newDevice(t, w.bob1.AccountID)
	w.dl.DeviceCreated(context.Background(), w.bob1.AccountID, nd.DeviceID)
	if len(w.devicesChanged(t, w.carol)) != 0 || w.storedChanged(t, w.carol) != 0 {
		t.Fatal("removed member's device notified")
	}
	if len(w.devicesChanged(t, w.dan)) != 0 {
		t.Fatal("stale device notified")
	}
	if len(w.devicesChanged(t, w.ana1)) != 1 {
		t.Fatal("ana1 not notified")
	}

	// Direct chat: ana blocked bob, so bob hears nothing about ana's new device.
	d := newWorld(t)
	did := d.joined(t)
	d.f.Blocks.Block(d.ana1.AccountID, d.bob1.AccountID)
	a3 := d.newDevice(t, d.ana1.AccountID)
	d.dl.DeviceCreated(context.Background(), d.ana1.AccountID, a3.DeviceID)
	if len(d.devicesChanged(t, d.bob1)) != 0 || len(d.devicesChanged(t, d.bob2)) != 0 {
		t.Fatal("blocked account notified")
	}
	if got := d.devicesChanged(t, d.ana2); len(got) != 1 || got[0].Conversations[0] != did {
		t.Fatalf("own device: %+v", got)
	}
}

func TestDevicesChangedKeepsOnePerSender(t *testing.T) {
	w := newWorld(t)
	w.joined(t)
	for i := 0; i < 3; i++ {
		nd := w.newDevice(t, w.ana1.AccountID)
		w.dl.DeviceCreated(context.Background(), w.ana1.AccountID, nd.DeviceID)
	}
	if n := w.storedChanged(t, w.bob1); n != 1 {
		t.Fatalf("%d stored devices.changed", n)
	}
	// A different sender account keeps its own.
	nd := w.newDevice(t, w.bob2.AccountID)
	w.dl.DeviceCreated(context.Background(), w.bob2.AccountID, nd.DeviceID)
	if n := w.storedChanged(t, w.bob1); n != 2 {
		t.Fatalf("bob1 stored %d", n)
	}
}

func (w world) deleteDevice(t *testing.T, p core.Principal) {
	t.Helper()
	if _, err := w.d.DB.Exec(context.Background(), `delete from devices where id = $1`, p.DeviceID); err != nil {
		t.Fatal(err)
	}
}

func (w world) tombstones(t *testing.T, conv string) int {
	t.Helper()
	var n int
	if err := w.d.DB.QueryRow(context.Background(),
		`select count(*) from conversation_device_tombstones where conversation_id = $1`, conv).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func TestRevokedDeviceBecomesStaleTombstone(t *testing.T) {
	for _, kind := range []string{"direct", "group"} {
		t.Run(kind, func(t *testing.T) {
			var w world
			var id string
			var gone, remover core.Principal
			if kind == "group" {
				g := newGroupWorld(t)
				w, id, gone, remover = g.world, g.group(t), g.carol, g.ana1
			} else {
				w = newWorld(t)
				id, gone, remover = w.joined(t), w.bob2, w.ana1
			}
			w.deleteDevice(t, gone)
			if w.deviceIn(t, id, gone.DeviceID) {
				t.Fatal("cascade did not remove the row")
			}
			v := w.view(t, remover, id)
			if !reflect.DeepEqual(v.StaleDevices, []string{gone.DeviceID}) {
				t.Fatalf("stale: %+v", v)
			}
			// The commit may remove it, and then it is forgotten.
			if r := w.commit(t, remover, id, 1, nil, []string{gone.DeviceID}, false); r.Status != 200 {
				t.Fatalf("remove tombstone: %s", r)
			}
			if w.tombstones(t, id) != 0 {
				t.Fatal("tombstone kept")
			}
			if v := w.view(t, remover, id); len(v.StaleDevices) != 0 {
				t.Fatalf("after: %+v", v)
			}
			if kind == "group" {
				if r := w.commit(t, remover, id, 2, nil, []string{core.NewID()}, false); r.Status != 403 {
					t.Fatalf("unknown id: %s", r)
				}
			}
		})
	}
}

func TestTombstonesPurgedAfter90Days(t *testing.T) {
	w := newWorld(t)
	id := w.joined(t)
	w.deleteDevice(t, w.bob2)
	if w.tombstones(t, id) != 1 {
		t.Fatal("no tombstone")
	}
	if err := w.dl.PruneOnce(context.Background()); err != nil {
		t.Fatal(err)
	}
	if w.tombstones(t, id) != 1 {
		t.Fatal("fresh tombstone purged")
	}
	if _, err := w.d.DB.Exec(context.Background(), `update conversation_device_tombstones set removed_at = $1`,
		w.f.Clock.Now().Add(-91*24*time.Hour)); err != nil {
		t.Fatal(err)
	}
	if err := w.dl.PruneOnce(context.Background()); err != nil {
		t.Fatal(err)
	}
	if w.tombstones(t, id) != 0 {
		t.Fatal("old tombstone kept")
	}
}
