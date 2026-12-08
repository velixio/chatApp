package admin

import (
	"encoding/json"
	"errors"
	"net/http"
	"regexp"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/httpx"
	"github.com/jackc/pgx/v5"
)

var searchRE = regexp.MustCompile(`^[a-z0-9_]{1,32}$`)

type accountRow struct {
	ID          string    `json:"id"`
	Username    string    `json:"username"`
	DisplayName string    `json:"displayName"`
	Email       string    `json:"email"`
	CreatedAt   time.Time `json:"createdAt"`
	Devices     int       `json:"devices"`
	Suspended   bool      `json:"suspended"`
	// Apps lists the distinct app versions the account's devices reported;
	// UnknownApps counts the devices that reported none (older apps).
	Apps        []appVersion `json:"apps"`
	UnknownApps int          `json:"unknownApps"`
	// HasPhoto and PhotoUpdatedAt describe the server-visible profile photo.
	HasPhoto       bool       `json:"hasPhoto"`
	PhotoUpdatedAt *time.Time `json:"photoUpdatedAt"`
}

type appVersion struct {
	Platform string `json:"platform"`
	Version  string `json:"version"`
	// OS is the OS name and version the device reported, e.g. "iOS 27.1"; empty when none.
	OS string `json:"os"`
}

// listAccounts answers GET /admin/api/accounts?q=&after= (prefix search on
// username, by username, 50 per page). Without q it lists every account.
func (m *Module) listAccounts(w http.ResponseWriter, r *http.Request, s Session) error {
	q := r.URL.Query()
	prefix := ""
	if q.Has("q") {
		prefix = q.Get("q")
		if !searchRE.MatchString(prefix) {
			return httpx.Err("bad_request", "q must be 1 to 32 characters: a-z, 0-9 and _")
		}
	}
	cur, err := keysetDecode(q.Get("after"), 1)
	if err != nil {
		return err
	}
	after := ""
	if cur != nil {
		after = cur[0]
	}
	rows, err := m.d.DB.Query(r.Context(),
		`select a.id::text, a.username, a.display_name, a.email, a.created_at,
		        (select count(*) from devices d where d.account_id = a.id), a.suspended_at is not null,
		        (select coalesce(jsonb_agg(jsonb_build_object('platform', x.p, 'version', x.v, 'os', x.o) order by x.p, x.v, x.o), '[]')
		           from (select distinct app_platform p, app_version v, coalesce(os_version, '') o from devices
		                 where account_id = a.id and app_platform is not null) x),
		        (select count(*) from devices d where d.account_id = a.id and d.app_platform is null),
		        (select p.updated_at from account_photos p where p.account_id = a.id)
		 from accounts a
		 where starts_with(a.username, $1) and a.username > $2
		 order by a.username limit $3`, prefix, after, pageSize+1)
	if err != nil {
		return err
	}
	defer rows.Close()
	out := []accountRow{}
	for rows.Next() {
		var a accountRow
		var email string
		var apps []byte
		if err := rows.Scan(&a.ID, &a.Username, &a.DisplayName, &email, &a.CreatedAt, &a.Devices, &a.Suspended, &apps, &a.UnknownApps, &a.PhotoUpdatedAt); err != nil {
			return err
		}
		if err := json.Unmarshal(apps, &a.Apps); err != nil {
			return err
		}
		a.Email = maskEmail(email)
		a.HasPhoto = a.PhotoUpdatedAt != nil
		out = append(out, a)
	}
	if err := rows.Err(); err != nil {
		return err
	}
	var next *string
	if len(out) > pageSize {
		out = out[:pageSize]
		c := keysetEncode(out[pageSize-1].Username)
		next = &c
	}
	httpx.JSON(w, http.StatusOK, map[string]any{"accounts": out, "next": next})
	return nil
}

