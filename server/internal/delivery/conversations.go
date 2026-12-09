package delivery

import (
	"context"
	"errors"
	"net/http"
	"regexp"
	"strings"

	"github.com/drag0n-flyer/myApp/server/internal/core"
	"github.com/drag0n-flyer/myApp/server/internal/httpx"
	"github.com/jackc/pgx/v5"
)

var uuidRE = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)

// maxGroupMembers is the most accounts a group may hold, the owner included.
const maxGroupMembers = 100

func (m *Module) conversationRoutes(r *httpx.Router) {
	r.Authed("POST /v1/conversations", m.createConversation)
	r.Authed("GET /v1/conversations/{id}", m.getConversation)
	r.Authed("POST /v1/conversations/{id}/commits", httpx.Limited(m.commitLimit, func(req *http.Request) string {
		return httpx.PrincipalFrom(req.Context()).DeviceID
	}, m.postCommit))
}

type conversationResponse struct {
	ConversationID string `json:"conversationID"`
	Mode           string `json:"mode"`
	Epoch          int64  `json:"epoch"`
	Kind           string `json:"kind"`
}

type memberJSON struct {
	Account string `json:"account"`
	Role    string `json:"role"`
}

func (m *Module) createConversation(w http.ResponseWriter, r *http.Request) error {
	p := httpx.PrincipalFrom(r.Context())
	var in struct {
		Kind     string   `json:"kind"`
		Members  []string `json:"members"`
		Accounts []string `json:"accounts"`
	}
	if err := httpx.Decode(r, &in); err != nil {
		return err
	}
	ctx := r.Context()
	var kind string
	var others []string
	switch in.Kind {
	case "", "direct":
		kind = "direct"
		if len(in.Members) != 1 {
			return httpx.Err("bad_request", "members must hold exactly one other account")
		}
		other := strings.ToLower(in.Members[0])
		if other == strings.ToLower(p.AccountID) {
			return httpx.Err("bad_request", "members must hold exactly one other account")
		}
		if !uuidRE.MatchString(other) {
			return httpx.Err("not_found", "no such account")
		}
		others = []string{other}
	case "group":
		kind = "group"
		var err error
		if others, err = parseAccountList(in.Accounts, p.AccountID); err != nil {
			return err
		}
		if len(others) < 1 || len(others) > maxGroupMembers-1 {
			return httpx.Err("bad_request", "accounts must hold 1 to 99 other accounts")
		}
		if err := takeTokens(w, m.groupCreateLimit, p.AccountID, 1); err != nil {
			return err
		}
	default:
		return httpx.Err("bad_request", "kind must be direct or group")
	}
	// A token spent on a request that then fails is given back.
	charged := kind == "group"
	done := false
	defer func() {
		if charged && !done {
			m.groupCreateLimit.Refund(p.AccountID, 1)
		}
	}()

	id := core.NewID()
	mode := m.d.Policy.Encryption.NewConversations
	err := pgx.BeginFunc(ctx, m.d.DB, func(tx pgx.Tx) error {
		// Pin every account named (and the creator) before anything refers to
		// it: a concurrent account deletion either finishes first, and this
		// answers not_found, or waits for this transaction and then removes
		// the new member as a proper leave. Never a foreign-key error.
		pinned, err := lockAccounts(ctx, tx, append(append([]string{}, others...), strings.ToLower(p.AccountID)))
		if err != nil {
			return err
		}
		if pinned != len(others)+1 {
			return httpx.Err("not_found", "no such account")
		}
		if kind == "group" {
			// An account that blocked the caller is left out without a word.
			if others, err = m.dropBlockers(ctx, others, p.AccountID); err != nil {
				return err
			}
		}
		if _, err := tx.Exec(ctx, `insert into conversations (id, mode, kind, created_at) values ($1, $2, $3, $4)`, id, mode, kind, m.d.Now()); err != nil {
			return err
		}
		creatorRole := "member"
		if kind == "group" {
			creatorRole = "owner"
		}
		if _, err := tx.Exec(ctx, `insert into conversation_accounts (conversation_id, account_id, role) values ($1, $2, $3)`, id, p.AccountID, creatorRole); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `insert into conversation_accounts (conversation_id, account_id) select $1, unnest($2::uuid[])`, id, others); err != nil {
			return err
		}
		_, err = tx.Exec(ctx, `insert into conversation_devices (conversation_id, device_id) values ($1, $2)`, id, p.DeviceID)
		return err
	})
	if err != nil {
		return err
	}
	done = true
	httpx.JSON(w, http.StatusOK, conversationResponse{id, mode, 0, kind})
	return nil
}

