package httpx

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"strconv"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/core"
	"github.com/drag0n-flyer/myApp/server/internal/ratelimit"
)

// HandlerFunc is an HTTP handler that reports failure by returning an error.
// An *Error is sent to the client as is; any other error becomes a 500
// "internal"; its text is neither sent nor logged.
type HandlerFunc func(w http.ResponseWriter, r *http.Request) error

// Router maps Go 1.22 ServeMux patterns to HandlerFuncs.
type Router struct {
	mux      *http.ServeMux
	verifier core.SessionVerifier
	log      *slog.Logger
	// bodyTimeout is how long a request body may stay silent; bodyCeiling is
	// the most time it may take in all (ordinary routes).
	bodyTimeout time.Duration
	bodyCeiling time.Duration
}

// BodyTimeout is how long the body of a request may go without a byte arriving
// before it is cut off with 408. BodyCeiling is the most time an ordinary
// (JSON) body may take in all, so a trickle cannot hold a connection. Routes
// that carry big bodies use AuthedBodyCeiling; routes that stay open
// (WebSocket) use AuthedStream.
const (
	BodyTimeout = 30 * time.Second
	BodyCeiling = 5 * time.Minute
)

// noBodyTimeout marks a route that gets no body read deadline.
const noBodyTimeout time.Duration = -1

// NewRouter returns a Router whose Authed routes check tokens with v.
// A nil log discards logs.
func NewRouter(v core.SessionVerifier, log *slog.Logger) *Router {
	if log == nil {
		log = slog.New(slog.DiscardHandler)
	}
	rt := &Router{mux: http.NewServeMux(), verifier: v, log: log, bodyTimeout: BodyTimeout, bodyCeiling: BodyCeiling}
	// Anything no pattern matches gets the error envelope, not plain text.
	rt.Public("/", func(http.ResponseWriter, *http.Request) error { return Err("not_found", "no such endpoint") })
	return rt
}

// Public registers a route that needs no session.
func (rt *Router) Public(pattern string, h HandlerFunc) {
	rt.route(pattern, 0, h)
}

// route registers h. ceiling is the most time the body may take: 0 means the
// router's default, noBodyTimeout means no body deadline at all.
func (rt *Router) route(pattern string, ceiling time.Duration, h HandlerFunc) {
	rt.mux.HandleFunc(pattern, func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		c := ceiling
		if c == 0 {
			c = rt.bodyCeiling
		}
		var body *deadlineBody
		r, body = limitBodyTime(w, r, rt.bodyTimeout, c)
		rec := &statusRecorder{ResponseWriter: w}
		acc := &accessInfo{}
		r = r.WithContext(context.WithValue(r.Context(), accessKey{}, acc))
		if err := h(rec, r); err != nil {
			if body != nil && body.timedOut {
				err = Err("request_timeout", "request body was too slow")
			}
			rt.fail(rec, r, err, acc)
		}
		rt.logAccess(r, rec, acc, start)
	})
}

// Authed registers a route that needs a valid session token; the handler can
// read the caller with PrincipalFrom.
func (rt *Router) Authed(pattern string, h HandlerFunc) {
	rt.Public(pattern, authenticate(rt.verifier, h))
}

// AuthedBodyCeiling is Authed with its own ceiling on the time the body may
// take in all, for routes that take a large body, such as an attachment upload
// on a slow connection. The idle limit still applies.
func (rt *Router) AuthedBodyCeiling(pattern string, ceiling time.Duration, h HandlerFunc) {
	rt.route(pattern, ceiling, authenticate(rt.verifier, h))
}

// AuthedStream is Authed with no body read deadline, for connections that stay
// open, such as the WebSocket.
func (rt *Router) AuthedStream(pattern string, h HandlerFunc) {
	rt.route(pattern, noBodyTimeout, authenticate(rt.verifier, h))
}

// limitBodyTime bounds the reading of the request body: it may go idle for at
// most idle, and take at most ceiling in all, so a client cannot hold the
// connection by stalling or trickling. The read deadline moves forward with
// every read that returns data and is cleared when the body ends (a failed
// read keeps it, so the server cannot wait on the rest). A request without a
// body is left alone: its handler may run or stream for a long time, and an
// expired read deadline would cancel its context.
func limitBodyTime(w http.ResponseWriter, r *http.Request, idle, ceiling time.Duration) (*http.Request, *deadlineBody) {
	if ceiling < 0 || idle <= 0 || r.Body == nil || r.Body == http.NoBody || r.ContentLength == 0 {
		return r, nil
	}
	b := &deadlineBody{ReadCloser: r.Body, rc: http.NewResponseController(w), idle: idle, hard: time.Now().Add(ceiling)}
	if err := b.extend(); err != nil {
		return r, nil // not a real connection (tests, wrappers)
	}
	r.Body = b
	return r, b
}

type deadlineBody struct {
	io.ReadCloser
	rc       *http.ResponseController
	idle     time.Duration
	hard     time.Time
	clear    bool
	timedOut bool
}

func (b *deadlineBody) extend() error {
	d := time.Now().Add(b.idle)
	if d.After(b.hard) {
		d = b.hard
	}
	return b.rc.SetReadDeadline(d)
}

func (b *deadlineBody) Read(p []byte) (int, error) {
	n, err := b.ReadCloser.Read(p)
	switch {
	case err == io.EOF && !b.clear:
		b.clear = true
		_ = b.rc.SetReadDeadline(time.Time{})
	case errors.Is(err, os.ErrDeadlineExceeded):
		b.timedOut = true
	case err == nil && n > 0 && !b.clear:
		_ = b.extend()
	}
	return n, err
}

// ServeHTTP implements http.Handler.
func (rt *Router) ServeHTTP(w http.ResponseWriter, r *http.Request) { rt.mux.ServeHTTP(w, r) }

func (rt *Router) fail(w http.ResponseWriter, r *http.Request, err error, acc *accessInfo) {
	var e *Error
	if errors.Is(err, core.ErrSuspended) {
		err = Err("account_suspended", "this account is suspended")
	}
	if !errors.As(err, &e) {
		// Error text can carry client IPs or URLs with tokens (section 8), so
		// log only the route pattern and the error's Go type.
		rt.log.Error("request failed", "route", r.Pattern, "errType", fmt.Sprintf("%T", err), "status", http.StatusInternalServerError)
		e = Err("internal", "internal error")
	}
	acc.code = e.Code
	writeError(w, e)
}

// Limited wraps h with a rate limit. key picks the bucket for a request. A
// denied request gets 429 rate_limited with Retry-After in whole seconds,
// rounded up.
func Limited(l *ratelimit.Limiter, key func(*http.Request) string, h HandlerFunc) HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) error {
		if ok, retry := l.Allow(key(r)); !ok {
			secs := max(1, int((retry+time.Second-1)/time.Second))
			w.Header().Set("Retry-After", strconv.Itoa(secs))
			return Err("rate_limited", "too many requests")
		}
		return h(w, r)
	}
}
