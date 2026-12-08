package diagnostics

import (
	"encoding/json"
	"io"
	"net/http"
	"strconv"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/core"
	"github.com/drag0n-flyer/myApp/server/internal/httpx"
	"github.com/drag0n-flyer/myApp/server/internal/identity"
)

const (
	maxCallBody      = 4 << 10
	maxCallsHour     = 60
	callPast         = 30 * 24 * time.Hour
	callAhead        = 10 * time.Minute
	maxSetupMs       = 3600000
	maxRttMs         = 60000
	maxCallCount     = 1000000
	maxFreezeMs      = 1000000000
	maxCallDurationS = 1000000
)

func set(vals ...string) map[string]bool {
	m := make(map[string]bool, len(vals))
	for _, v := range vals {
		m[v] = true
	}
	return m
}

var (
	callRoles    = set("caller", "callee")
	callOutcomes = set("connected", "failed", "missed", "declined", "cancelled", "busy")
	callReasons  = set("hangup", "remoteHangup", "iceFailed", "timeout", "signalingLost", "localError", "other")
	callPaths    = set("host", "srflx", "prflx", "relay")
	callProtos   = set("udp", "tcp", "tls")
	callTiers    = set("p180", "p360", "p540", "p720", "p1080")
	callLimits   = set("none", "bandwidth", "cpu")
	callNetworks = set("wifi", "cellular", "wired", "other")
	callModes    = set("high", "balanced", "dataSaver")
)

// callIn lists every field a device may send; anything else is dropped.
type callIn struct {
	StartedAt       *string  `json:"startedAt"`
	Role            *string  `json:"role"`
	Video           *bool    `json:"video"`
	Outcome         *string  `json:"outcome"`
	EndReason       *string  `json:"endReason"`
	SetupMs         *int64   `json:"setupMs"`
	DurationS       *int64   `json:"durationS"`
	PathLocal       *string  `json:"pathLocal"`
	PathRemote      *string  `json:"pathRemote"`
	RelayProto      *string  `json:"relayProto"`
	PathChanges     *int64   `json:"pathChanges"`
	ICEDisconnects  *int64   `json:"iceDisconnects"`
	RttMs           *int64   `json:"rttMs"`
	LossPct         *float64 `json:"lossPct"`
	FreezeCount     *int64   `json:"freezeCount"`
	FreezeMs        *int64   `json:"freezeMs"`
	TierChanges     *int64   `json:"tierChanges"`
	CaptureRestarts *int64   `json:"captureRestarts"`
	TopTier         *string  `json:"topTier"`
	LowTier         *string  `json:"lowTier"`
	Limit           *string  `json:"limit"`
	Network         *string  `json:"network"`
	DataMode        *string  `json:"dataMode"`
}

func inSet(s map[string]bool, v *string) bool  { return v != nil && s[*v] }
func optSet(s map[string]bool, v *string) bool { return v == nil || s[*v] }
func intIn(v *int64, max int64) bool           { return v != nil && *v >= 0 && *v <= max }
func optInt(v *int64, max int64) bool          { return v == nil || (*v >= 0 && *v <= max) }

