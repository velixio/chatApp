package delivery

import (
	"context"
	"encoding/json"
	"net/http"
	"sort"
	"strconv"
	"strings"

	"github.com/drag0n-flyer/myApp/server/internal/core"
	"github.com/drag0n-flyer/myApp/server/internal/httpx"
	"github.com/jackc/pgx/v5"
)

const maxReceivedBatch = 100

// minDeliveredVersion is the first app version that understands inbox items of
// kind "delivered". Older apps (up to 0.4.3) treat an unknown kind as an MLS
// message and show an undecryptable bubble, so they never get one.
const minDeliveredVersion = "0.4.4"

// versionAtLeast compares dotted numeric versions ("0.4.10" > "0.4.4").
// A value that does not parse is older than everything.
func versionAtLeast(v, min string) bool {
	a, b := splitVersion(v), splitVersion(min)
	if a == nil || b == nil {
		return false
	}
	for i := 0; i < len(a) || i < len(b); i++ {
		var x, y int
		if i < len(a) {
			x = a[i]
		}
		if i < len(b) {
			y = b[i]
		}
		if x != y {
			return x > y
		}
	}
	return true
}

func splitVersion(v string) []int {
	var out []int
	for _, p := range strings.Split(v, ".") {
		n, err := strconv.Atoi(p)
		if err != nil || n < 0 {
			return nil
		}
		out = append(out, n)
	}
	return out
}

func (m *Module) receivedRoutes(r *httpx.Router) {
	r.Authed("POST /v1/inbox/received", m.postReceived)
}

// postReceived lets a device report that it holds messages. For each message
// that is in this device's own inbox, sent by another account, the server
// stores one "delivered" inbox item for the sending device, once per
// recipient account. Everything else is ignored without a hint, so the call
// cannot be used to probe for messages.
func (m *Module) postReceived(w http.ResponseWriter, r *http.Request) error {
	p := httpx.PrincipalFrom(r.Context())
	var in struct {
		Messages []struct {
			ConversationID string `json:"conversationID"`
			Seq            int64  `json:"seq"`
		} `json:"messages"`
	}
	if err := httpx.Decode(r, &in); err != nil {
		return err
	}
	if len(in.Messages) > maxReceivedBatch {
		return httpx.Err("bad_request", "at most 100 messages per call")
	}
	for i := range in.Messages {
		in.Messages[i].ConversationID = strings.ToLower(in.Messages[i].ConversationID)
		if !uuidRE.MatchString(in.Messages[i].ConversationID) {
			return httpx.Err("bad_request", "conversationID must be a conversation ID")
		}
	}
	receipts := 0
	err := m.inTx(r.Context(), func(ctx context.Context, tx pgx.Tx) error {
		receipts = 0
		// Resolve every entry first, then deliver in sorted sender-device
		// order, so concurrent batches lock device rows in the same order.
		type hit struct {
			conv, dev string
			seq       int64
		}
		var hits []hit
		for _, msg := range in.Messages {
			var senderAcct, senderDev string
			var version *string
			err := tx.QueryRow(ctx,
				`select i.sender_account::text, i.sender_device::text, d.app_version from inbox i
				 join devices d on d.id = i.sender_device
				 where i.device_id = $1 and i.kind = 'message' and i.conversation_id = $2 and i.seq = $3 limit 1`,
				p.DeviceID, msg.ConversationID, msg.Seq).Scan(&senderAcct, &senderDev, &version)
			if err == pgx.ErrNoRows || (err == nil && senderAcct == p.AccountID) {
				continue
			}
			if err != nil {
				return err
			}
			if version == nil || !versionAtLeast(*version, minDeliveredVersion) {
				continue
			}
			hits = append(hits, hit{msg.ConversationID, senderDev, msg.Seq})
		}
		sort.SliceStable(hits, func(i, j int) bool { return hits[i].dev < hits[j].dev })
		for _, h := range hits {
			tag, err := tx.Exec(ctx,
				`insert into delivered_receipts (conversation_id, seq, recipient_account, created_at)
				 values ($1, $2, $3, $4) on conflict do nothing`,
				h.conv, h.seq, p.AccountID, m.d.Now())
			if err != nil {
				return err
			}
			if tag.RowsAffected() == 0 {
				continue
			}
			var clientMsgID string
			err = tx.QueryRow(ctx,
				`select client_msg_id from client_messages where device_id = $1 and conversation_id = $2 and seq = $3`,
				h.dev, h.conv, h.seq).Scan(&clientMsgID)
			if err != nil && err != pgx.ErrNoRows {
				return err
			}
			payload, _ := json.Marshal(struct {
				ClientMsgID string `json:"clientMsgID,omitempty"`
			}{clientMsgID})
			receipts++
			s := h.seq
			// Stored for the sending device only, with no push.
			if err := m.deliverPush(ctx, tx, []string{h.dev}, InboxItem{
				Kind: "delivered", ConversationID: h.conv, Seq: &s,
				SenderAccountID: p.AccountID, SenderDeviceID: p.DeviceID, Payload: payload, SentAt: m.d.Now(),
			}, core.PushNone); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return err
	}
	m.d.Log.Info("delivered receipts", "dev", core.ShortID(p.DeviceID), "reported", len(in.Messages), "receipts_sent", receipts)
	w.WriteHeader(http.StatusNoContent)
	return nil
}
