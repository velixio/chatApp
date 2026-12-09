package httpx

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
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
	// bodyTimeout is the read deadline for the body of an ordinary route.
	bodyTimeout time.Duration
}

// BodyTimeout is how long a client has to send the whole body of an ordinary
// (JSON) request. Routes that carry big bodies use AuthedBodyTimeout; routes
// that stay open (WebSocket) use AuthedStream.
const BodyTimeout = 30 * time.Second

// noBodyTimeout marks a route that gets no body read deadline.
const noBodyTimeout time.Duration = -1

// NewRouter returns a Router whose Authed routes check tokens with v.
// A nil log discards logs.
func NewRouter(v core.SessionVerifier, log *slog.Logger) *Router {
	if log == nil {
		log = slog.New(slog.DiscardHandler)
	}
	rt := &Router{mux: http.NewServeMux(), verifier: v, log: log, bodyTimeout: BodyTimeout}
	// Anything no pattern matches gets the error envelope, not plain text.
	rt.Public("/", func(http.ResponseWriter, *http.Request) error { return Err("not_found", "no such endpoint") })
	return rt
}

// Public registers a route that needs no session.
func (rt *Router) Public(pattern string, h HandlerFunc) {
	rt.route(pattern, 0, h)
}

// route registers h. timeout is the body read deadline: 0 means the router's
// default, noBodyTimeout means none.
func (rt *Router) route(pattern string, timeout time.Duration, h HandlerFunc) {
	rt.mux.HandleFunc(pattern, func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		d := timeout
		if d == 0 {
			d = rt.bodyTimeout
		}
		r = limitBodyTime(w, r, d)
		rec := &statusRecorder{ResponseWriter: w}
		acc := &accessInfo{}
		r = r.WithContext(context.WithValue(r.Context(), accessKey{}, acc))
		if err := h(rec, r); err != nil {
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

// AuthedBodyTimeout is Authed with its own body read deadline d, for routes
// that take a large body, such as an attachment upload on a slow connection.
func (rt *Router) AuthedBodyTimeout(pattern string, d time.Duration, h HandlerFunc) {
	rt.route(pattern, d, authenticate(rt.verifier, h))
}

// AuthedStream is Authed with no body read deadline, for connections that stay
// open, such as the WebSocket.
func (rt *Router) AuthedStream(pattern string, h HandlerFunc) {
	rt.route(pattern, noBodyTimeout, authenticate(rt.verifier, h))
}

// limitBodyTime sets a read deadline of d on the connection while the request
// body is being read, so a client cannot hold the connection by trickling it.
// The deadline is cleared when the body ends (a failed read keeps it, so the server cannot wait on the rest). A request without a
// body is left alone: its handler may run or stream for a long time, and an
// expired read deadline would cancel its context.
func limitBodyTime(w http.ResponseWriter, r *http.Request, d time.Duration) *http.Request {
	if d <= 0 || r.Body == nil || r.Body == http.NoBody || r.ContentLength == 0 {
		return r
	}
	rc := http.NewResponseController(w)
	if err := rc.SetReadDeadline(time.Now().Add(d)); err != nil {
		return r // not a real connection (tests, wrappers)
	}
	r.Body = &deadlineBody{ReadCloser: r.Body, rc: rc}
	return r
}

type deadlineBody struct {
	io.ReadCloser
	rc    *http.ResponseController
	clear bool
}

func (b *deadlineBody) Read(p []byte) (int, error) {
	n, err := b.ReadCloser.Read(p)
	if err == io.EOF && !b.clear {
		b.clear = true
		_ = b.rc.SetReadDeadline(time.Time{})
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
