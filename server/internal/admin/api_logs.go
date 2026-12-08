package admin

import (
	"net/http"
	"strconv"
	"time"
	"unicode/utf8"

	"github.com/drag0n-flyer/myApp/server/internal/httpx"
)

const (
	defaultLogLimit = 1000
	maxLogLimit     = 5000
	maxLogQuery     = 200
)

type logRow struct {
	ID       int64     `json:"id"`
	DeviceID string    `json:"deviceID"`
	At       time.Time `json:"at"`
	Level    string    `json:"level"`
	Cat      string    `json:"cat"`
	Msg      string    `json:"msg"`
	Platform string    `json:"platform"`
	Version  string    `json:"appVersion"`
}

// accountLogs answers GET /admin/api/accounts/{id}/logs?since=&device=&q=&limit=
// with the account's uploaded app log lines, newest first.
func (m *Module) accountLogs(w http.ResponseWriter, r *http.Request, s Session) error {
	id := r.PathValue("id")
	if !uuidRE.MatchString(id) {
		return httpx.Err("not_found", "account not found")
	}
	q := r.URL.Query()
	var since *time.Time
	if v := q.Get("since"); v != "" {
		t, err := time.Parse(time.RFC3339Nano, v)
		if err != nil {
			return httpx.Err("bad_request", "since must be an RFC 3339 time")
		}
		since = &t
	}
	var device *string
	if v := q.Get("device"); v != "" {
		if !uuidRE.MatchString(v) {
			return httpx.Err("bad_request", "device must be a device id")
		}
		device = &v
	}
	text := q.Get("q")
	if utf8.RuneCountInString(text) > maxLogQuery {
		return httpx.Err("bad_request", "q is over 200 characters")
	}
	limit := defaultLogLimit
	if v := q.Get("limit"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 1 || n > maxLogLimit {
			return httpx.Err("bad_request", "limit must be 1 to 5000")
		}
		limit = n
	}
	// strpos, not like: the search text is literal, with no wildcards.
	rows, err := m.d.DB.Query(r.Context(),
		`select id, device_id::text, at, level, cat, msg, platform, app_version
		 from device_logs
		 where account_id = $1
		   and ($2::timestamptz is null or at >= $2)
		   and ($3::uuid is null or device_id = $3)
		   and ($4 = '' or strpos(lower(msg), lower($4)) > 0 or strpos(lower(cat), lower($4)) > 0)
		 order by at desc, id desc limit $5`, id, since, device, text, limit)
	if err != nil {
		return err
	}
	defer rows.Close()
	out := []logRow{}
	for rows.Next() {
		var l logRow
		if err := rows.Scan(&l.ID, &l.DeviceID, &l.At, &l.Level, &l.Cat, &l.Msg, &l.Platform, &l.Version); err != nil {
			return err
		}
		out = append(out, l)
	}
	if err := rows.Err(); err != nil {
		return err
	}
	httpx.JSON(w, http.StatusOK, map[string]any{"logs": out})
	return nil
}
