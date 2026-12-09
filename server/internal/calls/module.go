// Package calls is lane C: the call state machine and signaling.
package calls

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/core"
	"github.com/drag0n-flyer/myApp/server/internal/httpx"
	"github.com/drag0n-flyer/myApp/server/internal/ratelimit"
	"github.com/drag0n-flyer/myApp/server/internal/realtime"
)

var uuidRE = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)

const (
	endedKeep    = 60 * time.Second // an ended call stays visible to call.status
	answeredKeep = 4 * time.Hour    // an answered call is forgotten after this
	pushTimeout  = 10 * time.Second
	maxIDLen     = 128

	// Invite limits, to stop one socket flooding a person or the server with
	// rings and pushes: per calling device, and per (caller, callee) account
	// pair, each per minute.
	invitesPerDevicePerMinute = 10
	invitesPerPairPerMinute   = 4
	// maxRingPushes bounds ring pushes in flight; extra ones are dropped.
	maxRingPushes = 64
)

// entry is a call plus the facts the machine does not hold.
type entry struct {
	call *Call
	// blocked means the callee had blocked the caller: nothing rang and the
	// callee's devices must not see or act on the call.
	blocked bool
	// ringingFrom holds the callee devices whose "ringing" notice was already
	// seen, so each forwards at most once. It lives and dies with the entry
	// (gone when the call is forgotten) and is never logged.
	ringingFrom map[string]bool
}

// Module is the calls module.
type Module struct {
	d      core.Deps
	frames realtime.FrameRouter

	mu    sync.Mutex
	calls map[string]*entry

	bg sync.WaitGroup // detached ring pushes, drained by WaitBackground

	inviteDevice *ratelimit.Limiter // call.invite per calling device
	invitePair   *ratelimit.Limiter // call.invite per caller and callee account
	pushSem      chan struct{}      // bounds concurrent ring pushes
}

// WaitBackground waits for ring pushes still being sent. App calls it at
// shutdown, with a timeout.
func (m *Module) WaitBackground() { m.bg.Wait() }

// New returns the calls module, which registers its frames on frames.
func New(d core.Deps, frames realtime.FrameRouter) *Module {
	m := &Module{d: d, frames: frames, calls: map[string]*entry{},
		inviteDevice: ratelimit.New(invitesPerDevicePerMinute, time.Minute, d.Now),
		invitePair:   ratelimit.New(invitesPerPairPerMinute, time.Minute, d.Now),
		pushSem:      make(chan struct{}, maxRingPushes)}
	frames.HandleFrame("call.invite", m.invite)
	frames.HandleFrame("call.answer", m.answer)
	frames.HandleFrame("call.signal", m.signal)
	frames.HandleFrame("call.decline", m.decline)
	frames.HandleFrame("call.hangup", m.hangup)
	frames.HandleFrame("call.status", m.status)
	frames.HandleFrame("call.ringing", m.ringing)
	return m
}

// Run ends unanswered calls, once a second, and forgets old ones, until ctx
// is cancelled.
func (m *Module) Run(ctx context.Context) {
	t := time.NewTicker(time.Second)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			m.tick(ctx)
		}
	}
}

// tick times out ringing calls and drops expired ones. Directory lookups run
// outside the lock; the call is re-checked under it before it is ended.
func (m *Module) tick(ctx context.Context) {
	now := m.d.Now()
	type due struct {
		id string
		e  *entry
	}
	var dues []due
	m.mu.Lock()
	for id, e := range m.calls {
		switch {
		case expired(e.call, now):
			delete(m.calls, id)
		case e.call.State == Ringing && now.Sub(e.call.Started) >= ringTimeout:
			dues = append(dues, due{id, e})
		}
	}
	m.mu.Unlock()
	for _, du := range dues {
		devs, err := m.d.Directory.DeviceIDs(ctx, du.e.call.CalleeAccount)
		if err != nil {
			continue // retried next second
		}
		m.mu.Lock()
		if m.calls[du.id] == du.e && du.e.call.State == Ringing {
			targets, delivered := m.deliver(ctx, du.e, du.e.call.Tick(devs, m.d.Now()))
			m.logCall(slog.LevelInfo, "timeout", du.e.call, du.e.call.CallerDevice,
				"target_devices", targets, "delivered", delivered, "ring_push_sent", false)
		}
		m.mu.Unlock()
	}
}

func expired(c *Call, now time.Time) bool {
	switch c.State {
	case Ended:
		return now.Sub(c.Changed) >= endedKeep
	case Answered:
		return now.Sub(c.Changed) >= answeredKeep
	}
	return false
}