type deviceRow struct {
	ID         string    `json:"id"`
	Name       string    `json:"name"`
	Platform   string    `json:"platform"`
	CreatedAt  time.Time `json:"createdAt"`
	LastSeenAt time.Time `json:"lastSeenAt"`
	// Active is false (the device is stale) when it was not seen for 30 days.
	Active bool `json:"active"`
	// The app version the device last reported; null for older apps.
	AppPlatform *string    `json:"appPlatform"`
	AppVersion  *string    `json:"appVersion"`
	AppBuild    *string    `json:"appBuild"`
	AppSeenAt   *time.Time `json:"appSeenAt"`
	// The OS version and model the device last reported; null for older apps.
	OSVersion   *string `json:"osVersion"`
	DeviceModel *string `json:"deviceModel"`
}

// getAccount answers GET /admin/api/accounts/{id} and audits the view.
func (m *Module) getAccount(w http.ResponseWriter, r *http.Request, s Session) error {
	ctx := r.Context()
	id := r.PathValue("id")
	if !uuidRE.MatchString(id) {
		return httpx.Err("not_found", "account not found")
	}
	var a accountRow
	var email string
	var suspendedAt *time.Time
	err := m.d.DB.QueryRow(ctx,
		`select id::text, username, display_name, email, created_at, suspended_at,
		        (select p.updated_at from account_photos p where p.account_id = accounts.id)
		 from accounts where id = $1`, id).
		Scan(&a.ID, &a.Username, &a.DisplayName, &email, &a.CreatedAt, &suspendedAt, &a.PhotoUpdatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return httpx.Err("not_found", "account not found")
	}
	if err != nil {
		return err
	}
	a.Email = maskEmail(email)
	rows, err := m.d.DB.Query(ctx,
		`select id::text, name, platform, created_at, last_seen_at, app_platform, app_version, app_build, app_seen_at, os_version, device_model from devices
		 where account_id = $1 order by created_at, id`, id)
	if err != nil {
		return err
	}
	defer rows.Close()
	devices := []deviceRow{}
	for rows.Next() {
		var d deviceRow
		if err := rows.Scan(&d.ID, &d.Name, &d.Platform, &d.CreatedAt, &d.LastSeenAt, &d.AppPlatform, &d.AppVersion, &d.AppBuild, &d.AppSeenAt, &d.OSVersion, &d.DeviceModel); err != nil {
			return err
		}
		d.Active = d.LastSeenAt.After(m.d.Now().Add(-30 * 24 * time.Hour))
		devices = append(devices, d)
	}
	if err := rows.Err(); err != nil {
		return err
	}
	if err := m.logAction(ctx, s, "account.view", id, nil); err != nil {
		return err
	}
	httpx.JSON(w, http.StatusOK, map[string]any{
		"id": a.ID, "username": a.Username, "displayName": a.DisplayName, "email": a.Email,
		"createdAt": a.CreatedAt, "devices": devices,
		"suspended": suspendedAt != nil, "suspendedAt": suspendedAt,
		"hasPhoto": a.PhotoUpdatedAt != nil, "photoUpdatedAt": a.PhotoUpdatedAt,
	})
	return nil
}

// accountPhoto answers GET /admin/api/accounts/{id}/photo with the account's
// server-visible profile photo. Viewing it is not audited.
func (m *Module) accountPhoto(w http.ResponseWriter, r *http.Request, s Session) error {
	id := r.PathValue("id")
	if !uuidRE.MatchString(id) {
		return httpx.Err("not_found", "photo not found")
	}
	var jpeg []byte
	err := m.d.DB.QueryRow(r.Context(), `select jpeg from account_photos where account_id = $1`, id).Scan(&jpeg)
	if errors.Is(err, pgx.ErrNoRows) {
		return httpx.Err("not_found", "photo not found")
	}
	if err != nil {
		return err
	}
	h := w.Header()
	h.Set("Content-Type", "image/jpeg")
	h.Set("Cache-Control", "private, no-store")
	h.Set("X-Content-Type-Options", "nosniff")
	_, _ = w.Write(jpeg)
	return nil
}

