package serverinfo

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"
)

const (
	releaseCacheTTL   = time.Hour
	releaseAPITimeout = 30 * time.Second // GitHub's download host sometimes takes 15 s to connect; the fetch runs in the background
	// releaseRetryAfter is how soon a failed refresh is tried again (a release may still be uploading).
	releaseRetryAfter = 5 * time.Minute
	githubBase        = "https://github.com"
)

// ReleaseLinks are the direct download links of the newest release.
type ReleaseLinks struct {
	Version              string // e.g. "0.4.7"
	AndroidURL, MacURL   string
	AndroidSize, MacSize int64 // bytes
}

// ReleaseResolver finds direct asset links from the app-latest/latest.json release asset. It
// caches the result and never blocks a caller on the network.
type ReleaseResolver struct {
	owner, repo string
	apiBase     string
	client      *http.Client
	now         func() time.Time
	log         *slog.Logger

	mu         sync.Mutex
	links      ReleaseLinks
	have       bool
	fetchedAt  time.Time
	refreshing bool
	failed     bool // the last refresh failed: retry after releaseRetryAfter
}

// RepoFromReleasesURL returns owner and repo when u is a
// https://github.com/<owner>/<repo>/releases URL.
func RepoFromReleasesURL(u string) (owner, repo string, ok bool) {
	p, err := url.Parse(u)
	if err != nil || p.Scheme != "https" || p.Host != "github.com" {
		return "", "", false
	}
	parts := strings.Split(strings.Trim(p.Path, "/"), "/")
	if len(parts) < 3 || parts[0] == "" || parts[1] == "" || parts[2] != "releases" {
		return "", "", false
	}
	return parts[0], parts[1], true
}

// NewReleaseResolver returns a resolver for owner/repo. apiBase, client, now
// and log may be zero for the defaults.
func NewReleaseResolver(owner, repo, apiBase string, client *http.Client, now func() time.Time, log *slog.Logger) *ReleaseResolver {
	if apiBase == "" {
		apiBase = githubBase
	}
	if client == nil {
		client = &http.Client{Timeout: releaseAPITimeout}
	}
	if now == nil {
		now = time.Now
	}
	if log == nil {
		log = slog.Default()
	}
	return &ReleaseResolver{owner: owner, repo: repo, apiBase: apiBase, client: client, now: now, log: log}
}

// Links returns the last good links without blocking. When the cache is empty
// or older than an hour it starts a background refresh.
func (r *ReleaseResolver) Links() (ReleaseLinks, bool) {
	if r == nil {
		return ReleaseLinks{}, false
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	ttl := releaseCacheTTL
	if r.failed {
		ttl = releaseRetryAfter
	}
	if (r.fetchedAt.IsZero() || r.now().Sub(r.fetchedAt) >= ttl) && !r.refreshing {
		r.refreshing = true
		go r.Refresh(context.Background())
	}
	return r.links, r.have
}

// latestJSON is the rolling app-latest release asset written by
// scripts/update-latest-json.sh. A platform key is absent until its file is attached.
type latestJSON struct {
	Version string `json:"version"`
	Android *struct {
		URL  string `json:"url"`
		Size int64  `json:"size"`
	} `json:"android"`
	Mac *struct {
		URL  string `json:"url"`
		Size int64  `json:"size"`
	} `json:"mac"`
}

// Refresh fetches the releases now. On failure the last good value is kept
// and the next attempt waits a full cache period.
func (r *ReleaseResolver) Refresh(ctx context.Context) {
	links, err := r.fetch(ctx)
	r.mu.Lock()
	defer r.mu.Unlock()
	r.refreshing = false
	r.fetchedAt = r.now()
	r.failed = err != nil
	if err != nil {
		r.log.Warn("download links refresh failed", "err", err.Error())
		return
	}
	r.links, r.have = links, true
	r.log.Info("download links refreshed", "version", links.Version)
}

func (r *ReleaseResolver) fetch(ctx context.Context) (ReleaseLinks, error) {
	ctx, cancel := context.WithTimeout(ctx, releaseAPITimeout)
	defer cancel()
	u := fmt.Sprintf("%s/%s/%s/releases/download/app-latest/latest.json", r.apiBase, url.PathEscape(r.owner), url.PathEscape(r.repo))
	req, err := http.NewRequestWithContext(ctx, "GET", u, nil)
	if err != nil {
		return ReleaseLinks{}, fmt.Errorf("bad request")
	}
	req.Header.Set("User-Agent", "app-server")
	res, err := r.client.Do(req)
	if err != nil {
		return ReleaseLinks{}, fmt.Errorf("request failed")
	}
	defer res.Body.Close()
	if res.StatusCode != 200 {
		return ReleaseLinks{}, fmt.Errorf("status %d", res.StatusCode)
	}
	var j latestJSON
	if err := json.NewDecoder(io.LimitReader(res.Body, 1<<20)).Decode(&j); err != nil {
		return ReleaseLinks{}, fmt.Errorf("bad response")
	}
	// The download page needs both files; until both are attached use the fallback.
	if j.Android == nil || j.Mac == nil ||
		!strings.HasPrefix(j.Android.URL, "https://") || !strings.HasPrefix(j.Mac.URL, "https://") {
		return ReleaseLinks{}, fmt.Errorf("latest.json lacks a file")
	}
	return ReleaseLinks{
		Version:    j.Version,
		AndroidURL: j.Android.URL, AndroidSize: j.Android.Size,
		MacURL: j.Mac.URL, MacSize: j.Mac.Size,
	}, nil
}

// versionNote renders "Version 0.4.7 · 214 MB".
func versionNote(version string, size int64) string {
	s := "Version " + version
	if size > 0 {
		s += fmt.Sprintf(" · %d MB", (size+500_000)/1_000_000)
	}
	return s
}