type frameData struct {
	CallID  string      `json:"callID"`
	To      string      `json:"to"`
	Video   bool        `json:"video"`
	Payload httpx.Bytes `json:"payload"`
}

func decode(data json.RawMessage) (frameData, error) {
	var f frameData
	if err := json.Unmarshal(data, &f); err != nil || f.CallID == "" || len(f.CallID) > maxIDLen {
		return f, httpx.Err("bad_request", "bad call frame")
	}
	return f, nil
}

func (m *Module) invite(ctx context.Context, from core.Principal, data json.RawMessage) (any, error) {
	f, err := decode(data)
	if err != nil {
		return nil, err
	}
	if m.d.Config.TURNSecret == "" {
		return nil, httpx.Err("calls_disabled", "calls are not available")
	}
	if !uuidRE.MatchString(f.To) || strings.EqualFold(f.To, from.AccountID) || len(f.Payload) == 0 {
		return nil, httpx.Err("bad_request", "bad call invite")
	}
	f.To = strings.ToLower(f.To)
	// A repeat of a known call ID is refused below and must not use up the
	// caller's allowance.
	m.mu.Lock()
	_, dup := m.calls[f.CallID]
	m.mu.Unlock()
	if dup {
		return nil, httpx.Err("bad_request", "duplicate callID")
	}
	if ok, _ := m.inviteDevice.Allow(from.DeviceID); !ok {
		return nil, httpx.Err("rate_limited", "too many calls; try again later")
	}
	if ok, _ := m.invitePair.Allow(strings.ToLower(from.AccountID) + "/" + f.To); !ok {
		m.inviteDevice.Refund(from.DeviceID, 1)
		return nil, httpx.Err("rate_limited", "too many calls; try again later")
	}
	devs, err := m.d.Directory.DeviceIDs(ctx, f.To)
	if err != nil {
		return nil, err
	}
	// Only active devices ring: one not seen for 30 days is stale.
	devs, err = m.activeOnly(ctx, devs)
	if err != nil {
		return nil, err
	}
	blocked, err := m.d.Blocks.IsBlocked(ctx, f.To, from.AccountID)
	if err != nil {
		return nil, err
	}
	now := m.d.Now()
	m.mu.Lock()
	defer m.mu.Unlock()
	if _, dup := m.calls[f.CallID]; dup {
		return nil, httpx.Err("bad_request", "duplicate callID")
	}
	c := &Call{ID: f.CallID, CallerAccount: from.AccountID, CallerDevice: from.DeviceID,
		CalleeAccount: f.To, Video: f.Video, State: Ringing, Started: now, Changed: now}
	m.calls[f.CallID] = &entry{call: c, blocked: blocked}
	if blocked {
		m.logCall(slog.LevelInfo, "invite", c, from.DeviceID, "video", c.Video,
			"target_devices", 0, "delivered", 0, "ring_push_sent", false)
		return nil, nil // the caller learns only by the timeout
	}
	ring := map[string]any{"callID": c.ID, "fromAccountID": c.CallerAccount,
		"fromDeviceID": c.CallerDevice, "video": c.Video, "payload": httpx.Bytes(f.Payload)}
	targets, delivered, pushed := 0, 0, 0
	for _, dev := range slices.Compact(slices.Clone(devs)) {
		targets++
		if m.frames.Send(dev, "call.ring", ring) {
			delivered++
		} else {
			pushed++
			m.pushRing(dev, f.Payload)
		}
	}
	m.logCall(slog.LevelInfo, "invite", c, from.DeviceID, "video", c.Video,
		"target_devices", targets, "delivered", delivered, "ring_push_sent", pushed > 0)
	return nil, nil
}

// pushRing sends the PushCall push off the caller's goroutine: frame handlers
// run in the WebSocket read loop and a push can take seconds.
func (m *Module) pushRing(dev string, payload []byte) {
	select {
	case m.pushSem <- struct{}{}:
	default:
		m.d.Log.Warn("push dropped: too many in flight", "kind", int(core.PushCall))
		return
	}
	m.bg.Add(1)
	go func() {
		defer m.bg.Done()
		defer func() { <-m.pushSem }()
		ctx, cancel := context.WithTimeout(context.Background(), pushTimeout)
		defer cancel()
		if err := m.d.Push.Push(ctx, dev, core.PushCall, payload); err != nil {
			m.d.Log.Warn("call push failed")
		}
	}()
}