func (m *Module) getConversation(w http.ResponseWriter, r *http.Request) error {
	p := httpx.PrincipalFrom(r.Context())
	id := strings.ToLower(r.PathValue("id"))
	notFound := httpx.Err("not_found", "no such conversation")
	if !uuidRE.MatchString(id) {
		return notFound
	}
	ctx := r.Context()
	var out struct {
		conversationResponse
		Members        []memberJSON `json:"members"`
		MembersVersion int64        `json:"membersVersion"`
		MissingDevices []string     `json:"missingDevices"`
		StaleDevices   []string     `json:"staleDevices"`
	}
	// One snapshot, so the member list and its version always agree.
	tx, err := m.d.DB.BeginTx(ctx, pgx.TxOptions{IsoLevel: pgx.RepeatableRead, AccessMode: pgx.ReadOnly})
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)
	// A direct conversation is readable by its member devices; a group by any
	// device of a member account (a removed account's devices are gone from
	// both sets in the same transaction that removes it).
	err = tx.QueryRow(ctx,
		`select c.id::text, c.mode, c.epoch, c.kind, c.members_version from conversations c
		 where c.id = $1 and (
		   (c.kind = 'direct' and exists (select 1 from conversation_devices cd where cd.conversation_id = c.id and cd.device_id = $2))
		   or (c.kind = 'group' and exists (select 1 from conversation_accounts ca where ca.conversation_id = c.id and ca.account_id = $3)))`,
		id, p.DeviceID, p.AccountID).Scan(&out.ConversationID, &out.Mode, &out.Epoch, &out.Kind, &out.MembersVersion)
	if errors.Is(err, pgx.ErrNoRows) {
		return notFound
	}
	if err != nil {
		return err
	}
	rows, err := tx.Query(ctx, `select account_id::text, role from conversation_accounts where conversation_id = $1 order by account_id`, id)
	if err != nil {
		return err
	}
	defer rows.Close()
	out.Members = []memberJSON{}
	for rows.Next() {
		var mm memberJSON
		if err := rows.Scan(&mm.Account, &mm.Role); err != nil {
			return err
		}
		out.Members = append(out.Members, mm)
	}
	if err := rows.Err(); err != nil {
		return err
	}
	rows.Close()
	if out.MissingDevices, out.StaleDevices, err = m.missingStale(ctx, tx, id, out.Kind, p.AccountID); err != nil {
		return err
	}
	httpx.JSON(w, http.StatusOK, out)
	return nil
}

