package identity

import (
	"context"
	"errors"
	"net/http"

	"github.com/drag0n-flyer/myApp/server/internal/attachments"
	"github.com/drag0n-flyer/myApp/server/internal/core"
	"github.com/drag0n-flyer/myApp/server/internal/httpx"
	"github.com/jackc/pgx/v5"
)

// revokedCode is the WebSocket close code for a revoked device.
const revokedCode = 4003

// me answers GET /v1/me.
func (m *Module) me(w http.ResponseWriter, r *http.Request) error {
	p := httpx.PrincipalFrom(r.Context())
	var out struct {
		AccountID   string `json:"accountID"`
		Username    string `json:"username"`
		Email       string `json:"email"`
		DisplayName string `json:"displayName"`
		FindByEmail bool   `json:"findByEmail"`
	}
	err := m.d.DB.QueryRow(r.Context(),
		`select id, username, email, display_name, find_by_email from accounts where id = $1`, p.AccountID).
		Scan(&out.AccountID, &out.Username, &out.Email, &out.DisplayName, &out.FindByEmail)
	if errors.Is(err, pgx.ErrNoRows) {
		return httpx.Err("not_found", "no such account")
	}
	if err != nil {
		return err
	}
	httpx.JSON(w, http.StatusOK, out)
	return nil
}

// deleteAccountHandler answers DELETE /v1/me.
func (m *Module) deleteAccountHandler(w http.ResponseWriter, r *http.Request) error {
	p := httpx.PrincipalFrom(r.Context())
	// An account that is already gone (a second, racing delete) is success.
	if err := m.deleteAccount(r.Context(), p.AccountID); err != nil && !errors.Is(err, core.ErrNotFound) {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// deleteAccount deletes the account row, which removes everything that
// cascades from it, then disconnects every device. An unknown account is
// core.ErrNotFound. The user and admin paths both come here.
func (m *Module) deleteAccount(ctx context.Context, accountID string) error {
	tx, err := m.d.DB.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx) //nolint:errcheck // no-op after commit
	// Leave every group first (it locks conversations, then devices, the same
	// order delivery uses). Direct conversations just lose the member row.
	announce := func(context.Context) {}
	// Pin the account row first (FOR UPDATE): a concurrent add or create that
	// names it has either committed, and is then seen and left properly, or
	// waits and finds the account gone. Lock order: account, conversations,
	// devices.
	var one int
	switch err := tx.QueryRow(ctx, `select 1 from accounts where id = $1 for update`, accountID).Scan(&one); {
	case errors.Is(err, pgx.ErrNoRows):
		return core.ErrNotFound
	case err != nil:
		return err
	}
	if m.d.Groups != nil {
		if announce, err = m.d.Groups.LeaveAllGroups(ctx, tx, accountID); err != nil {
			return err
		}
	}
	// Lock the device rows first, in id order like delivery does, so a delete
	// cannot deadlock with a message fan-out, and a device added concurrently
	// is either in this list (and disconnected) or waits until the account is
	// gone.
	rows, err := tx.Query(ctx, `select id from devices where account_id = $1 order by id for update`, accountID)
	if err != nil {
		return err
	}
	devices, err := pgx.CollectRows(rows, pgx.RowTo[string])
	if err != nil {
		return err
	}
	// The attachment rows cascade with the account; their blobs do not. Only
	// profile photo blobs are removed here; message attachment blobs follow
	// normal retention. Note the ids now and remove the files after the commit.
	arows, err := tx.Query(ctx, `select id from attachments where account_id = $1 and kind = 'profile'`, accountID)
	if err != nil {
		return err
	}
	blobs, err := pgx.CollectRows(arows, pgx.RowTo[string])
	if err != nil {
		return err
	}
	tag, err := tx.Exec(ctx, `delete from accounts where id = $1`, accountID)
	if err != nil {
		return err
	}
	if tag.RowsAffected() != 1 {
		return core.ErrNotFound
	}
	if err := tx.Commit(ctx); err != nil {
		return err
	}
	announce(ctx)
	store := attachments.NewDirStore(m.d.Config.DataDir)
	for _, id := range blobs {
		if err := store.Delete(ctx, id); err != nil {
			m.d.Log.Error("attachment blob not deleted")
		}
	}
	for _, id := range devices {
		m.d.Live.Disconnect(id, revokedCode, "revoked")
	}
	return nil
}