// op looks up the call, checks the caller may touch it, and runs fn with the
// callee's current devices. Anything that is not the caller's device or an
// account device of the callee gets not_found. Directory lookups happen
// outside m.mu (a slow database must not stall other calls); the entry is
// looked up again under the lock before anything changes.
func (m *Module) op(ctx context.Context, action string, from core.Principal, data json.RawMessage,
	fn func(e *entry, devs []string, now time.Time) ([]Output, error)) (any, error) {
	f, err := decode(data)
	if err != nil {
		return nil, err
	}
	notFound := httpx.Err("not_found", "no such call")

	m.mu.Lock()
	e := m.lookup(f.CallID, m.d.Now())
	if e == nil || !m.mayAct(e, from) {
		m.mu.Unlock()
		m.d.Log.Info("call "+action, "call", core.ShortID(f.CallID), "from_dev", core.ShortID(from.DeviceID), "result", "not_found")
		return nil, notFound
	}
	calleeAccount, callerDevice, answered := e.call.CalleeAccount, e.call.CallerDevice, e.call.State == Answered
	m.mu.Unlock()

	devs, err := m.d.Directory.DeviceIDs(ctx, calleeAccount)
	if err != nil {
		return nil, err
	}
	callerGone := false
	if answered {
		if _, err := m.d.Directory.AccountOf(ctx, callerDevice); errors.Is(err, core.ErrNotFound) {
			callerGone = true
		}
	}

	m.mu.Lock()
	defer m.mu.Unlock()
	now := m.d.Now()
	if m.lookup(f.CallID, now) != e {
		return nil, notFound // forgotten while we looked
	}
	if m.reap(ctx, e, devs, callerGone, now) {
		m.logCall(slog.LevelInfo, action, e.call, from.DeviceID, "result", "bad_request", "note", "peer device revoked")
		return nil, httpx.Err("bad_request", "call is no longer active")
	}
	before := e.call.State
	outs, err := fn(e, devs, now)
	switch {
	case errors.Is(err, ErrNotParticipant):
		m.logCall(slog.LevelInfo, action, e.call, from.DeviceID, "result", "not_found")
		return nil, notFound
	case errors.Is(err, ErrWrongState):
		m.logCall(slog.LevelInfo, action, e.call, from.DeviceID, "result", "bad_request", "note", "wrong state")
		return nil, httpx.Err("bad_request", "call is not in a state that allows this")
	case err != nil:
		return nil, err
	}
	targets, delivered := m.deliver(ctx, e, outs)
	lvl := slog.LevelInfo
	if action == "signal" {
		lvl = slog.LevelDebug
	}
	m.logCall(lvl, action, e.call, from.DeviceID, "was", before.String(), "result", "ok",
		"target_devices", targets, "delivered", delivered, "ring_push_sent", false)
	return nil, nil
}

// reap ends an answered call as failed when either connected device has been
// revoked, so a dead device never keeps receiving signals. It reports whether
// it ended the call. Call it with m.mu held; it does no I/O but Send.
func (m *Module) reap(ctx context.Context, e *entry, devs []string, callerGone bool, now time.Time) bool {
	c := e.call
	if c.State != Answered {
		return false
	}
	if !callerGone && slices.Contains(devs, c.AnsweredBy) {
		return false
	}
	m.deliver(ctx, e, c.end(ReasonFailed, devs, now))
	m.logCall(slog.LevelInfo, "ended", c, c.AnsweredBy, "note", "device revoked")
	return true
}

func (m *Module) lookup(id string, now time.Time) *entry {
	e := m.calls[id]
	if e != nil && expired(e.call, now) {
		delete(m.calls, id)
		return nil
	}
	return e
}

func (m *Module) mayAct(e *entry, from core.Principal) bool {
	c := e.call
	if from.DeviceID == c.CallerDevice && from.AccountID == c.CallerAccount {
		return true
	}
	return !e.blocked && from.AccountID == c.CalleeAccount
}

// deliver sends the machine's outputs. A blocked call's outputs go to the
// caller only.
func (m *Module) deliver(_ context.Context, e *entry, outs []Output) (targets, delivered int) {
	for _, o := range outs {
		for _, dev := range o.To {
			if e.blocked && dev != e.call.CallerDevice {
				continue
			}
			targets++
			if m.frames.Send(dev, o.Type, wirePayload(o.Data)) {
				delivered++
			}
		}
	}
	return targets, delivered
}

// logCall writes one call line. It holds only short IDs, counts and states:
// never the payload, the SDP or any key material.
func (m *Module) logCall(level slog.Level, action string, c *Call, fromDev string, attrs ...any) {
	base := []any{"call", core.ShortID(c.ID), "from_dev", core.ShortID(fromDev), "state", c.State.String()}
	if c.State == Ended {
		base = append(base, "reason", c.Reason)
	}
	m.d.Log.Log(context.Background(), level, "call "+action, append(base, attrs...)...)
}

