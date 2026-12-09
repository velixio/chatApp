// Package realtime is lane C: the WebSocket hub and the Notifier.
package realtime

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"strconv"
	"sync"
	"time"

	"github.com/coder/websocket"
	"github.com/drag0n-flyer/myApp/server/internal/core"
	"github.com/drag0n-flyer/myApp/server/internal/httpx"
	"github.com/jackc/pgx/v5"
)

// FrameHandler handles one client frame. A non-nil reply is sent back to the
// sender; a non-nil error is reported to it.
type FrameHandler func(ctx context.Context, from core.Principal, data json.RawMessage) (reply any, err error)

// FrameRouter lets other modules (calls) take part in the WebSocket protocol.
type FrameRouter interface {
	// HandleFrame registers h for frames of frameType.
	HandleFrame(frameType string, h FrameHandler)
	// Send writes a frame to a connected device and reports whether it was connected.
	Send(deviceID string, frameType string, data any) bool
	// TrySend is Send for signals that may be lost: a full buffer drops the
	// frame and, unlike Send, leaves the connection open.
	TrySend(deviceID string, frameType string, data any) bool
}

// Module is the realtime module. It is the server's core.Notifier and
// core.Disconnector.
type Module struct {
	d         core.Deps
	hub       *hub
	pingEvery time.Duration

	mu       sync.RWMutex
	handlers map[string]FrameHandler

	bg      sync.WaitGroup // detached push sends, drained by WaitBackground
	pushSem chan struct{}  // bounds concurrent push sends
}

// revokedCode is the close code for a revoked or deleted device (spec section 7.3).
const revokedCode = 4003

// suspendedCode closes a connection of a suspended account.
const suspendedCode = 4004

const (
	pushTimeout     = 10 * time.Second // one push send, as the gateway client's own limit
	maxPushesActive = 256
)

var (
	_ core.Notifier     = (*Module)(nil)
	_ core.Disconnector = (*Module)(nil)
	_ FrameRouter       = (*Module)(nil)
)

// New returns the realtime module.
func New(d core.Deps) *Module {
	return &Module{d: d, hub: newHub(), pingEvery: 25 * time.Second, handlers: map[string]FrameHandler{}, pushSem: make(chan struct{}, maxPushesActive)}
}

// Run blocks until ctx is done, then closes every live socket (http.Server's
// Shutdown does not wait for hijacked connections) and refuses new ones.
func (m *Module) Run(ctx context.Context) {
	<-ctx.Done()
	m.hub.closeAll(int(websocket.StatusGoingAway), "server shutting down")
}

// Notify delivers ev over the device's WebSocket, or by push when offline.
func (m *Module) Notify(ctx context.Context, deviceID string, ev core.Event) {
	if m.Send(deviceID, ev.Type, ev.Data) {
		return
	}
	if ev.Push == core.PushNone {
		return
	}
	// The push goes out on its own goroutine: a gateway that is slow or down
	// must not hold up the request that produced the event (a message post
	// would otherwise wait up to the push timeout for every offline device).
	// The request's values are kept but its cancellation is not.
	select {
	case m.pushSem <- struct{}{}:
	default:
		m.d.Log.Warn("push dropped: too many in flight", "kind", int(ev.Push))
		return
	}
	pctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), pushTimeout)
	m.bg.Add(1)
	go func() {
		defer m.bg.Done()
		defer cancel()
		defer func() { <-m.pushSem }()
		if err := m.d.Push.Push(pctx, deviceID, ev.Push, ev.PushPayload); err != nil {
			m.d.Log.Warn("push failed", "kind", int(ev.Push))
		}
	}()
}

// WaitBackground waits for push sends started by Notify. App calls it at
// shutdown, with a timeout.
func (m *Module) WaitBackground() { m.bg.Wait() }

// Disconnect closes the device's live WebSocket.
func (m *Module) Disconnect(deviceID string, code int, reason string) {
	if c := m.hub.get(deviceID); c != nil {
		c.close(code, reason)
	}
}

// Routes registers the WebSocket endpoint.
func (m *Module) Routes(r *httpx.Router) { r.AuthedStream("GET /v1/ws", m.serveWS) }

// HandleFrame registers h for frames of frameType.
func (m *Module) HandleFrame(frameType string, h FrameHandler) {
	m.mu.Lock()
	m.handlers[frameType] = h
	m.mu.Unlock()
}

// Send writes a frame to a connected device. It reports false when the device
// is offline or its buffer overflowed.
func (m *Module) Send(deviceID string, frameType string, data any) bool {
	c := m.hub.get(deviceID)
	if c == nil {
		return false
	}
	b, err := encodeFrame(frameType, "", data)
	if err != nil {
		return false
	}
	return c.enqueue(b)
}

// TrySend writes a frame to a connected device without ever closing its
// connection. It reports false when the device is offline or its buffer is
// full (the frame is dropped).
func (m *Module) TrySend(deviceID string, frameType string, data any) bool {
	c := m.hub.get(deviceID)
	if c == nil {
		return false
	}
	b, err := encodeFrame(frameType, "", data)
	if err != nil {
		return false
	}
	return c.tryEnqueue(b)
}

