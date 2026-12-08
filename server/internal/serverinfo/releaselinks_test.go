package serverinfo_test

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/serverinfo"
	"github.com/drag0n-flyer/myApp/server/internal/testkit"
)

func latest(version string, android, mac bool) string {
	parts := []string{fmt.Sprintf(`"version":%q,"tag":"v%s","publishedAt":"2026-12-07T00:00:00Z"`, version, version)}
	if android {
		parts = append(parts, fmt.Sprintf(`"android":{"url":"https://github.com/o/r/releases/download/v%s/app-v%s-android.apk","size":214400000}`, version, version))
	}
	if mac {
		parts = append(parts, fmt.Sprintf(`"mac":{"url":"https://github.com/o/r/releases/download/v%s/app-v%s-mac.dmg","size":90000000}`, version, version))
	}
	return "{" + strings.Join(parts, ",") + "}"
}

type fakeGitHub struct {
	hits atomic.Int32
	mu   sync.Mutex
	body string
	code int
	srv  *httptest.Server
}

func newFakeGitHub(t *testing.T, body string) *fakeGitHub {
	f := &fakeGitHub{body: body, code: 200}
	f.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		f.hits.Add(1)
		if r.URL.Path != "/o/r/releases/download/app-latest/latest.json" || r.Header.Get("User-Agent") != "app-server" {
			http.Error(w, "bad", 400)
			return
		}
		f.mu.Lock()
		defer f.mu.Unlock()
		w.WriteHeader(f.code)
		fmt.Fprint(w, f.body)
	}))
	t.Cleanup(f.srv.Close)
	return f
}

func (f *fakeGitHub) setCode(c int) {
	f.mu.Lock()
	f.code = c
	f.mu.Unlock()
}

type clock struct {
	mu sync.Mutex
	t  time.Time
}

func (c *clock) now() time.Time { c.mu.Lock(); defer c.mu.Unlock(); return c.t }
func (c *clock) add(d time.Duration) {
	c.mu.Lock()
	c.t = c.t.Add(d)
	c.mu.Unlock()
}

func page(t *testing.T, r *serverinfo.ReleaseResolver) string {
	t.Helper()
	d, _ := testkit.NewDeps(t)
	m := serverinfo.New(d)
	m.SetReleaseResolver(r)
	c := testkit.Serve(t, d, m)
	res := c.Do(nil, "GET", "/download", nil)
	if res.Status != 200 {
		t.Fatalf("status %d", res.Status)
	}
	return string(res.Body)
}

func TestRepoFromReleasesURL(t *testing.T) {
	for u, ok := range map[string]bool{
		"https://github.com/o/r/releases":         true,
		"https://github.com/o/r/releases/latest/": true,
		"https://github.com/o/r":                  false,
		"http://github.com/o/r/releases":          false,
		"https://example.test/o/r/releases":       false,
	} {
		o, r, got := serverinfo.RepoFromReleasesURL(u)
		if got != ok || (ok && (o != "o" || r != "r")) {
			t.Errorf("%s: %v %q %q", u, got, o, r)
		}
	}
}

func TestDownloadDirectLinks(t *testing.T) {
	f := newFakeGitHub(t, latest("0.4.8", true, true))
	r := serverinfo.NewReleaseResolver("o", "r", f.srv.URL, nil, nil, nil)
	r.Refresh(context.Background())
	body := page(t, r)
	for _, want := range []string{
		`href="https://github.com/o/r/releases/download/v0.4.8/app-v0.4.8-android.apk"`,
		`href="https://github.com/o/r/releases/download/v0.4.8/app-v0.4.8-mac.dmg"`,
		"Version 0.4.8 · 214 MB", "Version 0.4.8 · 90 MB", "All releases", `href="` + defaultReleases + `"`,
	} {
		if !strings.Contains(body, want) {
			t.Errorf("missing %q in %s", want, body)
		}
	}
}