func (m *Module) answer(ctx context.Context, from core.Principal, data json.RawMessage) (any, error) {
	f, err := decode(data)
	if err != nil {
		return nil, err
	}
	return m.op(ctx, "answer", from, data, func(e *entry, devs []string, now time.Time) ([]Output, error) {
		return e.call.Answer(from.DeviceID, devs, f.Payload, now)
	})
}

func (m *Module) signal(ctx context.Context, from core.Principal, data json.RawMessage) (any, error) {
	f, err := decode(data)
	if err != nil {
		return nil, err
	}
	return m.op(ctx, "signal", from, data, func(e *entry, devs []string, _ time.Time) ([]Output, error) {
		return e.call.Signal(from.DeviceID, devs, f.Payload)
	})
}

func (m *Module) decline(ctx context.Context, from core.Principal, data json.RawMessage) (any, error) {
	return m.op(ctx, "decline", from, data, func(e *entry, devs []string, now time.Time) ([]Output, error) {
		return e.call.Decline(from.DeviceID, devs, now)
	})
}

func (m *Module) hangup(ctx context.Context, from core.Principal, data json.RawMessage) (any, error) {
	return m.op(ctx, "hangup", from, data, func(e *entry, devs []string, now time.Time) ([]Output, error) {
		return e.call.Hangup(from.DeviceID, devs, now)
	})
}

// ringing relays "a callee device is ringing" to the caller's device. It is a
// notice, not a state: it changes nothing on the call. Every case where
// nothing is forwarded (unknown call, not the callee's device, blocked, no
// longer ringing, already sent by this device) gets the same success reply,
// so the sender learns nothing about calls it is not part of.
func (m *Module) ringing(_ context.Context, from core.Principal, data json.RawMessage) (any, error) {
	f, err := decode(data)
	if err != nil {
		return nil, err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	now := m.d.Now()
	e := m.lookup(f.CallID, now)
	if e == nil || e.blocked || from.AccountID != e.call.CalleeAccount ||
		e.call.State != Ringing || e.call.timedOut(now) || e.ringingFrom[from.DeviceID] {
		return nil, nil
	}
	// Marked only once delivered: an offline caller device leaves the callee
	// device free to try again, and at most one notice is ever delivered.
	delivered := m.frames.Send(e.call.CallerDevice, "call.ringing", map[string]any{"callID": e.call.ID})
	if delivered {
		if e.ringingFrom == nil {
			e.ringingFrom = map[string]bool{}
		}
		e.ringingFrom[from.DeviceID] = true
	}
	m.logCall(slog.LevelInfo, "ringing", e.call, from.DeviceID, "result", "ok", "delivered", delivered)
	return nil, nil
}

func (m *Module) status(_ context.Context, from core.Principal, data json.RawMessage) (any, error) {
	f, err := decode(data)
	if err != nil {
		return nil, err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	e := m.lookup(f.CallID, m.d.Now())
	if e == nil || !m.mayAct(e, from) {
		m.d.Log.Info("call status", "call", core.ShortID(f.CallID), "from_dev", core.ShortID(from.DeviceID), "result", "not_found")
		return nil, httpx.Err("not_found", "no such call")
	}
	m.logCall(slog.LevelInfo, "status", e.call, from.DeviceID, "result", "ok")
	out := map[string]any{"state": e.call.State.String()}
	if e.call.State == Ended {
		out["reason"] = e.call.Reason
	}
	return out, nil
}

// wirePayload returns data with a []byte payload replaced by httpx.Bytes, so it
// goes out as base64url without padding like every client-facing binary field.
func wirePayload(data any) any {
	m, ok := data.(map[string]any)
	if !ok {
		return data
	}
	p, ok := m["payload"].([]byte)
	if !ok {
		return data
	}
	out := make(map[string]any, len(m))
	for k, v := range m {
		out[k] = v
	}
	out["payload"] = httpx.Bytes(p)
	return out
}

// activeWindow is how long a device may go unseen and still ring.
const activeWindow = 30 * 24 * time.Hour

// activeOnly keeps the devices seen within activeWindow.
func (m *Module) activeOnly(ctx context.Context, devs []string) ([]string, error) {
	if len(devs) == 0 {
		return devs, nil
	}
	rows, err := m.d.DB.Query(ctx, `select id::text from devices where id = any($1::uuid[]) and last_seen_at > $2`,
		devs, m.d.Now().Add(-activeWindow))
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	live := map[string]bool{}
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		live[id] = true
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	out := make([]string, 0, len(devs))
	for _, d := range devs {
		if live[d] {
			out = append(out, d)
		}
	}
	return out, nil
}