func (m *Module) serveWS(w http.ResponseWriter, r *http.Request) error {
	p := httpx.PrincipalFrom(r.Context())
	ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{CompressionMode: websocket.CompressionContextTakeover})
	if err != nil {
		return nil // Accept already wrote the HTTP error
	}
	ws.SetReadLimit(maxFrameBytes)
	// ctx drives the socket I/O and must outlive close() so the close
	// handshake can finish; hctx is what handlers get and is cancelled the
	// moment the connection is closed.
	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()
	hctx, hcancel := context.WithCancel(ctx)
	defer hcancel()
	c := &conn{ws: ws, dev: p.DeviceID, send: make(chan []byte, sendBuffer), done: make(chan struct{}), hub: m.hub, cancel: hcancel}
	if !m.hub.add(c) {
		ws.Close(websocket.StatusGoingAway, "server shutting down")
		return nil
	}
	connectedAt := time.Now()
	dev8 := core.ShortID(p.DeviceID)
	m.d.Log.Info("ws connected", "acct", core.ShortID(p.AccountID), "dev", dev8)
	go c.writeLoop(ctx)
	go c.pingLoop(ctx, m.pingEvery)
	// A revoke that ran between the token check and hub.add found no socket to
	// close. Now that the socket is registered, any later revoke will find it,
	// so one more check closes the gap.
	if _, err := m.d.Directory.AccountOf(ctx, p.DeviceID); errors.Is(err, core.ErrNotFound) {
		c.close(revokedCode, "revoked")
	}
	// The same gap exists for a suspension that ran after the token check.
	var suspended bool
	if err := m.d.DB.QueryRow(ctx,
		`select a.suspended_at is not null from devices d join accounts a on a.id = d.account_id where d.id = $1`,
		p.DeviceID).Scan(&suspended); errors.Is(err, pgx.ErrNoRows) {
		// The device vanished: the revoke check above has closed the socket.
	} else if err != nil {
		// Fail closed: the client reconnects and Verify checks it again.
		c.close(int(websocket.StatusTryAgainLater), "try again")
	} else if suspended {
		c.close(suspendedCode, "suspended")
	}
	defer func() {
		c.once.Do(func() { close(c.done); c.hub.remove(c) })
		ws.CloseNow()
	}()
	for {
		// After close() the loop keeps reading so the close handshake can
		// finish, but dispatch drops every frame.
		_, b, err := ws.Read(ctx)
		if err != nil {
			reason := "read_error"
			if r := c.reason.Load(); r != nil {
				reason = "server_closed: " + *r
			} else if cs := websocket.CloseStatus(err); cs != -1 {
				reason = "client_closed " + strconv.Itoa(int(cs))
			} else if errors.Is(err, context.Canceled) {
				reason = "canceled"
			}
			m.d.Log.Info("ws disconnected", "dev", dev8, "duration_ms", time.Since(connectedAt).Milliseconds(), "reason", reason)
			return nil
		}
		m.dispatch(hctx, c, p, b)
	}
}

func (m *Module) dispatch(ctx context.Context, c *conn, p core.Principal, b []byte) {
	select {
	case <-c.done:
		return // closed (revoked or replaced): never run handlers
	default:
	}
	typ, id, data, err := decodeFrame(b)
	if err != nil {
		m.logFrame("?", c.dev, "bad_request")
		m.reply(c, "error", id, map[string]string{"code": "bad_request"})
		return
	}
	m.mu.RLock()
	h := m.handlers[typ]
	m.mu.RUnlock()
	if h == nil {
		m.logFrame("unknown", c.dev, "bad_request")
		m.reply(c, "error", id, map[string]string{"code": "bad_request"})
		return
	}
	out, err := h(ctx, p, data)
	if err != nil {
		code := "internal"
		var he *httpx.Error
		if errors.As(err, &he) {
			code = he.Code
		} else {
			// Never the error text (section 8): the route and the type tell
			// an operator where to look.
			m.d.Log.Error("frame handler failed", "frame", typ, "errType", fmt.Sprintf("%T", err))
		}
		m.logFrame(typ, c.dev, code)
		m.reply(c, "error", id, map[string]string{"code": code})
		return
	}
	m.logFrame(typ, c.dev, "ok")
	if id == "" {
		return // nothing to acknowledge
	}
	if out == nil {
		out = struct{}{}
	}
	m.reply(c, "ack", id, out)
}

func (m *Module) reply(c *conn, typ, id string, data any) {
	if b, err := encodeFrame(typ, id, data); err == nil {
		c.enqueue(b)
	}
}

// logFrame records one incoming frame: its type and result, never its data. Successes are Debug.
// Calls log their own detail; call.signal is frequent, so it logs at Debug.
func (m *Module) logFrame(typ, dev, result string) {
	// Successful frames are frequent (typing, call signals) and the call module logs call
	// frames itself, so only failures are logged at Info.
	lvl := slog.LevelInfo
	if result == "ok" {
		lvl = slog.LevelDebug
	}
	m.d.Log.Log(context.Background(), lvl, "ws frame", "dev", core.ShortID(dev), "frame", typ, "result", result)
}
