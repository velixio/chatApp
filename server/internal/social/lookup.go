package social

import (
	"errors"
	"net/http"
	"strings"

	"github.com/drag0n-flyer/myApp/server/internal/httpx"
	"github.com/drag0n-flyer/myApp/server/internal/identity"
	"github.com/jackc/pgx/v5"
)

type userInfo struct {
	AccountID   string `json:"accountID"`
	Username    string `json:"username"`
	DisplayName string `json:"displayName"`
}

func accountKey(r *http.Request) string { return httpx.PrincipalFrom(r.Context()).AccountID }

func (m *Module) lookupRoutes(r *httpx.Router) {
	r.Authed("GET /v1/users/{username}", httpx.Limited(m.lookups, accountKey, m.lookupUser))
	r.Authed("GET /v1/accounts/{accountID}/profile", httpx.Limited(m.profiles, accountKey, m.accountProfile))
	r.Authed("POST /v1/discover/email", httpx.Limited(m.discovers, accountKey, m.discoverEmail))
	r.Authed("PATCH /v1/me/settings", m.patchSettings)
}

func (m *Module) lookupUser(w http.ResponseWriter, r *http.Request) error {
	return m.respond(w, r, "username = $1", r.PathValue("username"))
}

// accountProfile returns the caller's own profile, or that of an account that
// has itself sent something into a conversation the caller belongs to. Being
// added to a conversation is not enough, since anyone can create one with any
// account ID. The sender signal is client_messages (kept 7 days), pending
// inbox rows and escrow. Every other case, including a
// malformed ID and a block in either direction, is the same not_found as an
// unknown account, so the endpoint cannot probe for accounts.
func (m *Module) accountProfile(w http.ResponseWriter, r *http.Request) error {
	id := r.PathValue("accountID")
	if !validUUID(id) {
		return httpx.Err("not_found", "no such user")
	}
	var u userInfo
	err := m.d.DB.QueryRow(r.Context(),
		`select a.id, a.username, a.display_name from accounts a
		 where a.id = $2
		   and (a.id = $1 or (
		     exists (select 1 from conversation_accounts x
		             where x.account_id = $1 and (
		               exists (select 1 from client_messages c join devices d on d.id = c.device_id
		                       where c.conversation_id = x.conversation_id and d.account_id = $2)
		               or exists (select 1 from inbox i
		                       where i.conversation_id = x.conversation_id and i.sender_account = $2)
		               or exists (select 1 from escrow e
		                       where e.conversation_id = x.conversation_id and e.sender_account = $2)))
		     and not exists (select 1 from blocks b
		             where (b.blocker = $1 and b.blocked = $2) or (b.blocker = $2 and b.blocked = $1))))`,
		accountKey(r), id).Scan(&u.AccountID, &u.Username, &u.DisplayName)
	if errors.Is(err, pgx.ErrNoRows) {
		return httpx.Err("not_found", "no such user")
	}
	if err != nil {
		return err
	}
	httpx.JSON(w, http.StatusOK, u)
	return nil
}

func (m *Module) discoverEmail(w http.ResponseWriter, r *http.Request) error {
	var req struct {
		Email string `json:"email"`
	}
	if err := httpx.Decode(r, &req); err != nil {
		return err
	}
	email := strings.ToLower(strings.TrimSpace(req.Email))
	return m.respond(w, r, "email_lower = $1 and find_by_email", email)
}

// respond runs a one-row lookup. Any miss, for whatever reason, is the same
// not_found so callers cannot tell unknown from opted out (spec section 8).
func (m *Module) respond(w http.ResponseWriter, r *http.Request, where string, arg any) error {
	var u userInfo
	err := m.d.DB.QueryRow(r.Context(),
		`select id, username, display_name from accounts where `+where, arg).
		Scan(&u.AccountID, &u.Username, &u.DisplayName)
	if errors.Is(err, pgx.ErrNoRows) {
		return httpx.Err("not_found", "no such user")
	}
	if err != nil {
		return err
	}
	httpx.JSON(w, http.StatusOK, u)
	return nil
}

func (m *Module) patchSettings(w http.ResponseWriter, r *http.Request) error {
	var req struct {
		DisplayName *string `json:"displayName"`
		FindByEmail *bool   `json:"findByEmail"`
	}
	if err := httpx.Decode(r, &req); err != nil {
		return err
	}
	if req.DisplayName != nil {
		clean, ok := identity.ValidDisplayName(*req.DisplayName)
		if !ok {
			return httpx.Err("bad_request", "display name is 1 to 40 characters, visible, with no control or direction characters")
		}
		req.DisplayName = &clean
	}
	_, err := m.d.DB.Exec(r.Context(),
		`update accounts set display_name = coalesce($2, display_name),
		        find_by_email = coalesce($3, find_by_email) where id = $1`,
		httpx.PrincipalFrom(r.Context()).AccountID, req.DisplayName, req.FindByEmail)
	if err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}
