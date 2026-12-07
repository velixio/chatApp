// Package report sends crash reports from the server to the address the
// operator sets in CRASH_REPORT_DSN. Nothing is sent when it is unset.
//
// A report holds only: the Go type of the panic value (never its text, which
// can carry request data), stack frames (function, file base name, line), the
// server version, the operating system name and the time rounded to the minute.
// There is no request path, header, query, ID or host name.
package report

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"path"
	"runtime"
	"runtime/debug"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	maxPerMinute = 3
	postTimeout  = 5 * time.Second
	maxFrames    = 64
	appModule    = "github.com/drag0n-flyer/myApp/server"
)

// DSN is a parsed report address: https://<key>@<host>/<project>.
type DSN struct{ Key, Host, Project string }

// ParseDSN validates s. The error never repeats the address.
func ParseDSN(s string) (DSN, error) {
	bad := errors.New("report address must look like https://<key>@<host>/<project>")
	u, err := url.Parse(s)
	if err != nil || u.Scheme != "https" || u.Host == "" || u.User == nil ||
		u.RawQuery != "" || u.ForceQuery || u.Fragment != "" || u.Opaque != "" {
		return DSN{}, bad
	}
	if _, hasPw := u.User.Password(); hasPw {
		return DSN{}, bad
	}
	key := u.User.Username()
	project := strings.TrimPrefix(u.Path, "/")
	if key == "" || project == "" || strings.Contains(project, "/") {
		return DSN{}, bad
	}
	for _, c := range key {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z') {
			return DSN{}, bad
		}
	}
	if _, err := strconv.ParseUint(project, 10, 64); err != nil {
		return DSN{}, bad
	}
	return DSN{Key: key, Host: u.Host, Project: project}, nil
}

// EndpointURL is where envelopes are posted.
func (d DSN) EndpointURL() string {
	return "https://" + d.Host + "/api/" + d.Project + "/envelope/"
}

type frame struct {
	Module   string `json:"module"`
	Function string `json:"function"`
	Filename string `json:"filename"`
	Lineno   int    `json:"lineno"`
	InApp    bool   `json:"in_app"`
}

type event struct {
	EventID     string            `json:"event_id"`
	Timestamp   string            `json:"timestamp"`
	Platform    string            `json:"platform"`
	Level       string            `json:"level"`
	Release     string            `json:"release"`
	Environment string            `json:"environment"`
	Tags        map[string]string `json:"tags"`
	Contexts    map[string]any    `json:"contexts"`
	Exception   struct {
		Values []exception `json:"values"`
	} `json:"exception"`
}

type stacktrace struct {
	Frames []frame `json:"frames"`
}

type exception struct {
	Type       string      `json:"type"`
	Value      string      `json:"value"`
	Stacktrace *stacktrace `json:"stacktrace,omitempty"`
}

