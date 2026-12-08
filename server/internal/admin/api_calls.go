package admin

import (
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/httpx"
)

const (
	callsPageSize      = 50
	defaultSummaryDays = 7
	maxSummaryDays     = 30
)

type callRow struct {
	ID             int64     `json:"id"`
	StartedAt      time.Time `json:"startedAt"`
	DeviceID       string    `json:"deviceID"`
	AccountID      string    `json:"accountID"`
	Platform       string    `json:"platform"`
	Version        string    `json:"appVersion"`
	Role           string    `json:"role"`
	Video          bool      `json:"video"`
	Outcome        string    `json:"outcome"`
	EndReason      string    `json:"endReason"`
	SetupMs        *int      `json:"setupMs"`
	DurationS      int       `json:"durationS"`
	PathLocal      *string   `json:"pathLocal"`
	PathRemote     *string   `json:"pathRemote"`
	RelayProto     *string   `json:"relayProto"`
	PathChanges    int       `json:"pathChanges"`
	ICEDisconnects int       `json:"iceDisconnects"`
	RttMs          *int      `json:"rttMs"`
	LossPct        *float64  `json:"lossPct"`
	FreezeCount    int       `json:"freezeCount"`
	FreezeMs       int       `json:"freezeMs"`
	TierChanges    int       `json:"tierChanges"`
	CaptureRestart int       `json:"captureRestarts"`
	TopTier        *string   `json:"topTier"`
	LowTier        *string   `json:"lowTier"`
	Limit          *string   `json:"limit"`
	Network        string    `json:"network"`
	DataMode       string    `json:"dataMode"`
}

// callsList answers GET /admin/api/calls, newest first, 50 per page.
// Filters: platform, version, outcome, path (direct | relay), video (true |
// false), device (id), and page (1 and up).
func (m *Module) callsList(w http.ResponseWriter, r *http.Request, s Session) error {
	q := r.URL.Query()
	bad := func(msg string) error { return httpx.Err("bad_request", msg) }
	platform, version, outcome, path, video, device := q.Get("platform"), q.Get("version"), q.Get("outcome"), q.Get("path"), q.Get("video"), q.Get("device")
	switch platform {
	case "", "iphone", "mac", "android":
	default:
		return bad("platform must be iphone, mac or android")
	}
	if len(version) > 64 {
		return bad("version is over 64 characters")
	}
	if outcome != "" && !callOutcomes[outcome] {
		return bad("outcome is not allowed")
	}
	if path != "" && path != "direct" && path != "relay" {
		return bad("path must be direct or relay")
	}
	if video != "" && video != "true" && video != "false" {
		return bad("video must be true or false")
	}
	device = strings.ToLower(device)
	if device != "" && !uuidRE.MatchString(device) {
		return bad("device is not an id")
	}
	page := 1
	if v := q.Get("page"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 1 || n > 100000 {
			return bad("page must be 1 or more")
		}
		page = n
	}
	rows, err := m.d.DB.Query(r.Context(),
		`select id, started_at, device_id::text, account_id::text, platform, app_version, role, video, outcome, end_reason,
		        setup_ms, duration_s, path_local, path_remote, relay_proto, path_changes, ice_disconnects, rtt_ms, loss_pct,
		        freeze_count, freeze_ms, tier_changes, capture_restarts, top_tier, low_tier, send_limit, network, data_mode
		 from call_records
		 where ($1 = '' or platform = $1) and ($2 = '' or app_version = $2) and ($3 = '' or outcome = $3)
		   and ($4 = '' or ($4 = 'relay' and (path_local = 'relay' or path_remote = 'relay'))
		        or ($4 = 'direct' and path_local is distinct from 'relay' and path_remote is distinct from 'relay'))
		   and ($5 = '' or video = ($5 = 'true')) and ($6 = '' or device_id = nullif($6, '')::uuid)
		 order by started_at desc, id desc limit $7 offset $8`,
		platform, version, outcome, path, video, device, callsPageSize+1, (page-1)*callsPageSize)
	if err != nil {
		return err
	}
	defer rows.Close()
	out := []callRow{}
	for rows.Next() {
		var c callRow
		if err := rows.Scan(&c.ID, &c.StartedAt, &c.DeviceID, &c.AccountID, &c.Platform, &c.Version, &c.Role, &c.Video,
			&c.Outcome, &c.EndReason, &c.SetupMs, &c.DurationS, &c.PathLocal, &c.PathRemote, &c.RelayProto, &c.PathChanges,
			&c.ICEDisconnects, &c.RttMs, &c.LossPct, &c.FreezeCount, &c.FreezeMs, &c.TierChanges, &c.CaptureRestart,
			&c.TopTier, &c.LowTier, &c.Limit, &c.Network, &c.DataMode); err != nil {
			return err
		}
		out = append(out, c)
	}
	if err := rows.Err(); err != nil {
		return err
	}
	more := len(out) > callsPageSize
	if more {
		out = out[:callsPageSize]
	}
	httpx.JSON(w, http.StatusOK, map[string]any{"calls": out, "page": page, "hasMore": more})
	return nil
}

var callOutcomes = map[string]bool{"connected": true, "failed": true, "missed": true, "declined": true, "cancelled": true, "busy": true}

type callSummaryRow struct {
	Platform       string   `json:"platform"`
	Version        string   `json:"appVersion"`
	Calls          int      `json:"calls"`
	ConnectedPct   float64  `json:"connectedPct"`
	SetupMedianMs  *float64 `json:"setupMedianMs"`
	SetupP90Ms     *float64 `json:"setupP90Ms"`
	RelayPct       *float64 `json:"relayPct"`
	FreezeCallsPct float64  `json:"freezeCallsPct"`
}

// callsSummary answers GET /admin/api/calls/summary?days=7: per platform and
// app version, the number of calls, the share that connected, the median and
// 90th percentile of setupMs, the share on a relay path (of calls with a
// recorded path; null when none) and the share of calls with a freeze.
func (m *Module) callsSummary(w http.ResponseWriter, r *http.Request, s Session) error {
	days := defaultSummaryDays
	if v := r.URL.Query().Get("days"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 1 || n > maxSummaryDays {
			return httpx.Err("bad_request", "days must be 1 to 90")
		}
		days = n
	}
	since := m.d.Now().Add(-time.Duration(days) * 24 * time.Hour)
	rows, err := m.d.DB.Query(r.Context(),
		`select platform, app_version, count(*),
		        100.0 * count(*) filter (where outcome = 'connected') / count(*),
		        percentile_cont(0.5) within group (order by setup_ms),
		        percentile_cont(0.9) within group (order by setup_ms),
		        100.0 * count(*) filter (where path_local = 'relay' or path_remote = 'relay')
		          / nullif(count(*) filter (where path_local is not null or path_remote is not null), 0),
		        100.0 * count(*) filter (where freeze_count > 0) / count(*)
		 from call_records where started_at >= $1
		 group by platform, app_version order by platform, app_version desc`, since)
	if err != nil {
		return err
	}
	defer rows.Close()
	out := []callSummaryRow{}
	for rows.Next() {
		var c callSummaryRow
		if err := rows.Scan(&c.Platform, &c.Version, &c.Calls, &c.ConnectedPct, &c.SetupMedianMs, &c.SetupP90Ms, &c.RelayPct, &c.FreezeCallsPct); err != nil {
			return err
		}
		out = append(out, c)
	}
	if err := rows.Err(); err != nil {
		return err
	}
	httpx.JSON(w, http.StatusOK, map[string]any{"days": days, "rows": out})
	return nil
}