func TestDownloadMissingPlatformFallsBack(t *testing.T) {
	f := newFakeGitHub(t, latest("0.4.8", true, false))
	r := serverinfo.NewReleaseResolver("o", "r", f.srv.URL, nil, nil, nil)
	r.Refresh(context.Background())
	if body := page(t, r); strings.Contains(body, "Version ") {
		t.Errorf("expected fallback: %s", body)
	}
}

func TestDownloadAPIFailureFallsBack(t *testing.T) {
	f := newFakeGitHub(t, `{"message":"rate limited"}`)
	f.setCode(403)
	r := serverinfo.NewReleaseResolver("o", "r", f.srv.URL, nil, nil, nil)
	r.Refresh(context.Background())
	body := page(t, r)
	if !strings.Contains(body, "from the newest release") || strings.Contains(body, "Version ") {
		t.Errorf("no fallback: %s", body)
	}
	if strings.Count(body, `href="`+defaultReleases+`"`) != 3 {
		t.Error("expected Android, Mac and All releases to link to the releases page")
	}
}

func TestDownloadFirstRequestRefreshesInBackground(t *testing.T) {
	f := newFakeGitHub(t, latest("0.4.7", true, true))
	r := serverinfo.NewReleaseResolver("o", "r", f.srv.URL, nil, nil, nil)
	if body := page(t, r); strings.Contains(body, "Version ") {
		t.Fatal("first render must use the fallback")
	}
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if _, ok := r.Links(); ok {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if body := page(t, r); !strings.Contains(body, "Version 0.4.7 · 214 MB") {
		t.Errorf("background refresh not used: %s", body)
	}
}

func TestDownloadCacheHonoured(t *testing.T) {
	f := newFakeGitHub(t, latest("0.4.7", true, true))
	clk := &clock{t: time.Unix(1_700_000_000, 0)}
	r := serverinfo.NewReleaseResolver("o", "r", f.srv.URL, nil, clk.now, nil)
	r.Refresh(context.Background())
	for i := 0; i < 5; i++ {
		r.Links()
	}
	clk.add(59 * time.Minute)
	r.Links()
	time.Sleep(50 * time.Millisecond)
	if n := f.hits.Load(); n != 1 {
		t.Fatalf("hits %d, want 1 within the hour", n)
	}
	// After the hour the stale value is still served; a failing refresh keeps it.
	f.setCode(500)
	clk.add(2 * time.Minute)
	if l, ok := r.Links(); !ok || l.Version != "0.4.7" {
		t.Fatal("stale value not served")
	}
	deadline := time.Now().Add(3 * time.Second)
	for f.hits.Load() < 2 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	time.Sleep(50 * time.Millisecond)
	if n := f.hits.Load(); n != 2 {
		t.Fatalf("hits %d, want 2 after expiry", n)
	}
	if l, ok := r.Links(); !ok || l.Version != "0.4.7" {
		t.Fatal("last good value lost after failed refresh")
	}
}

// A failed refresh (a release still uploading) is retried after 5 minutes, not an hour.
func TestDownloadFailureRetriedSoon(t *testing.T) {
	f := newFakeGitHub(t, latest("0.4.9", true, true))
	f.setCode(404)
	clk := &clock{t: time.Unix(1_700_000_000, 0)}
	r := serverinfo.NewReleaseResolver("o", "r", f.srv.URL, nil, clk.now, nil)
	r.Refresh(context.Background())
	if _, ok := r.Links(); ok {
		t.Fatal("links after a failed refresh")
	}
	f.setCode(200)
	clk.add(4 * time.Minute)
	r.Links()
	time.Sleep(50 * time.Millisecond)
	if n := f.hits.Load(); n != 1 {
		t.Fatalf("hits %d, want 1 within 5 minutes", n)
	}
	clk.add(2 * time.Minute)
	r.Links()
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if l, ok := r.Links(); ok && l.Version == "0.4.9" {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("not retried after 5 minutes")
}