// validate checks every field against the spec table and returns startedAt.
func (c callIn) validate(now time.Time) (time.Time, error) {
	if c.StartedAt == nil {
		return time.Time{}, bad("startedAt is required")
	}
	at, err := time.Parse(time.RFC3339Nano, *c.StartedAt)
	if err != nil || at.Before(now.Add(-callPast)) || at.After(now.Add(callAhead)) {
		return time.Time{}, bad("startedAt must be a time within the last 30 days")
	}
	switch {
	case !inSet(callRoles, c.Role):
		return at, bad("role must be caller or callee")
	case c.Video == nil:
		return at, bad("video is required")
	case !inSet(callOutcomes, c.Outcome):
		return at, bad("outcome is not allowed")
	case !inSet(callReasons, c.EndReason):
		return at, bad("endReason is not allowed")
	case !optInt(c.SetupMs, maxSetupMs):
		return at, bad("setupMs is out of range")
	case !intIn(c.DurationS, maxCallDurationS):
		return at, bad("durationS is required and must be in range")
	case !optSet(callPaths, c.PathLocal) || !optSet(callPaths, c.PathRemote):
		return at, bad("pathLocal and pathRemote must be host, srflx, prflx or relay")
	case !optSet(callProtos, c.RelayProto):
		return at, bad("relayProto must be udp, tcp or tls")
	case c.RelayProto != nil && (c.PathLocal == nil || *c.PathLocal != "relay"):
		return at, bad("relayProto is only for relay paths")
	case !intIn(c.PathChanges, maxCallCount), !intIn(c.ICEDisconnects, maxCallCount),
		!intIn(c.FreezeCount, maxCallCount), !intIn(c.TierChanges, maxCallCount),
		!intIn(c.CaptureRestarts, maxCallCount):
		return at, bad("a count is missing or out of range")
	case !intIn(c.FreezeMs, maxFreezeMs):
		return at, bad("freezeMs is missing or out of range")
	case !optInt(c.RttMs, maxRttMs):
		return at, bad("rttMs is out of range")
	case c.LossPct != nil && !inRange(*c.LossPct, 0, 100):
		return at, bad("lossPct must be 0 to 100")
	case !optSet(callTiers, c.TopTier) || !optSet(callTiers, c.LowTier):
		return at, bad("topTier and lowTier must be p180, p360, p540, p720 or p1080")
	case !optSet(callLimits, c.Limit):
		return at, bad("limit must be none, bandwidth or cpu")
	case !inSet(callNetworks, c.Network):
		return at, bad("network is not allowed")
	case !inSet(callModes, c.DataMode):
		return at, bad("dataMode is not allowed")
	}
	return at, nil
}

// uploadCall stores one call quality record. Platform and version come from
// the X-App-Version header; the device and account from the session.
func (m *Module) uploadCall(w http.ResponseWriter, r *http.Request) error {
	p := httpx.PrincipalFrom(r.Context())
	if ok, wait := m.callLim.Allow(p.DeviceID); !ok {
		w.Header().Set("Retry-After", strconv.Itoa(int(wait.Seconds())+1))
		return httpx.Err("rate_limited", "too many uploads; try again later")
	}
	raw, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxCallBody))
	if err != nil {
		return bad("request body is over 4 KiB or unreadable")
	}
	var in callIn
	if err := json.Unmarshal(raw, &in); err != nil {
		return bad("request body is not valid JSON")
	}
	plat, ver, _, ok := identity.ParseAppVersion(r.Header.Get("X-App-Version"))
	if !ok {
		return bad("X-App-Version header is missing or not valid")
	}
	switch plat {
	case "ios":
		plat = "iphone"
	case "macos":
		plat = "mac"
	}
	now := m.d.Now()
	at, err := in.validate(now)
	if err != nil {
		return err
	}
	_, err = m.d.DB.Exec(r.Context(),
		`insert into call_records (device_id, account_id, platform, app_version, received_at, started_at, role, video,
			outcome, end_reason, setup_ms, duration_s, path_local, path_remote, relay_proto, path_changes, ice_disconnects,
			rtt_ms, loss_pct, freeze_count, freeze_ms, tier_changes, capture_restarts, top_tier, low_tier, send_limit,
			network, data_mode)
		 values ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15,$16,$17,$18,$19,$20,$21,$22,$23,$24,$25,$26,$27,$28)`,
		p.DeviceID, p.AccountID, plat, ver, now, at, *in.Role, *in.Video,
		*in.Outcome, *in.EndReason, in.SetupMs, *in.DurationS, in.PathLocal, in.PathRemote, in.RelayProto,
		*in.PathChanges, *in.ICEDisconnects, in.RttMs, in.LossPct, *in.FreezeCount, *in.FreezeMs, *in.TierChanges,
		*in.CaptureRestarts, in.TopTier, in.LowTier, in.Limit, *in.Network, *in.DataMode)
	if err != nil {
		return err
	}
	m.d.Log.Info("diagnostics call", "dev", core.ShortID(p.DeviceID))
	w.WriteHeader(http.StatusNoContent)
	return nil
}
