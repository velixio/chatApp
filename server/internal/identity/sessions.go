package identity

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/core"
	"github.com/drag0n-flyer/myApp/server/internal/httpx"
	"github.com/jackc/pgx/v5"
)

// touchEvery is how often a session's last_used_at (and its device's
// last_seen_at) is written, so that busy clients do not write on every request.
const touchEvery = time.Minute

// hashToken returns the SHA-256 of a session token, the only form stored.
func hashToken(token string) []byte {
	h := sha256.Sum256([]byte(token))
	return h[:]
}

// validDevice checks the device fields of a sign-up or sign-in request.
func validDevice(name, platform string) error {
	if name == "" || len(name) > 64 {
		return httpx.Err("bad_request", "deviceName must be 1 to 64 characters")
	}
	if platform != "iphone" && platform != "mac" && platform != "android" {
		return httpx.Err("bad_request", "platform must be iphone, mac or android")
	}
	return nil
}

// issueSession creates a device and a session for it in tx and returns the
// device ID and the new token. The token is 32 random bytes, base64url, and
// only its SHA-256 is stored.
func (m *Module) issueSession(ctx context.Context, tx pgx.Tx, accountID, deviceName, platform string) (deviceID, token string, err error) {
	// Lock the account row FOR NO KEY UPDATE (not FOR SHARE) so a suspension
	// cannot slip in between this check and the commit, and so two sign-ins for
	// the same account wait for each other instead of both counting the same
	// devices in makeRoom. It is not FOR UPDATE because that would also block
	// every insert that references the account (FOR KEY SHARE); it still
	// conflicts with account deletion's FOR UPDATE. The lock order is account,
	// then devices, as in account deletion.
	var suspended bool
	err = tx.QueryRow(ctx, `select suspended_at is not null from accounts where id = $1 for no key update`, accountID).Scan(&suspended)
	if errors.Is(err, pgx.ErrNoRows) {
		return "", "", core.ErrNotFound
	}
	if err != nil {
		return "", "", err
	}
	if suspended {
		return "", "", core.ErrSuspended
	}
	if err := m.makeRoom(ctx, tx, accountID); err != nil {
		return "", "", err
	}
	var raw [32]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", "", err
	}
	token = base64.RawURLEncoding.EncodeToString(raw[:])
	deviceID = core.NewID()
	now := m.d.Now()
	if _, err = tx.Exec(ctx,
		`insert into devices (id, account_id, name, platform, created_at, last_seen_at) values ($1, $2, $3, $4, $5, $5)`,
		deviceID, accountID, deviceName, platform, now); err != nil {
		return "", "", err
	}
	if _, err = tx.Exec(ctx,
		`insert into sessions (token_hash, account_id, device_id, created_at, last_used_at) values ($1, $2, $3, $4, $4)`,
		hashToken(token), accountID, deviceID, now); err != nil {
		return "", "", err
	}
	return deviceID, token, nil
}

// Verify is the session verifier. An unknown or revoked token gives
// core.ErrNotFound; a valid token of a suspended account gives
// core.ErrSuspended and is not touched; any other error means the lookup itself failed.
func (m *Module) Verify(ctx context.Context, token string) (core.Principal, error) {
	var (
		p        core.Principal
		lastUsed time.Time
		suspend  bool
	)
	hash := hashToken(token)
	err := m.d.DB.QueryRow(ctx,
		`select s.account_id, s.device_id, s.last_used_at, a.suspended_at is not null
		 from sessions s join accounts a on a.id = s.account_id where s.token_hash = $1`, hash).
		Scan(&p.AccountID, &p.DeviceID, &lastUsed, &suspend)
	if errors.Is(err, pgx.ErrNoRows) {
		return core.Principal{}, core.ErrNotFound
	}
	if err != nil {
		return core.Principal{}, err
	}
	if suspend {
		return core.Principal{}, core.ErrSuspended
	}
	if now := m.d.Now(); now.Sub(lastUsed) >= touchEvery {
		// The guard in the where clause keeps concurrent requests from both writing.
		tag, err := m.d.DB.Exec(ctx,
			`update sessions set last_used_at = $2::timestamptz where token_hash = $1 and last_used_at <= $2::timestamptz - interval '1 minute'`,
			hash, now)
		if err != nil {
			return core.Principal{}, err
		}
		if tag.RowsAffected() == 1 {
			if _, err := m.d.DB.Exec(ctx, `update devices set last_seen_at = $2 where id = $1`, p.DeviceID, now); err != nil {
				return core.Principal{}, err
			}
		}
	}
	return p, nil
}

// maxDevices is how many devices an account may hold.
const maxDevices = 10

// staleAfter is how long a device may go unseen before it counts as stale.
const staleAfter = 30 * 24 * time.Hour

// makeRoom keeps an account at no more than maxDevices: at the limit it
// removes the stale device seen longest ago (its conversations tombstone it),
// and when none is stale it refuses with too_many_devices.
func (m *Module) makeRoom(ctx context.Context, tx pgx.Tx, accountID string) error {
	var n int
	if err := tx.QueryRow(ctx, `select count(*) from devices where account_id = $1`, accountID).Scan(&n); err != nil {
		return err
	}
	if n < maxDevices {
		return nil
	}
	tag, err := tx.Exec(ctx,
		`delete from devices where id = (select id from devices where account_id = $1 and last_seen_at <= $2
		   order by last_seen_at, id limit 1)`, accountID, m.d.Now().Add(-staleAfter))
	if err != nil {
		return err
	}
	if tag.RowsAffected() != 1 {
		return httpx.Err("too_many_devices", "this account already has 10 devices; remove one first")
	}
	return nil
}
