package report

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

const testDSN = "https://abc123key@reports.example.test/32"

func TestParseDSN(t *testing.T) {
	good, err := ParseDSN(testDSN)
	if err != nil || good.Key != "abc123key" || good.Host != "reports.example.test" || good.Project != "32" {
		t.Fatalf("good dsn: %+v %v", good, err)
	}
	if got := good.EndpointURL(); got != "https://reports.example.test/api/32/envelope/" {
		t.Fatalf("endpoint %q", got)
	}
	for _, bad := range []string{
		"", "http://k@h.test/1", "https://h.test/1", "https://k@/1", "https://k@h.test/",
		"https://k@h.test/abc", "https://k:pw@h.test/1", "https://k@h.test/1?x=1",
		"https://k@h.test/1#f", "https://k@h.test/1/2", "ftp://k@h.test/1", "not a url",
	} {
		if _, err := ParseDSN(bad); err == nil {
			t.Errorf("accepted %q", bad)
		}
	}
}

const sampleStack = `goroutine 7 [running]:
runtime/debug.Stack()
	/usr/local/go/src/runtime/debug/stack.go:26 +0x5e
github.com/drag0n-flyer/myApp/server/internal/report.(*Reporter).Panic(0xc0000a0000, {0x1, 0x2}, {0xc000, 0x10, 0x20})
	/home/someone/code/server/internal/report/report.go:99 +0x10
panic({0x1234, 0x5678})
	/usr/local/go/src/runtime/panic.go:800 +0x132
github.com/drag0n-flyer/myApp/server/internal/social.(*Module).post(0xc0001, {0x9, 0xa})
	/home/someone/code/server/internal/social/post.go:42 +0x77
net/http.HandlerFunc.ServeHTTP(0xc0, {0x1, 0x2}, 0x3)
	/usr/local/go/src/net/http/server.go:2220 +0x29
created by main.run in goroutine 1
	/home/someone/code/server/cmd/appserver/main.go:10 +0x1
`

func TestParseStack(t *testing.T) {
	fr := parseStack([]byte(sampleStack))
	if len(fr) != 2 {
		t.Fatalf("frames: %+v", fr)
	}
	// oldest first
	if fr[0].Function != "net/http.HandlerFunc.ServeHTTP" || fr[0].Filename != "server.go" || fr[0].Lineno != 2220 || fr[0].InApp {
		t.Errorf("frame0 %+v", fr[0])
	}
	f := fr[1]
	if f.Function != "github.com/drag0n-flyer/myApp/server/internal/social.(*Module).post" || f.Filename != "post.go" || f.Lineno != 42 || !f.InApp || f.Module != "github.com/drag0n-flyer/myApp/server/internal/social" {
		t.Errorf("frame1 %+v", f)
	}
}

func TestEnvelopeShape(t *testing.T) {
	now := time.Date(2026, 12, 7, 10, 20, 45, 0, time.UTC)
	ev := newEvent("server@1.2.3", "runtime.boundsError", parseStack([]byte(sampleStack)), now)
	body, err := encodeEnvelope(ev, now)
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(string(body), "\n")
	if len(lines) != 3 {
		t.Fatalf("lines: %d", len(lines))
	}
	var h map[string]any
	var ih struct {
		Type   string `json:"type"`
		Length int    `json:"length"`
	}
	if json.Unmarshal([]byte(lines[0]), &h) != nil || json.Unmarshal([]byte(lines[1]), &ih) != nil {
		t.Fatal("bad json")
	}
	if len(h["event_id"].(string)) != 32 || ih.Type != "event" || ih.Length != len(lines[2]) {
		t.Fatalf("header %v %v", h, ih)
	}
	var e map[string]any
	if err := json.Unmarshal([]byte(lines[2]), &e); err != nil {
		t.Fatal(err)
	}
	allowed := map[string]bool{"event_id": true, "timestamp": true, "platform": true, "level": true,
		"release": true, "environment": true, "tags": true, "contexts": true, "exception": true}
	for k := range e {
		if !allowed[k] {
			t.Errorf("key %q not allow-listed", k)
		}
	}
	if e["platform"] != "go" || e["level"] != "fatal" || e["release"] != "server@1.2.3" {
		t.Errorf("event %v", e)
	}
	if e["timestamp"] != "2026-12-07T10:20:00Z" {
		t.Errorf("timestamp %v", e["timestamp"])
	}
	ex := e["exception"].(map[string]any)["values"].([]any)[0].(map[string]any)
	if ex["type"] != "runtime.boundsError" {
		t.Errorf("type %v", ex["type"])
	}
	for _, bad := range []string{"/home/someone", "goroutine"} {
		if strings.Contains(string(body), bad) {
			t.Errorf("body contains %q", bad)
		}
	}
}

