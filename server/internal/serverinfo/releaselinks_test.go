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

func asset(tag, suffix string, size int) string {
	return fmt.Sprintf(`{"name":"app-%s-%s","size":%d,"browser_download_url":"https://github.com/o/r/releases/download/v%s/app-%s-%s"}`, tag, suffix, size, tag, tag, suffix)
}

func release(tag string, draft, pre bool, assets ...string) string {
	return fmt.Sprintf(`{"tag_name":"v%s","draft":%t,"prerelease":%t,"assets":[%s]}`, tag, draft, pre, strings.Join(assets, ","))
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
		if strings.HasPrefix(r.URL.Path, "/repos/o/r/releases/tags/") {
			http.NotFound(w, r) // own-version lookup: not in this fake
			return
		}
		f.hits.Add(1)
		if r.URL.Path != "/repos/o/r/releases" || r.URL.Query().Get("per_page") != "10" || r.Header.Get("User-Agent") != "app-server" {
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
	both := func(v string) []string {
		return []string{asset(v, "android.apk", 214_400_000), asset(v, "mac.dmg", 90_000_000)}
	}
	f := newFakeGitHub(t, "["+strings.Join([]string{
		release("0.5.0", true, false, both("0.5.0")...),                 // draft: skipped
		release("0.4.9", false, true, asset("0.4.9", "android.apk", 1)), // one file only: skipped
		release("0.4.8", false, true, both("0.4.8")...),                 // prerelease is fine
		release("0.4.7", false, false, both("0.4.7")...),
	}, ",")+"]")
	r := serverinfo.NewReleaseResolver("o", "r", f.srv.URL, nil, nil, nil)
	r.Refresh(context.Background())
	body := page(t, r)
	for _, want := range []string{
		`href="https://github.com/o/r/releases/download/v0.4.8/app-0.4.8-android.apk"`,
		`href="https://github.com/o/r/releases/download/v0.4.8/app-0.4.8-mac.dmg"`,
		"Version 0.4.8 · 214 MB", "Version 0.4.8 · 90 MB", "All releases", `href="` + defaultReleases + `"`,
	} {
		if !strings.Contains(body, want) {
			t.Errorf("missing %q in %s", want, body)
		}
	}
	if strings.Contains(body, "0.5.0") || strings.Contains(body, "0.4.7") {
		t.Error("wrong release picked")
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
	f := newFakeGitHub(t, "["+release("0.4.7", false, false, asset("0.4.7", "android.apk", 1_000_000), asset("0.4.7", "mac.dmg", 2_000_000))+"]")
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
	if body := page(t, r); !strings.Contains(body, "Version 0.4.7 · 1 MB") {
		t.Errorf("background refresh not used: %s", body)
	}
}

func TestDownloadCacheHonoured(t *testing.T) {
	f := newFakeGitHub(t, "["+release("0.4.7", false, false, asset("0.4.7", "android.apk", 1_000_000), asset("0.4.7", "mac.dmg", 2_000_000))+"]")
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

// GitHub's list order is not reliable: the highest app version wins, other tags are ignored.
func TestDownloadPicksHighestVersionInAnyOrder(t *testing.T) {
	both := func(v string) []string {
		return []string{asset(v, "android.apk", 1_000_000), asset(v, "mac.dmg", 1_000_000)}
	}
	f := newFakeGitHub(t, "["+strings.Join([]string{
		release("0.2.2", false, false, both("0.2.2")...),
		release("0.10.1", false, true, both("0.10.1")...),
		release("0.4.7", false, true, both("0.4.7")...),
		`{"tag_name":"webrtc-m156.1","draft":false,"prerelease":false,"assets":[]}`,
	}, ",")+"]")
	r := serverinfo.NewReleaseResolver("o", "r", f.srv.URL, nil, nil, nil)
	r.Refresh(context.Background())
	if body := page(t, r); !strings.Contains(body, "Version 0.10.1") {
		t.Errorf("want 0.10.1, got %s", body)
	}
}
