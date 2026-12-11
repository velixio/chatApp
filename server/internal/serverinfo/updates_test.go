package serverinfo

import (
	"context"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/config"
)

const testRepo = "o/r"

func testChecker(url string, on bool) *Checker {
	return NewChecker(config.Config{UpdateCheck: on, UpdateRepo: testRepo, UpdateURL: url},
		slog.New(slog.NewTextHandler(io.Discard, nil)))
}

func releaseJSON(tag string) string {
	return `{"tag_name":"` + tag + `","html_url":"https://github.com/o/r/releases/tag/` + tag + `","assets":[
	{"name":"App-` + tag + `-android.apk","browser_download_url":"https://github.com/o/r/releases/download/` + tag + `/App-` + tag + `-android.apk"},
	{"name":"Yapp-` + tag + `-mac.dmg","browser_download_url":"https://github.com/o/r/releases/download/` + tag + `/Yapp-` + tag + `-mac.dmg","digest":"sha256:` + strings.Repeat("ab", 32) + `"}]}`
}

func serveBody(status int, body string, hits *atomic.Int32) *httptest.Server {
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		if !strings.HasPrefix(r.UserAgent(), "AppServer/") || r.Header.Get("Cookie") != "" || r.Header.Get("Authorization") != "" {
			w.WriteHeader(400)
			return
		}
		w.WriteHeader(status)
		_, _ = io.WriteString(w, body)
	}))
}

func TestCheckerNewerRelease(t *testing.T) {
	var hits atomic.Int32
	s := serveBody(200, releaseJSON("v0.2.0"), &hits)
	defer s.Close()
	c := testChecker(s.URL, true)
	if err := c.Check(context.Background()); err != nil {
		t.Fatal(err)
	}
	r, ok := c.Latest()
	if !ok || r.Version != "0.2.0" || r.URL != "https://github.com/o/r/releases/tag/v0.2.0" {
		t.Fatalf("%+v %v", r, ok)
	}
	if r.Mac == nil || r.Mac.SHA256 != strings.Repeat("ab", 32) || !strings.HasSuffix(r.Mac.URL, "Yapp-v0.2.0-mac.dmg") {
		t.Fatalf("mac %+v", r.Mac)
	}
}

func TestCheckerSameVersion(t *testing.T) {
	var hits atomic.Int32
	s := serveBody(200, releaseJSON("v"+Version()), &hits)
	defer s.Close()
	c := testChecker(s.URL, true)
	if err := c.Check(context.Background()); err != nil {
		t.Fatal(err)
	}
	r, ok := c.Latest()
	if !ok || IsNewer(r.Version, Version()) {
		t.Fatalf("%+v %v", r, ok)
	}
}

func TestCheckerFailures(t *testing.T) {
	big := `{"tag_name":"v9.0.0","pad":"` + strings.Repeat("x", 2<<20) + `"}`
	for name, tc := range map[string]struct {
		status int
		body   string
	}{
		"bad json":  {200, "{nope"},
		"http 500":  {500, "boom"},
		"oversized": {200, big},
		"no tag":    {200, `{"html_url":"x"}`},
		"bad tag":   {200, `{"tag_name":"banana"}`},
	} {
		t.Run(name, func(t *testing.T) {
			var hits atomic.Int32
			s := serveBody(tc.status, tc.body, &hits)
			defer s.Close()
			c := testChecker(s.URL, true)
			if err := c.Check(context.Background()); err == nil {
				t.Error("no error")
			}
			if _, ok := c.Latest(); ok {
				t.Error("result kept after failure")
			}
		})
	}
}

func TestCheckerKeepsLastGoodResult(t *testing.T) {
	var hits atomic.Int32
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if hits.Add(1) == 1 {
			_, _ = io.WriteString(w, releaseJSON("v0.2.0"))
			return
		}
		w.WriteHeader(500)
	}))
	defer s.Close()
	c := testChecker(s.URL, true)
	_ = c.Check(context.Background())
	if err := c.Check(context.Background()); err == nil {
		t.Fatal("second check should fail")
	}
	if r, ok := c.Latest(); !ok || r.Version != "0.2.0" {
		t.Fatalf("%+v %v", r, ok)
	}
}

func TestCheckerDropsForeignURLs(t *testing.T) {
	body := `{"tag_name":"v0.2.0","html_url":"https://evil.example/x","assets":[
	{"name":"App-v0.2.0-mac.dmg","browser_download_url":"https://evil.example/o/r/releases/download/v0.2.0/App-v0.2.0-mac.dmg"}]}`
	var hits atomic.Int32
	s := serveBody(200, body, &hits)
	defer s.Close()
	c := testChecker(s.URL, true)
	if err := c.Check(context.Background()); err != nil {
		t.Fatal(err)
	}
	r, _ := c.Latest()
	if r.URL != "" || r.Mac != nil || r.Version != "0.2.0" {
		t.Fatalf("%+v", r)
	}
	for _, u := range []string{
		"http://github.com/o/r/releases/download/v1/a-mac.dmg",
		"https://github.com/o/r2/releases/download/v1/a-mac.dmg",
		"https://github.com/o/r/releases/download/../../../x",
		"https://github.com/o/r/releases/download/",
		"https://github.com/o/r/releases/download/v1/a-mac.dmg?x=1",
	} {
		if c.allowedDownload(u) {
			t.Errorf("allowed %q", u)
		}
	}
	if !c.allowedDownload("https://github.com/o/r/releases/download/v1/a-mac.dmg") {
		t.Error("good URL refused")
	}
}

