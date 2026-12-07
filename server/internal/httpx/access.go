package httpx

import (
	"bufio"
	"context"
	"net"
	"net/http"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/core"
)

type accessKey struct{}

// accessInfo carries facts from inner layers (the caller, the error code) to
// the access log line.
type accessInfo struct {
	p    core.Principal
	code string
}

func accessFrom(ctx context.Context) *accessInfo {
	a, _ := ctx.Value(accessKey{}).(*accessInfo)
	return a
}

// statusRecorder remembers the status code. It keeps WebSocket upgrades and
// flushing working.
type statusRecorder struct {
	http.ResponseWriter
	status int
}

func (s *statusRecorder) WriteHeader(code int) {
	if s.status == 0 {
		s.status = code
	}
	s.ResponseWriter.WriteHeader(code)
}

func (s *statusRecorder) Write(b []byte) (int, error) {
	if s.status == 0 {
		s.status = http.StatusOK
	}
	return s.ResponseWriter.Write(b)
}

func (s *statusRecorder) Hijack() (net.Conn, *bufio.ReadWriter, error) {
	if s.status == 0 {
		s.status = http.StatusSwitchingProtocols
	}
	return http.NewResponseController(s.ResponseWriter).Hijack()
}

func (s *statusRecorder) Flush() { _ = http.NewResponseController(s.ResponseWriter).Flush() }

func (s *statusRecorder) Unwrap() http.ResponseWriter { return s.ResponseWriter }

// logAccess writes one line per request: method, route pattern, status,
// duration and the short caller IDs. Never the URL, query, headers or body.
// The probe routes /healthz and /readyz are skipped.
func (rt *Router) logAccess(r *http.Request, rec *statusRecorder, acc *accessInfo, start time.Time) {
	route := r.Pattern
	if route == "" {
		route = "unmatched"
	}
	if r.URL.Path == "/healthz" || r.URL.Path == "/readyz" {
		return
	}
	status := rec.status
	if status == 0 {
		status = http.StatusOK
	}
	attrs := []any{"method", r.Method, "route", route, "status", status,
		"duration_ms", time.Since(start).Milliseconds()}
	if acc.p.AccountID != "" {
		attrs = append(attrs, "acct", core.ShortID(acc.p.AccountID), "dev", core.ShortID(acc.p.DeviceID))
	}
	if acc.code != "" {
		attrs = append(attrs, "code", acc.code)
	}
	if status >= 500 {
		rt.log.Error("request", attrs...)
		return
	}
	rt.log.Info("request", attrs...)
}