func (m *Module) postCommit(w http.ResponseWriter, r *http.Request) error {
	p := httpx.PrincipalFrom(r.Context())
	id := strings.ToLower(r.PathValue("id"))
	var in struct {
		Epoch         *int64   `json:"epoch"`
		Commit        string   `json:"commit"`
		Welcome       *string  `json:"welcome"`
		AddDevices    []string `json:"addDevices"`
		RemoveDevices []string `json:"removeDevices"`
	}
	if err := httpx.Decode(r, &in); err != nil {
		return err
	}
	notFound := httpx.Err("not_found", "no such conversation")
	if !uuidRE.MatchString(id) {
		return notFound
	}
	commit, err := b64.DecodeString(in.Commit)
	if err != nil || len(commit) == 0 || in.Epoch == nil || *in.Epoch < 0 {
		return httpx.Err("bad_request", "epoch and a base64url commit are required")
	}
	var welcome []byte
	if in.Welcome != nil {
		if welcome, err = b64.DecodeString(*in.Welcome); err != nil || len(welcome) == 0 {
			return httpx.Err("bad_request", "welcome must be non-empty base64url")
		}
	}
	add, err1 := normalizeIDs(in.AddDevices)
	remove, err2 := normalizeIDs(in.RemoveDevices)
	if err1 != nil || err2 != nil {
		return httpx.Err("bad_request", "device IDs must be UUIDs")
	}

	var newEpoch int64
	// A commit that then fails costs nothing against the account's limit.
	if err := takeTokens(w, m.commitAcctLimit, p.AccountID, 1); err != nil {
		return err
	}
	acctCharged := true
	defer func() {
		if acctCharged {
			m.commitAcctLimit.Refund(p.AccountID, 1)
		}
	}()
	// Fan-out budget taken by a commit that then fails is given back.
	charged := 0
	defer func() {
		if charged > 0 {
			m.fanoutBudget.Refund(p.AccountID, charged)
		}
	}()
	err = m.inTx(r.Context(), func(ctx context.Context, tx pgx.Tx) error {
		// Lock the conversation row first: commits are serialised, and a
		// non-member learns nothing, not even the epoch.
		var current int64
		var kind string
		err := tx.QueryRow(ctx, `select epoch, kind from conversations where id = $1 for update`, id).Scan(&current, &kind)
		if errors.Is(err, pgx.ErrNoRows) {
			return notFound
		}
		if err != nil {
			return err
		}
		var member bool
		if err := tx.QueryRow(ctx,
			`select exists (select 1 from conversation_devices where conversation_id = $1 and device_id = $2)`,
			id, p.DeviceID).Scan(&member); err != nil {
			return err
		}
		if !member {
			return notFound
		}

		// 1. Advance the epoch, only if the caller has the current one.
		err = tx.QueryRow(ctx,
			`update conversations set epoch = epoch + 1 where id = $1 and epoch = $2 returning epoch`,
			id, *in.Epoch).Scan(&newEpoch)
		if errors.Is(err, pgx.ErrNoRows) {
			return httpx.ErrDetails("stale_epoch", "the conversation has moved on", map[string]int64{"currentEpoch": current})
		}
		if err != nil {
			return err
		}

		// 2. Snapshot the member devices present before this commit.
		snapshot, err := queryPairs(ctx, tx,
			`select cd.device_id::text, d.account_id::text from conversation_devices cd
			 join devices d on d.id = cd.device_id
			 where cd.conversation_id = $1 order by cd.device_id`, id)
		if err != nil {
			return err
		}

		// 3. Apply adds and removes. Added devices must belong to the
		// conversation's accounts. A device whose account blocked the sender
		// is skipped silently: no welcome and no membership.
		var added []string
		var allowed []string
		if kind == "group" && len(remove) > 0 {
			// In a group every named device must be a device of the sender's
			// own account, a stale device of a member account, or a device of a
			// non-member account that is still in conversation_devices. Unknown IDs and everything else are
			// refused, so the list cannot be used to probe. Accounts are
			// removed through the account endpoint instead.
			var ok int
			if err := tx.QueryRow(ctx,
				`select count(*) from devices d
				 where d.id::text = any($1) and (d.account_id = $2 or (
				   d.last_seen_at <= $4
				   and exists (select 1 from conversation_devices cd where cd.conversation_id = $3 and cd.device_id = d.id)
				 ) or (
				   not exists (select 1 from conversation_accounts ca where ca.conversation_id = $3 and ca.account_id = d.account_id)
				   and exists (select 1 from conversation_devices cd where cd.conversation_id = $3 and cd.device_id = d.id)))`,
				remove, p.AccountID, id, m.d.Now().Add(-activeWindow)).Scan(&ok); err != nil {
				return err
			}
			// A revoked or deleted device that is still a leaf of the tree.
			var dead int
			if err := tx.QueryRow(ctx,
				`select count(*) from conversation_device_tombstones where conversation_id = $1 and device_id::text = any($2)`,
				id, remove).Scan(&dead); err != nil {
				return err
			}
			ok += dead
			if ok != len(remove) {
				return httpx.Err("forbidden", "a device may not be removed by this commit")
			}
		}
		if len(add) > 0 {
			ok, err := queryPairs(ctx, tx,
				`select d.id::text, d.account_id::text from devices d
				 join conversation_accounts ca on ca.account_id = d.account_id
				 where ca.conversation_id = $1 and d.id::text = any($2) order by d.id`, id, add)
			if err != nil {
				return err
			}
			if len(ok) != len(add) {
				return httpx.Err("forbidden", "a device does not belong to this conversation's accounts")
			}
			blocked, err := m.blockersIn(ctx, kind, ok, p.AccountID)
			if err != nil {
				return err
			}
			for _, dv := range ok {
				if !blocked[dv.account] {
					allowed = append(allowed, dv.device)
				}
			}
		}
		snapBlocked, err := m.blockersIn(ctx, kind, snapshot, p.AccountID)
		if err != nil {
			return err
		}
		// Lock every device this commit touches or delivers to, once, in
		// sorted order, before the conversation_devices writes below (their
		// foreign keys take a share lock on the device rows, and taking that
		// before the exclusive lock could deadlock with other lockers).
		lockIDs := make([]string, 0, len(snapshot)+len(allowed))
		for _, dv := range snapshot {
			lockIDs = append(lockIDs, dv.device)
		}
		lockIDs = append(lockIDs, allowed...)
		locked, err := lockDevices(ctx, tx, lockIDs)
		if err != nil {
			return err
		}
		if len(allowed) > 0 {
			// A device deleted between the lookup above and the lock is gone:
			// nothing is applied (the whole transaction rolls back).
			lockedSet := make(map[string]bool, len(locked))
			for _, id := range locked {
				lockedSet[id] = true
			}
			for _, id := range allowed {
				if !lockedSet[id] {
					return httpx.Err("conflict", "a device no longer exists")
				}
			}
		}
		if len(allowed) > 0 {
			added, err = queryStrings(ctx, tx,
				`insert into conversation_devices (conversation_id, device_id)
				 select $1, unnest($2::uuid[]) on conflict do nothing returning device_id::text`, id, allowed)
			if err != nil {
				return err
			}
		}
		if len(remove) > 0 {
			if _, err := tx.Exec(ctx,
				`delete from conversation_devices where conversation_id = $1 and device_id::text = any($2)`, id, remove); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx,
				`delete from conversation_device_tombstones where conversation_id = $1 and device_id::text = any($2)`, id, remove); err != nil {
				return err
			}
		}

		// 4. Deliver. The commit goes to the whole snapshot, sender included; a
		// blocker still gets the row (the group must not desync) but no push, and
		// neither does the sender's own device, which only gets an echo.
		// It carries the epoch it was made at; a welcome carries the new one.
		var loud, quiet []string
		for _, dv := range snapshot {
			if snapBlocked[dv.account] || dv.device == p.DeviceID {
				quiet = append(quiet, dv.device)
			} else {
				loud = append(loud, dv.device)
			}
		}
		cost := int64(len(commit)) * int64(len(loud)+len(quiet))
		if welcome != nil {
			cost += int64(len(welcome)) * int64(len(added))
		}
		if err := m.chargeFanout(w, p.AccountID, &charged, cost); err != nil {
			return err
		}
		now := m.d.Now()
		commitItem := InboxItem{
			Kind: "commit", ConversationID: id, Epoch: *in.Epoch,
			SenderAccountID: p.AccountID, SenderDeviceID: p.DeviceID, Payload: commit, SentAt: now,
		}
		if err := m.deliver(ctx, tx, loud, commitItem); err != nil {
			return err
		}
		if err := m.deliverPush(ctx, tx, quiet, commitItem, core.PushNone); err != nil {
			return err
		}
		if welcome != nil && len(added) > 0 {
			return m.deliver(ctx, tx, added, InboxItem{
				Kind: "welcome", ConversationID: id, Epoch: newEpoch,
				SenderAccountID: p.AccountID, SenderDeviceID: p.DeviceID, Payload: welcome, SentAt: now,
			})
		}
		return nil
	})
	if err != nil {
		return err
	}
	charged, acctCharged = 0, false // kept: the commit was stored
	httpx.JSON(w, http.StatusOK, struct {
		Epoch int64 `json:"epoch"`
	}{newEpoch})
	return nil
}