// revokeDevice answers POST /admin/api/accounts/{id}/devices/{deviceID}/revoke
// through the same identity code the app's DELETE /v1/devices/{id} uses.
func (m *Module) revokeDevice(w http.ResponseWriter, r *http.Request, s Session) error {
	ctx := r.Context()
	accountID, deviceID := r.PathValue("id"), r.PathValue("deviceID")
	if !uuidRE.MatchString(accountID) || !uuidRE.MatchString(deviceID) {
		return httpx.Err("not_found", "device not found")
	}
	var ok bool
	if err := m.d.DB.QueryRow(ctx,
		`select exists (select 1 from devices where id = $1 and account_id = $2)`, deviceID, accountID).Scan(&ok); err != nil {
		return err
	}
	if !ok {
		return httpx.Err("not_found", "device not found")
	}
	if m.src.Identity == nil {
		return m.unavailable("identity")
	}
	if err := m.src.Identity.AdminRevokeDevice(ctx, deviceID); err != nil {
		return orNotFound(err, "device")
	}
	if err := m.logAction(ctx, s, "device.revoke", deviceID, map[string]any{"accountID": accountID}); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

var deleteReasons = map[string]bool{"user_request": true, "abuse": true, "other": true}

// deleteAccount answers POST /admin/api/accounts/{id}/delete through the same
// identity code DELETE /v1/me uses. The audit entry holds the reason only.
func (m *Module) deleteAccount(w http.ResponseWriter, r *http.Request, s Session) error {
	ctx := r.Context()
	var in struct {
		ConfirmUsername string `json:"confirmUsername"`
		Reason          string `json:"reason"`
	}
	if err := httpx.Decode(r, &in); err != nil {
		return err
	}
	if !deleteReasons[in.Reason] {
		return httpx.Err("bad_request", "reason must be user_request, abuse or other")
	}
	id := r.PathValue("id")
	if !uuidRE.MatchString(id) {
		return httpx.Err("not_found", "account not found")
	}
	var username string
	err := m.d.DB.QueryRow(ctx, `select username from accounts where id = $1`, id).Scan(&username)
	if errors.Is(err, pgx.ErrNoRows) {
		return httpx.Err("not_found", "account not found")
	}
	if err != nil {
		return err
	}
	if in.ConfirmUsername != username {
		return httpx.Err("bad_request", "confirmUsername does not match the account")
	}
	if m.src.Identity == nil {
		return m.unavailable("identity")
	}
	if err := m.src.Identity.AdminDeleteAccount(ctx, id); err != nil {
		return orNotFound(err, "account")
	}
	if err := m.logAction(ctx, s, "account.delete", id, map[string]any{"reason": in.Reason}); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// suspendAccount answers POST /admin/api/accounts/{id}/suspend. Suspending a
// suspended account succeeds and writes no audit entry.
func (m *Module) suspendAccount(w http.ResponseWriter, r *http.Request, s Session) error {
	ctx := r.Context()
	var in struct {
		Reason string `json:"reason"`
	}
	if err := httpx.Decode(r, &in); err != nil {
		return err
	}
	if !deleteReasons[in.Reason] {
		return httpx.Err("bad_request", "reason must be user_request, abuse or other")
	}
	id := r.PathValue("id")
	if m.src.Identity == nil {
		return m.unavailable("identity")
	}
	changed, err := m.src.Identity.AdminSuspendAccount(ctx, id)
	// Audit whenever the row changed, even if a later step failed: a retry
	// reports no change.
	if changed {
		if aerr := m.logAction(ctx, s, "account.suspend", id, map[string]any{"reason": in.Reason}); aerr != nil {
			return aerr
		}
	}
	if err != nil {
		return orNotFound(err, "account")
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// unsuspendAccount answers POST /admin/api/accounts/{id}/unsuspend.
func (m *Module) unsuspendAccount(w http.ResponseWriter, r *http.Request, s Session) error {
	ctx := r.Context()
	if m.src.Identity == nil {
		return m.unavailable("identity")
	}
	changed, err := m.src.Identity.AdminUnsuspendAccount(ctx, r.PathValue("id"))
	if err != nil {
		return orNotFound(err, "account")
	}
	if changed {
		if err := m.logAction(ctx, s, "account.unsuspend", r.PathValue("id"), nil); err != nil {
			return err
		}
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}
