package delivery

import (
	"context"
	"encoding/json"
	"sort"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/core"
	"github.com/jackc/pgx/v5"
)

// activeWindow is how long a device may go unseen and still count as active.
// A device not seen for longer is stale.
const activeWindow = 30 * 24 * time.Hour

// missingStale returns the active devices of the conversation's member
// accounts that are not in conversation_devices (missing), and the devices in
// conversation_devices that are stale (stale). Both are never nil. A revoked
// or deleted device leaves conversation_devices with its row, so it cannot
// appear in either list.
func (m *Module) missingStale(ctx context.Context, tx pgx.Tx, id string) (missing, stale []string, err error) {
	cutoff := m.d.Now().Add(-activeWindow)
	missing, err = queryStrings(ctx, tx,
		`select d.id::text from devices d
		 join conversation_accounts ca on ca.account_id = d.account_id and ca.conversation_id = $1
		 where d.last_seen_at > $2
		   and not exists (select 1 from conversation_devices cd where cd.conversation_id = $1 and cd.device_id = d.id)
		 order by d.id`, id, cutoff)
	if err != nil {
		return nil, nil, err
	}
	stale, err = queryStrings(ctx, tx,
		`select d.id::text from conversation_devices cd
		 join devices d on d.id = cd.device_id
		 where cd.conversation_id = $1 and d.last_seen_at <= $2
		 order by d.id`, id, cutoff)
	if err != nil {
		return nil, nil, err
	}
	if missing == nil {
		missing = []string{}
	}
	if stale == nil {
		stale = []string{}
	}
	return missing, stale, nil
}

// DeviceCreated tells every device that shares a conversation with the account
// that it has a new device (a "devices.changed" inbox item naming the
// conversations to fix; stored, no push). It never fails the caller: a lost
// notice is repaired when the apps reconcile on start.
func (m *Module) DeviceCreated(ctx context.Context, accountID, deviceID string) {
	err := m.inTx(ctx, func(ctx context.Context, tx pgx.Tx) error {
		rows, err := tx.Query(ctx,
			`select cd.device_id::text, cd.conversation_id::text
			 from conversation_accounts ca
			 join conversation_devices cd on cd.conversation_id = ca.conversation_id
			 where ca.account_id = $1 and cd.device_id <> $2
			 order by cd.device_id, cd.conversation_id`, accountID, deviceID)
		if err != nil {
			return err
		}
		byDevice := map[string][]string{}
		var order []string
		for rows.Next() {
			var dev, conv string
			if err := rows.Scan(&dev, &conv); err != nil {
				rows.Close()
				return err
			}
			if _, ok := byDevice[dev]; !ok {
				order = append(order, dev)
			}
			byDevice[dev] = append(byDevice[dev], conv)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		if len(order) == 0 {
			return nil
		}
		sort.Strings(order)
		// All recipients locked once, sorted, before any insert (the global
		// device lock order).
		if _, err := lockDevices(ctx, tx, order); err != nil {
			return err
		}
		now := m.d.Now()
		for _, dev := range order {
			convs := byDevice[dev]
			item := InboxItem{
				Kind: "devices.changed", ConversationID: convs[0],
				SenderAccountID: accountID, SenderDeviceID: deviceID, SentAt: now,
				AccountID: accountID, Conversations: convs,
			}
			if err := m.deliverPush(ctx, tx, []string{dev}, item, core.PushNone); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		m.d.Log.Warn("devices.changed not delivered", "acct", core.ShortID(accountID), "errType", errType(err))
	}
}

// devicesChangedPayload is the stored form of a devices.changed item.
type devicesChangedPayload struct {
	AccountID     string   `json:"accountID"`
	Conversations []string `json:"conversations"`
}

func marshalDevicesChanged(it InboxItem) []byte {
	b, _ := json.Marshal(devicesChangedPayload{it.AccountID, it.Conversations})
	return b
}
