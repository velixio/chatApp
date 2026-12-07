package delivery

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"

	"github.com/drag0n-flyer/myApp/server/internal/core"
	"github.com/drag0n-flyer/myApp/server/internal/httpx"
	"github.com/jackc/pgx/v5"
)

const maxReceivedBatch = 100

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
	err := m.inTx(r.Context(), func(ctx context.Context, tx pgx.Tx) error {
		for _, msg := range in.Messages {
			var senderAcct, senderDev string
			err := tx.QueryRow(ctx,
				`select sender_account::text, sender_device::text from inbox
				 where device_id = $1 and kind = 'message' and conversation_id = $2 and seq = $3 limit 1`,
				p.DeviceID, msg.ConversationID, msg.Seq).Scan(&senderAcct, &senderDev)
			if err == pgx.ErrNoRows || (err == nil && senderAcct == p.AccountID) {
				continue
			}
			if err != nil {
				return err
			}
			tag, err := tx.Exec(ctx,
				`insert into delivered_receipts (conversation_id, seq, recipient_account, created_at)
				 values ($1, $2, $3, $4) on conflict do nothing`,
				msg.ConversationID, msg.Seq, p.AccountID, m.d.Now())
			if err != nil {
				return err
			}
			if tag.RowsAffected() == 0 {
				continue
			}
			var clientMsgID string
			err = tx.QueryRow(ctx,
				`select client_msg_id from client_messages where device_id = $1 and conversation_id = $2 and seq = $3`,
				senderDev, msg.ConversationID, msg.Seq).Scan(&clientMsgID)
			if err != nil && err != pgx.ErrNoRows {
				return err
			}
			payload, _ := json.Marshal(struct {
				ClientMsgID string `json:"clientMsgID,omitempty"`
			}{clientMsgID})
			s := msg.Seq
			// Stored for the sending device only, with no push.
			if err := m.deliverPush(ctx, tx, []string{senderDev}, InboxItem{
				Kind: "delivered", ConversationID: msg.ConversationID, Seq: &s,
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
	w.WriteHeader(http.StatusNoContent)
	return nil
}
