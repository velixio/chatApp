package admin

import (
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/httpx"
)

const (
	defaultErrorDays = 7
	maxErrorDays     = 90
	maxErrorGroups   = 500
	occurrenceLimit  = 50
)

// errorWhere picks the lines the errors page shows: every crash line, and
// error or fault lines from the app's own categories ("app."). System noise
// such as com.apple.* is left out. $1 is the platform ('' for all), $2 the
// app version ('' for all) and $3 the start of the period.
const errorWhere = `at >= $3
	and (level = 'crash' or (level in ('error', 'fault') and cat like 'app.%'))
	and ($1 = '' or platform = $1)
	and ($2 = '' or app_version = $2)`

// sigExpr is the signature of a line: the first line of msg with UUIDs
// replaced by "<id>" and hexadecimal numbers (0x...) by "0x#", so the same
// fault at a different address or object id lands in one group. Nothing else
// is changed; the group key is level, platform and this text.
const sigExpr = `regexp_replace(
	regexp_replace(split_part(msg, E'\n', 1),
		'[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}', '<id>', 'g'),
	'0x[0-9a-fA-F]+', '0x#', 'g')`

type errorGroup struct {
	Key       string    `json:"key"`
	Kind      string    `json:"kind"`
	Signature string    `json:"signature"`
	Platform  string    `json:"platform"`
	Versions  []string  `json:"appVersions"`
	Count     int       `json:"count"`
	Devices   int       `json:"devices"`
	Accounts  int       `json:"accounts"`
	FirstSeen time.Time `json:"firstSeen"`
	LastSeen  time.Time `json:"lastSeen"`
}

type errorOccurrence struct {
	ID        int64     `json:"id"`
	At        time.Time `json:"at"`
	DeviceID  string    `json:"deviceID"`
	AccountID string    `json:"accountID"`
	Version   string    `json:"appVersion"`
	Cat       string    `json:"cat"`
	Msg       string    `json:"msg"`
	// LogsLink opens the account's log view from five minutes before the line.
	LogsLink string `json:"logsLink"`
}

func errorFilters(r *http.Request, now time.Time) (platform, version string, since time.Time, err error) {
	q := r.URL.Query()
	platform, version = q.Get("platform"), q.Get("version")
	switch platform {
	case "", "iphone", "mac", "android":
	default:
		return "", "", since, httpx.Err("bad_request", "platform must be iphone, mac or android")
	}
	if len(version) > 64 {
		return "", "", since, httpx.Err("bad_request", "version is over 64 characters")
	}
	days := defaultErrorDays
	if v := q.Get("days"); v != "" {
		n, e := strconv.Atoi(v)
		if e != nil || n < 1 || n > maxErrorDays {
			return "", "", since, httpx.Err("bad_request", "days must be 1 to 90")
		}
		days = n
	}
	return platform, version, now.Add(-time.Duration(days) * 24 * time.Hour), nil
}

// errorGroups answers GET /admin/api/errors?platform=&version=&days=7 with
// groups of app crashes and errors, crashes first, then the most recent.
func (m *Module) errorGroups(w http.ResponseWriter, r *http.Request, s Session) error {
	platform, version, since, err := errorFilters(r, m.d.Now())
	if err != nil {
		return err
	}
	rows, err := m.d.DB.Query(r.Context(),
		`select level, platform, `+sigExpr+` as sig,
		        array_agg(distinct app_version order by app_version), count(*),
		        count(distinct device_id), count(distinct account_id), min(at), max(at)
		 from device_logs where `+errorWhere+`
		 group by level, platform, sig
		 order by (level = 'crash') desc, max(at) desc limit $4`, platform, version, since, maxErrorGroups)
	if err != nil {
		return err
	}
	defer rows.Close()
	groups := []errorGroup{}
	for rows.Next() {
		var g errorGroup
		if err := rows.Scan(&g.Kind, &g.Platform, &g.Signature, &g.Versions, &g.Count, &g.Devices, &g.Accounts, &g.FirstSeen, &g.LastSeen); err != nil {
			return err
		}
		g.Key = g.Kind + "|" + g.Platform + "|" + g.Signature
		groups = append(groups, g)
	}
	if err := rows.Err(); err != nil {
		return err
	}
	// The versions seen in the period, for the filter (platform applies, version does not).
	vr, err := m.d.DB.Query(r.Context(),
		`select distinct app_version from device_logs where `+errorWhere+` order by 1 desc`, platform, "", since)
	if err != nil {
		return err
	}
	defer vr.Close()
	versions := []string{}
	for vr.Next() {
		var v string
		if err := vr.Scan(&v); err != nil {
			return err
		}
		versions = append(versions, v)
	}
	if err := vr.Err(); err != nil {
		return err
	}
	httpx.JSON(w, http.StatusOK, map[string]any{"groups": groups, "versions": versions})
	return nil
}

// errorOccurrences answers GET /admin/api/errors/occurrences?key=&platform=&version=&days=
// with the newest 50 lines of one group. key is the one a group carries.
func (m *Module) errorOccurrences(w http.ResponseWriter, r *http.Request, s Session) error {
	_, version, since, err := errorFilters(r, m.d.Now())
	if err != nil {
		return err
	}
	parts := strings.SplitN(r.URL.Query().Get("key"), "|", 3)
	if len(parts) != 3 || (parts[0] != "crash" && parts[0] != "error" && parts[0] != "fault") {
		return httpx.Err("bad_request", "key is not a group key")
	}
	rows, err := m.d.DB.Query(r.Context(),
		`select id, at, device_id::text, account_id::text, app_version, cat, msg
		 from device_logs
		 where level = $1 and platform = $2 and `+sigExpr+` = $3
		   and ($4 = '' or app_version = $4) and at >= $5
		   and (level = 'crash' or cat like 'app.%')
		 order by at desc, id desc limit $6`, parts[0], parts[1], parts[2], version, since, occurrenceLimit)
	if err != nil {
		return err
	}
	defer rows.Close()
	out := []errorOccurrence{}
	for rows.Next() {
		var o errorOccurrence
		if err := rows.Scan(&o.ID, &o.At, &o.DeviceID, &o.AccountID, &o.Version, &o.Cat, &o.Msg); err != nil {
			return err
		}
		o.LogsLink = "logs.html?id=" + url.QueryEscape(o.AccountID) +
			"&device=" + url.QueryEscape(o.DeviceID) +
			"&since=" + url.QueryEscape(o.At.Add(-5*time.Minute).UTC().Format(time.RFC3339))
		out = append(out, o)
	}
	if err := rows.Err(); err != nil {
		return err
	}
	httpx.JSON(w, http.StatusOK, map[string]any{"occurrences": out})
	return nil
}