func randomID() string {
	b := make([]byte, 16)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

func newEvent(release, panicType string, frames []frame, now time.Time) (ev event) {
	ev.EventID = randomID()
	ev.Timestamp = now.UTC().Truncate(time.Minute).Format(time.RFC3339)
	ev.Platform = "go"
	ev.Level = "fatal"
	ev.Release = release
	ev.Environment = "release"
	ev.Tags = map[string]string{"app.platform": "server", "report.kind": "crash", "report.code": "panic"}
	ev.Contexts = map[string]any{"os": map[string]string{"name": runtime.GOOS}}
	x := exception{Type: panicType, Value: "panic"}
	if len(frames) > 0 {
		x.Stacktrace = &stacktrace{Frames: frames}
	}
	ev.Exception.Values = []exception{x}
	return ev
}

func encodeEnvelope(ev event, now time.Time) ([]byte, error) {
	body, err := json.Marshal(ev)
	if err != nil {
		return nil, err
	}
	head, _ := json.Marshal(map[string]string{"event_id": ev.EventID, "sent_at": now.UTC().Truncate(time.Minute).Format(time.RFC3339)})
	item := fmt.Sprintf(`{"type":"event","length":%d}`, len(body))
	return []byte(string(head) + "\n" + item + "\n" + string(body)), nil
}

// parseStack turns runtime/debug.Stack output into frames, oldest first,
// leaving out the runtime's panic machinery and this package.
func parseStack(stack []byte) []frame {
	lines := strings.Split(string(stack), "\n")
	var out []frame // newest first
	for i := 1; i+1 < len(lines); i++ {
		fn := lines[i]
		loc := lines[i+1]
		if fn == "" || strings.HasPrefix(fn, "\t") || !strings.HasPrefix(loc, "\t") {
			continue
		}
		i++
		name := stripArgs(fn)
		if name == "" || strings.HasPrefix(name, "created by ") ||
			strings.HasPrefix(name, "runtime/debug.") || name == "panic" ||
			strings.HasPrefix(name, appModule+"/internal/report.") {
			continue
		}
		file, line := splitLoc(strings.TrimSpace(loc))
		if file == "" {
			continue
		}
		pkg := name
		if s := strings.LastIndex(pkg, "/"); s >= 0 {
			if d := strings.Index(pkg[s:], "."); d >= 0 {
				pkg = pkg[:s+d]
			}
		} else if d := strings.Index(pkg, "."); d >= 0 {
			pkg = pkg[:d]
		}
		out = append(out, frame{Module: pkg, Function: name, Filename: file, Lineno: line,
			InApp: strings.HasPrefix(name, appModule)})
	}
	if len(out) > maxFrames {
		out = out[:maxFrames]
	}
	for l, r := 0, len(out)-1; l < r; l, r = l+1, r-1 {
		out[l], out[r] = out[r], out[l]
	}
	return out
}

// stripArgs removes the trailing "(args...)" from a stack function line.
func stripArgs(s string) string {
	if !strings.HasSuffix(s, ")") {
		return s
	}
	depth := 0
	for i := len(s) - 1; i >= 0; i-- {
		switch s[i] {
		case ')':
			depth++
		case '(':
			depth--
			if depth == 0 {
				return s[:i]
			}
		}
	}
	return s
}

// splitLoc parses "/path/file.go:12 +0x1d" into the base name and the line.
func splitLoc(s string) (string, int) {
	if sp := strings.Index(s, " "); sp >= 0 {
		s = s[:sp]
	}
	c := strings.LastIndex(s, ":")
	if c < 0 {
		return "", 0
	}
	n, err := strconv.Atoi(s[c+1:])
	if err != nil {
		return "", 0
	}
	return path.Base(s[:c]), n
}

// Reporter posts panic reports. A nil Reporter does nothing.
type Reporter struct {
	dsn     DSN
	release string
	client  *http.Client
	now     func() time.Time

	mu   sync.Mutex
	sent []time.Time
	wg   sync.WaitGroup
}

// New returns a Reporter for dsn, or nil (disabled) when dsn is empty.
func New(dsn, version string) (*Reporter, error) {
	if dsn == "" {
		return nil, nil
	}
	d, err := ParseDSN(dsn)
	if err != nil {
		return nil, err
	}
	return &Reporter{
		dsn:     d,
		release: "server@" + version,
		now:     time.Now,
		client: &http.Client{
			Timeout:       postTimeout,
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		},
	}, nil
}

func (r *Reporter) allow() bool {
	now := r.now()
	r.mu.Lock()
	defer r.mu.Unlock()
	keep := r.sent[:0]
	for _, t := range r.sent {
		if now.Sub(t) < time.Minute {
			keep = append(keep, t)
		}
	}
	r.sent = keep
	if len(r.sent) >= maxPerMinute {
		return false
	}
	r.sent = append(r.sent, now)
	return true
}

// Panic reports a recovered panic: only its Go type and the stack frames are
// sent. It returns at once; the post runs in the background and never panics.
func (r *Reporter) Panic(recovered any, stack []byte) {
	if r == nil || !r.allow() {
		return
	}
	now := r.now()
	ev := newEvent(r.release, fmt.Sprintf("%T", recovered), parseStack(stack), now)
	body, err := encodeEnvelope(ev, now)
	if err != nil {
		return
	}
	r.wg.Add(1)
	go func() {
		defer r.wg.Done()
		defer func() { _ = recover() }()
		ctx, cancel := context.WithTimeout(context.Background(), postTimeout)
		defer cancel()
		req, err := http.NewRequestWithContext(ctx, http.MethodPost, r.dsn.EndpointURL(), bytes.NewReader(body))
		if err != nil {
			return
		}
		req.Header.Set("Content-Type", "application/x-sentry-envelope")
		req.Header.Set("X-Sentry-Auth", "Sentry sentry_version=7, sentry_key="+r.dsn.Key+", sentry_client=app-reporter/1")
		resp, err := r.client.Do(req)
		if err == nil {
			_ = resp.Body.Close()
		}
	}()
}

// Flush waits up to d for reports being posted. Call it before a panic ends
// the process.
func (r *Reporter) Flush(d time.Duration) {
	if r == nil {
		return
	}
	done := make(chan struct{})
	go func() { r.wg.Wait(); close(done) }()
	select {
	case <-done:
	case <-time.After(d):
	}
}

// Middleware reports a panic in h and then panics again with the same value,
// so net/http handles it exactly as it does without the reporter.
func (r *Reporter) Middleware(h http.Handler) http.Handler {
	if r == nil {
		return h
	}
	return http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		defer func() {
			if v := recover(); v != nil {
				if v != http.ErrAbortHandler {
					r.Panic(v, debug.Stack())
				}
				panic(v)
			}
		}()
		h.ServeHTTP(w, req)
	})
}

// Go runs fn; a panic is reported, given a moment to be sent, and raised again
// so the process behaves as it does without the reporter.
func (r *Reporter) Go(fn func()) {
	if r == nil {
		fn()
		return
	}
	defer func() {
		if v := recover(); v != nil {
			r.Panic(v, debug.Stack())
			r.Flush(postTimeout)
			panic(v)
		}
	}()
	fn()
}
