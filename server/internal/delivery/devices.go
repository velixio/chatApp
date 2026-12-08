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
// accounts that are not in conversation_devices (missing), and the devices
// that should leave the conversation (stale): those in conversation_devices
// that are stale, and tombstones of revoked or deleted devices that are still
// leaves of the MLS tree. Both are never nil. In a direct conversation the
// devices of an account that blocked the caller are in neither list, so the
// blocked side learns nothing about them.
func (m *Module) missingStale(ctx context.Context, tx pgx.Tx, id, kind, caller string) (missing, stale []string, err error) {
	cutoff := m.d.Now().Add(-activeWindow)
	mp, err := queryPairs(ctx, tx,
		`select d.id::text, d.account_id::text from devices d
		 join conversation_accounts ca on ca.account_id = d.account_id and ca.conversation_id = $1
		 where d.last_seen_at > $2
		   and not exists (select 1 from conversation_devices cd where cd.conversation_id = $1 and cd.device_id = d.id)
		 order by d.id`, id, cutoff)
	if err != nil {
		return nil, nil, err
	}
	sp, err := queryPairs(ctx, tx,
		`select device_id, account_id from (
		   select d.id::text as device_id, d.account_id::text as account_id from conversation_devices cd
		   join devices d on d.id = cd.device_id
		   where cd.conversation_id = $1 and d.last_seen_at <= $2
		   union all
		   select device_id::text, account_id::text from conversation_device_tombstones where conversation_id = $1
		 ) s order by device_id`, id, cutoff)
	if err != nil {
		return nil, nil, err
	}
	blocked, err := m.blockersIn(ctx, kind, append(append([]devAcct{}, mp...), sp...), caller)
	if err != nil {
		return nil, nil, err
	}
	missing, stale = []string{}, []string{}
	for _, dv := range mp {
		if !blocked[dv.account] {
			missing = append(missing, dv.device)
		}
	}
	for _, dv := range sp {
		if !blocked[dv.account] {
			stale = append(stale, dv.device)
		}
	}
	return missing, stale, nil
}

// DeviceCreated tells the active devices that share a conversation with the
// account that it has a new device (a "devices.changed" inbox item naming the
// conversations to fix; stored, no push). Only devices of accounts that are
// still members hear it, and in a direct conversation not an account the new
// device's account has blocked. A recipient keeps at most one undelivered
// notice per sending account: the older one is replaced. It never fails the
// caller: a lost notice is repaired when the apps reconcile on start.
func (m *Module) DeviceCreated(ctx context.Context, accountID, deviceID string) {
	err := m.inTx(ctx, func(ctx context.Context, tx pgx.Tx) error {
		rows, err := tx.Query(ctx,
			`select cd.device_id::text, cd.conversation_id::text, c.kind, d.account_id::text
			 from conversation_accounts ca
			 join conversations c on c.id = ca.conversation_id
			 join conversation_devices cd on cd.conversation_id = ca.conversation_id
			 join devices d on d.id = cd.device_id
			 where ca.account_id = $1 and cd.device_id <> $2 and d.last_seen_at > $3
			   and exists (select 1 from conversation_accounts r where r.conversation_id = cd.conversation_id and r.account_id = d.account_id)
			 order by cd.device_id, cd.conversation_id`, accountID, deviceID, m.d.Now().Add(-activeWindow))
		if err != nil {
			return err
		}
		type target struct{ dev, conv, kind, acct string }
		var targets []target
		for rows.Next() {
			var t target
			if err := rows.Scan(&t.dev, &t.conv, &t.kind, &t.acct); err != nil {
				rows.Close()
				return err
			}
			targets = append(targets, t)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		blockedBy := map[string]bool{}
		byDevice := map[string][]string{}
		var order []string
		for _, t := range targets {
			if t.kind == "direct" && t.acct != accountID {
				b, seen := blockedBy[t.acct]
				if !seen {
					if b, err = m.d.Blocks.IsBlocked(ctx, accountID, t.acct); err != nil {
						return err
					}
					blockedBy[t.acct] = b
				}
				if b {
					continue
				}
			}
			if _, ok := byDevice[t.dev]; !ok {
				order = append(order, t.dev)
			}
			byDevice[t.dev] = append(byDevice[t.dev], t.conv)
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
			if _, err := tx.Exec(ctx,
				`delete from inbox where device_id = $1 and kind = 'devices.changed' and sender_account = $2`, dev, accountID); err != nil {
				return err
			}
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
