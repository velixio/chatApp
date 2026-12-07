package serverinfo_test

import (
	"strings"
	"testing"

	"github.com/drag0n-flyer/myApp/server/internal/core"
)

const defaultReleases = "https://github.com/drag0n-flyer/myApp/releases"

func TestDownloadPage(t *testing.T) {
	c := serve(t)
	res := c.Do(nil, "GET", "/download", nil)
	if res.Status != 200 {
		t.Fatalf("status %d", res.Status)
	}
	if ct := res.Header.Get("Content-Type"); ct != "text/html; charset=utf-8" {
		t.Errorf("content type %q", ct)
	}
	if res.Header.Get("Cache-Control") != "no-store" {
		t.Errorf("cache-control %q", res.Header.Get("Cache-Control"))
	}
	body := string(res.Body)
	for _, want := range []string{"Download [App]", "iPhone", "Android", "Mac", "Windows", "Linux", `href="` + defaultReleases + `"`, ".dmg", ".apk", "Coming soon"} {
		if !strings.Contains(body, want) {
			t.Errorf("missing %q", want)
		}
	}
	if n := strings.Count(body, "Coming soon"); n != 3 {
		t.Errorf("Coming soon count %d, want 3 (iPhone, Windows, Linux)", n)
	}
	if i, j := strings.Index(body, ">iPhone<"), strings.Index(body, ">Android<"); i > j {
		t.Error("order")
	}
	if i, j, k := strings.Index(body, ">Mac<"), strings.Index(body, ">Windows<"), strings.Index(body, ">Linux<"); !(i < j && j < k) {
		t.Error("order")
	}
	if strings.Contains(body, "testflight") || strings.Contains(body, "/releases/latest") {
		t.Error("unexpected link")
	}
}

func TestDownloadPageSettings(t *testing.T) {
	c := serve(t, func(d *core.Deps) {
		d.Config.TestFlightURL = "https://testflight.apple.com/join/abc"
		d.Config.DownloadURL = "https://example.test/rel?a=1&b=<x>\"y"
	})
	body := string(c.Do(nil, "GET", "/download", nil).Body)
	if !strings.Contains(body, `href="https://testflight.apple.com/join/abc"`) {
		t.Error("testflight link missing")
	}
	{
		if n := strings.Count(body, "Coming soon"); n != 2 {
			t.Errorf("Coming soon count %d, want 2 (Windows, Linux)", n)
		}
	}
	if !strings.Contains(body, `https://example.test/rel?a=1&amp;b=%3cx%3e%22y`) {
		t.Errorf("download url not escaped or used: %s", body)
	}
	if strings.Contains(body, "<x>") || strings.Contains(body, defaultReleases) {
		t.Error("raw value or default leaked")
	}
}