// normalizeIDs lowercases UUIDs and drops duplicates; anything else is an error.
func normalizeIDs(in []string) ([]string, error) {
	seen := map[string]bool{}
	out := make([]string, 0, len(in))
	for _, s := range in {
		if !uuidRE.MatchString(s) {
			return nil, httpx.Err("bad_request", "bad id")
		}
		s = strings.ToLower(s)
		if !seen[s] {
			seen[s] = true
			out = append(out, s)
		}
	}
	return out, nil
}

func queryStrings(ctx context.Context, tx pgx.Tx, sql string, args ...any) ([]string, error) {
	rows, err := tx.Query(ctx, sql, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var s string
		if err := rows.Scan(&s); err != nil {
			return nil, err
		}
		out = append(out, s)
	}
	return out, rows.Err()
}

type devAcct struct{ device, account string }

func queryPairs(ctx context.Context, tx pgx.Tx, sql string, args ...any) ([]devAcct, error) {
	rows, err := tx.Query(ctx, sql, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []devAcct
	for rows.Next() {
		var d devAcct
		if err := rows.Scan(&d.device, &d.account); err != nil {
			return nil, err
		}
		out = append(out, d)
	}
	return out, rows.Err()
}

// blockers returns the accounts among devs that have blocked sender.
func (m *Module) blockers(ctx context.Context, devs []devAcct, sender string) (map[string]bool, error) {
	out := map[string]bool{}
	checked := map[string]bool{}
	for _, dv := range devs {
		if checked[dv.account] || dv.account == sender {
			continue
		}
		checked[dv.account] = true
		b, err := m.d.Blocks.IsBlocked(ctx, dv.account, sender)
		if err != nil {
			return nil, err
		}
		out[dv.account] = b
	}
	return out, nil
}