func newTestReporter(t *testing.T, srv *httptest.Server) *Reporter {
	t.Helper()
	dsn := "https://k@" + strings.TrimPrefix(srv.URL, "https://") + "/5"
	r, err := New(dsn, "1.0.0")
	if err != nil {
		t.Fatal(err)
	}
	r.client = srv.Client()
	return r
}

type capture struct {
	mu     sync.Mutex
	bodies []string
	auth   []string
}

func (c *capture) handler(w http.ResponseWriter, r *http.Request) {
	b, _ := io.ReadAll(r.Body)
	c.mu.Lock()
	c.bodies = append(c.bodies, string(b))
	c.auth = append(c.auth, r.Header.Get("X-Sentry-Auth"))
	c.mu.Unlock()
	w.WriteHeader(200)
}

func (c *capture) count() int { c.mu.Lock(); defer c.mu.Unlock(); return len(c.bodies) }

func TestHandlerPanicReportsWithoutMarker(t *testing.T) {
	var c capture
	srv := httptest.NewTLSServer(http.HandlerFunc(c.handler))
	defer srv.Close()
	r := newTestReporter(t, srv)

	const marker = "SECRET-MARKER-9f3a"
	h := r.Middleware(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		panic("user said " + marker)
	}))
	func() {
		defer func() {
			if v := recover(); v == nil {
				t.Error("middleware swallowed the panic")
			}
		}()
		h.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest("GET", "/v1/secret-path?q="+marker, nil))
	}()
	r.Flush(5 * time.Second)
	if c.count() != 1 {
		t.Fatalf("posts: %d", c.count())
	}
	if strings.Contains(c.bodies[0], marker) || strings.Contains(c.bodies[0], "secret-path") {
		t.Fatal("report leaks request or panic data")
	}
	if !strings.Contains(c.bodies[0], `"type":"string"`) {
		t.Error("panic Go type missing")
	}
	if !strings.HasPrefix(c.auth[0], "Sentry sentry_version=7, sentry_key=k, sentry_client=") {
		t.Errorf("auth %q", c.auth[0])
	}
}

func TestAbortHandlerNotReported(t *testing.T) {
	var c capture
	srv := httptest.NewTLSServer(http.HandlerFunc(c.handler))
	defer srv.Close()
	r := newTestReporter(t, srv)
	h := r.Middleware(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) { panic(http.ErrAbortHandler) }))
	func() {
		defer func() { _ = recover() }()
		h.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest("GET", "/", nil))
	}()
	r.Flush(time.Second)
	if c.count() != 0 {
		t.Fatal("abort reported")
	}
}

func TestDisabledAndNilSendNothing(t *testing.T) {
	r, err := New("", "1.0.0")
	if err != nil || r != nil {
		t.Fatalf("empty dsn: %v %v", r, err)
	}
	r.Panic("x", nil) // nil receiver is a no-op
	r.Flush(time.Millisecond)
	called := false
	h := r.Middleware(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) { called = true }))
	h.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest("GET", "/", nil))
	if !called {
		t.Fatal("handler not run")
	}
	func() {
		defer func() {
			if recover() == nil {
				t.Error("Go swallowed panic")
			}
		}()
		r.Go(func() { panic("boom") })
	}()
}

func TestRateLimit(t *testing.T) {
	var c capture
	srv := httptest.NewTLSServer(http.HandlerFunc(c.handler))
	defer srv.Close()
	r := newTestReporter(t, srv)
	now := time.Now()
	r.now = func() time.Time { return now }
	for range 10 {
		r.Panic("x", []byte(sampleStack))
	}
	r.Flush(5 * time.Second)
	if c.count() != maxPerMinute {
		t.Fatalf("posts %d want %d", c.count(), maxPerMinute)
	}
	now = now.Add(61 * time.Second)
	r.Panic("x", nil)
	r.Flush(5 * time.Second)
	if c.count() != maxPerMinute+1 {
		t.Fatalf("after a minute: %d", c.count())
	}
}

func TestPostFailureIsHarmless(t *testing.T) {
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(500) }))
	r := newTestReporter(t, srv)
	srv.Close() // unreachable
	r.Panic("x", nil)
	r.Flush(5 * time.Second)
}

func TestSentAtIsTruncatedAndEmptyStackIsOmitted(t *testing.T) {
	now := time.Date(2026, 12, 7, 10, 20, 45, 0, time.UTC)
	ev := newEvent("server@1.2.3", "runtime.boundsError", nil, now)
	body, err := encodeEnvelope(ev, now)
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(string(body), "\n")
	if !strings.Contains(lines[0], `"sent_at":"2026-12-07T10:20:00Z"`) {
		t.Errorf("sent_at not truncated: %s", lines[0])
	}
	if !strings.Contains(lines[2], `"timestamp":"2026-12-07T10:20:00Z"`) {
		t.Errorf("timestamp not truncated: %s", lines[2])
	}
	if strings.Contains(lines[2], "stacktrace") || strings.Contains(lines[2], "null") {
		t.Errorf("empty stack not omitted: %s", lines[2])
	}
}
