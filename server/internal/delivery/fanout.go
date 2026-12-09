package delivery

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/core"
	"github.com/jackc/pgx/v5"
)

// InboxItem is one entry of a device's inbox, as sent to the client.
type InboxItem struct {
	Cursor          int64     `json:"cursor"`
	Kind            string    `json:"kind"` // "message", "commit", "welcome", "members", "devices.changed" or "delivered"
	ConversationID  string    `json:"conversationID"`
	Seq             *int64    `json:"seq,omitempty"`
	Epoch           int64     `json:"epoch"`
	SenderAccountID string    `json:"senderAccountID"`
	SenderDeviceID  string    `json:"senderDeviceID"`
	Payload         []byte    `json:"payload"`
	SentAt          time.Time `json:"sentAt"`
	// MembersVersion is set on kind "members" items only; their payload is empty.
	MembersVersion *int64 `json:"membersVersion,omitempty"`
	// AccountID and Conversations are set on kind "devices.changed" items only:
	// the account that got a new device and the conversations to reconcile.
	AccountID     string   `json:"accountID,omitempty"`
	Conversations []string `json:"conversations,omitempty"`
	// ExpiresAt, when set, is when the server drops an undelivered copy. It is
	// not sent to clients: they count the timer from SentAt themselves.
	ExpiresAt *time.Time `json:"-"`
}

// MarshalJSON writes Payload as base64url without padding.
func (i InboxItem) MarshalJSON() ([]byte, error) {
	type plain InboxItem
	return json.Marshal(struct {
		plain
		Payload string `json:"payload"`
	}{plain(i), b64.EncodeToString(i.Payload)})
}

// pending collects the rows deliver inserted in one transaction, so that
// notifyAll can announce them once the transaction has committed.
type pending struct {
	rows []pendingRow
}

type pendingRow struct {
	deviceID string
	item     InboxItem
	push     core.PushKind
}

type pendingKey struct{}

// fanoutBudgetKiB is the fan-out budget of one account, in KiB: 1 GiB. It is a
// token bucket: the whole amount can be spent at once and it refills
// continuously over an hour, so up to about 2 GiB can be stored in the first
// hour. Each message or commit costs its payload size times the number of
// copies stored (recipient devices, plus one escrow copy). This is a flood
// guard against one account filling the disk, not a product limit: a 4 KiB
// message to 200 devices costs 800 KiB, so normal use stays far below.
const fanoutBudgetKiB = 1 << 20

// chargeFanout charges payload bytes times devices to the account's fan-out
// budget (in KiB, rounded up) and refuses with rate_limited when it is spent.
// *charged accumulates what was taken so the caller can refund it if the
// transaction fails.
func (m *Module) chargeFanout(w http.ResponseWriter, account string, charged *int, cost int64) error {
	kib := int((cost + 1023) / 1024)
	if kib <= 0 {
		return nil
	}
	if err := takeTokens(w, m.fanoutBudget, account, kib); err != nil {
		return err
	}
	*charged += kib
	return nil
}

// inTx runs fn in a transaction. Devices are notified of everything fn
// delivered, but only after the transaction has committed; if fn fails,
// nothing is stored and nobody is notified.
func (m *Module) inTx(ctx context.Context, fn func(ctx context.Context, tx pgx.Tx) error) error {
	p := &pending{}
	ctx = context.WithValue(ctx, pendingKey{}, p)
	if err := pgx.BeginFunc(ctx, m.d.DB, func(tx pgx.Tx) error { return fn(ctx, tx) }); err != nil {
		return err
	}
	// The request may end now; the announcements must still go out.
	m.notifyAll(context.WithoutCancel(ctx), p)
	return nil
}

// deliver inserts one inbox row per device, in deviceIDs order, copying item
// (its Cursor is ignored). It queues the announcements for notifyAll. It must
// run inside inTx; otherwise it returns an error and stores nothing.
func (m *Module) deliver(ctx context.Context, tx pgx.Tx, deviceIDs []string, item InboxItem) error {
	return m.deliverPush(ctx, tx, deviceIDs, item, core.PushMessage)
}

// deliverPush is deliver with the kind of push to send to offline devices;
// core.PushNone delivers the row without any notification.
func (m *Module) deliverPush(ctx context.Context, tx pgx.Tx, deviceIDs []string, item InboxItem, push core.PushKind) error {
	p, ok := ctx.Value(pendingKey{}).(*pending)
	if !ok {
		return errors.New("delivery: deliver called outside inTx")
	}
	if len(deviceIDs) == 0 {
		return nil
	}
	locked, err := lockDevices(ctx, tx, deviceIDs)
	if err != nil {
		return err
	}
	alive := make(map[string]bool, len(locked))
	for _, id := range locked {
		alive[id] = true
	}
	for _, dev := range deviceIDs {
		if !alive[dev] {
			continue // deleted meanwhile: nothing to deliver to
		}
		it := item
		payload := it.Payload
		if it.MembersVersion != nil {
			// Stored as JSON; getInbox turns it back into MembersVersion.
			payload = []byte(fmt.Sprintf(`{"membersVersion":%d}`, *it.MembersVersion))
		}
		if it.Kind == "devices.changed" {
			payload = marshalDevicesChanged(it)
		}
		err := tx.QueryRow(ctx,
			`insert into inbox (device_id, kind, conversation_id, seq, epoch, sender_account, sender_device, payload, sent_at, expires_at)
			 values ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10) returning cursor`,
			dev, it.Kind, it.ConversationID, it.Seq, it.Epoch, it.SenderAccountID, it.SenderDeviceID, payload, it.SentAt, it.ExpiresAt,
		).Scan(&it.Cursor)
		if err != nil {
			return err
		}
		p.rows = append(p.rows, pendingRow{dev, it, push})
	}
	return nil
}

// lockDevices locks the device rows in sorted ID order until the transaction
// ends. Inbox cursors come from a sequence at insert time, so without this a
// lower cursor could commit after a higher one for the same device, and a
// client acking the higher one would lose the other row. Holding the lock
// from before the insert to the commit makes cursor order equal commit order
// for each device; the fixed order avoids deadlocks.
//
// It returns the IDs it actually locked: a device deleted meanwhile (account
// deletion, revoke) is not among them, and callers must not insert rows that
// refer to it.
func lockDevices(ctx context.Context, tx pgx.Tx, deviceIDs []string) ([]string, error) {
	return queryStrings(ctx, tx, `select id::text from devices where id = any($1::uuid[]) order by id for update`, deviceIDs)
}

// notifyAll tells each recipient device about its new inbox row.
func (m *Module) notifyAll(ctx context.Context, p *pending) {
	for _, r := range p.rows {
		ev := core.Event{Type: "inbox", Data: r.item, Push: r.push}
		if r.push != core.PushNone {
			ev.PushPayload = r.item.Payload
		}
		m.d.Notify.Notify(ctx, r.deviceID, ev)
	}
}