func TestCheckerBadDigestBecomesEmpty(t *testing.T) {
	body := `{"tag_name":"v0.2.0","assets":[{"name":"a-mac.dmg","browser_download_url":"https://github.com/o/r/releases/download/v0.2.0/a-mac.dmg","digest":"sha1:zz"}]}`
	var hits atomic.Int32
	s := serveBody(200, body, &hits)
	defer s.Close()
	c := testChecker(s.URL, true)
	_ = c.Check(context.Background())
	if r, _ := c.Latest(); r.Mac == nil || r.Mac.SHA256 != "" {
		t.Fatalf("%+v", r.Mac)
	}
}

// Releases up to 0.4.21 name the Mac file App-<tag>-mac.dmg; it is still offered (the match is the -mac.dmg suffix).
func TestCheckerAcceptsOldAndNewMacFileNames(t *testing.T) {
	for _, name := range []string{"App-v0.2.0-mac.dmg", "Yapp-v0.2.0-mac.dmg"} {
		body := `{"tag_name":"v0.2.0","assets":[{"name":"` + name + `","browser_download_url":"https://github.com/o/r/releases/download/v0.2.0/` + name + `"}]}`
		var hits atomic.Int32
		s := serveBody(200, body, &hits)
		c := testChecker(s.URL, true)
		_ = c.Check(context.Background())
		s.Close()
		if r, _ := c.Latest(); r.Mac == nil || !strings.HasSuffix(r.Mac.URL, name) {
			t.Fatalf("%s: %+v", name, r.Mac)
		}
	}
}

func TestCheckerSwitchOffMakesNoRequest(t *testing.T) {
	var hits atomic.Int32
	s := serveBody(200, releaseJSON("v0.2.0"), &hits)
	defer s.Close()
	c := testChecker(s.URL, false)
	c.firstDelay = 0
	done := make(chan struct{})
	go func() { c.Run(context.Background()); close(done) }()
	select {
	case <-done: // returns at once when off
	case <-time.After(2 * time.Second):
		t.Fatal("Run did not return with the switch off")
	}
	if err := c.Check(context.Background()); err == nil {
		t.Error("Check ran while off")
	}
	if hits.Load() != 0 {
		t.Fatalf("%d requests", hits.Load())
	}
}

func TestCheckerRunChecksThenStops(t *testing.T) {
	got := make(chan struct{}, 4)
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.WriteString(w, releaseJSON("v0.2.0"))
		got <- struct{}{}
	}))
	defer s.Close()
	c := testChecker(s.URL, true)
	c.firstDelay = 0
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { c.Run(ctx); close(done) }()
	select {
	case <-got:
	case <-time.After(2 * time.Second):
		t.Fatal("no check made")
	}
	cancel()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("Run did not stop")
	}
}

func TestCheckerRefusesHTTPRedirect(t *testing.T) {
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.WriteString(w, releaseJSON("v0.2.0"))
	}))
	defer target.Close()
	s := httptest.NewServer(http.RedirectHandler(target.URL, http.StatusFound))
	defer s.Close()
	c := testChecker(s.URL, true)
	if err := c.Check(context.Background()); err == nil {
		t.Fatal("followed redirect to http")
	}
}

// GitHub's "latest" skips pre-releases and may be an unrelated release (the WebRTC binaries),
// so the checker reads the release list and takes the highest app version that is not a draft.
func TestCheckerReleaseListTakesHighestAppVersion(t *testing.T) {
	var hits atomic.Int32
	webrtc := `{"tag_name":"webrtc-android-m156.2","html_url":"https://github.com/o/r/releases/tag/webrtc-android-m156.2","assets":[]}`
	draft := strings.Replace(releaseJSON("v0.9.0"), `{"tag_name"`, `{"draft":true,"tag_name"`, 1)
	pre := strings.Replace(releaseJSON("v0.4.11"), `{"tag_name"`, `{"prerelease":true,"tag_name"`, 1)
	s := serveBody(200, "["+webrtc+","+draft+","+releaseJSON("v0.4.9")+","+pre+","+releaseJSON("v0.4.10")+"]", &hits)
	defer s.Close()
	c := testChecker(s.URL, true)
	if err := c.Check(context.Background()); err != nil {
		t.Fatal(err)
	}
	r, ok := c.Latest()
	if !ok || r.Version != "0.4.11" || r.Mac == nil || !strings.HasSuffix(r.Mac.URL, "Yapp-v0.4.11-mac.dmg") {
		t.Fatalf("%+v %v", r, ok)
	}
}

func TestCheckerReleaseListWithoutAppVersion(t *testing.T) {
	var hits atomic.Int32
	s := serveBody(200, `[{"tag_name":"webrtc-m156.1","assets":[]}]`, &hits)
	defer s.Close()
	c := testChecker(s.URL, true)
	if err := c.Check(context.Background()); err == nil {
		t.Fatal("want an error")
	}
	if _, ok := c.Latest(); ok {
		t.Fatal("no release expected")
	}
}
