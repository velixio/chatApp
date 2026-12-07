package serverinfo

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	releaseCacheTTL   = time.Hour
	releaseAPITimeout = 5 * time.Second
	githubAPIBase     = "https://api.github.com"
)

// ReleaseLinks are the direct download links of the newest release.
type ReleaseLinks struct {
	Version              string // e.g. "0.4.7"
	AndroidURL, MacURL   string
	AndroidSize, MacSize int64 // bytes
}

// ReleaseResolver finds direct asset links through the public GitHub API. It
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
		apiBase = githubAPIBase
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
	if (r.fetchedAt.IsZero() || r.now().Sub(r.fetchedAt) >= releaseCacheTTL) && !r.refreshing {
		r.refreshing = true
		go r.Refresh(context.Background())
	}
	return r.links, r.have
}

type ghRelease struct {
	TagName string    `json:"tag_name"`
	Draft   bool      `json:"draft"`
	Assets  []ghAsset `json:"assets"`
}

type ghAsset struct {
	Name string `json:"name"`
	URL  string `json:"browser_download_url"`
	Size int64  `json:"size"`
}

// Refresh fetches the releases now. On failure the last good value is kept
// and the next attempt waits a full cache period.
func (r *ReleaseResolver) Refresh(ctx context.Context) {
	links, err := r.fetch(ctx)
	r.mu.Lock()
	defer r.mu.Unlock()
	r.refreshing = false
	r.fetchedAt = r.now()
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
	u := fmt.Sprintf("%s/repos/%s/%s/releases?per_page=10", r.apiBase, url.PathEscape(r.owner), url.PathEscape(r.repo))
	req, err := http.NewRequestWithContext(ctx, "GET", u, nil)
	if err != nil {
		return ReleaseLinks{}, fmt.Errorf("bad request")
	}
	req.Header.Set("User-Agent", "app-server")
	req.Header.Set("Accept", "application/vnd.github+json")
	res, err := r.client.Do(req)
	if err != nil {
		return ReleaseLinks{}, fmt.Errorf("request failed")
	}
	defer res.Body.Close()
	if res.StatusCode != 200 {
		return ReleaseLinks{}, fmt.Errorf("status %d", res.StatusCode)
	}
	var rels []ghRelease
	if err := json.NewDecoder(io.LimitReader(res.Body, 4<<20)).Decode(&rels); err != nil {
		return ReleaseLinks{}, fmt.Errorf("bad response")
	}
	// The list endpoint sometimes leaves out recent releases, so also ask for
	// this server's own version by tag. A missing tag is not an error.
	if own, ok := r.fetchTag(ctx, "v"+Version()); ok {
		rels = append(rels, own)
	}
	// GitHub's order is not reliable (replicas can disagree), so pick the highest
	// app version (vX.Y.Z) that is not a draft and has both files.
	var best ReleaseLinks
	var bestVer [3]int
	found := false
	for _, rel := range rels {
		ver, ok := parseAppTag(rel.TagName)
		if rel.Draft || !ok {
			continue
		}
		var l ReleaseLinks
		for _, a := range rel.Assets {
			if !strings.HasPrefix(a.URL, "https://") {
				continue
			}
			switch {
			case strings.HasSuffix(a.Name, "-android.apk"):
				l.AndroidURL, l.AndroidSize = a.URL, a.Size
			case strings.HasSuffix(a.Name, "-mac.dmg"):
				l.MacURL, l.MacSize = a.URL, a.Size
			}
		}
		if l.AndroidURL != "" && l.MacURL != "" && (!found || newerVersion(ver, bestVer)) {
			l.Version = strings.TrimPrefix(rel.TagName, "v")
			best, bestVer, found = l, ver, true
		}
	}
	if !found {
		return ReleaseLinks{}, fmt.Errorf("no release with both files")
	}
	return best, nil
}

// parseAppTag reads an app release tag "vX.Y.Z"; other tags (e.g. webrtc-*) are skipped.
func parseAppTag(tag string) ([3]int, bool) {
	var v [3]int
	parts := strings.Split(strings.TrimPrefix(tag, "v"), ".")
	if !strings.HasPrefix(tag, "v") || len(parts) != 3 {
		return v, false
	}
	for i, p := range parts {
		n, err := strconv.Atoi(p)
		if err != nil || n < 0 {
			return v, false
		}
		v[i] = n
	}
	return v, true
}

func newerVersion(a, b [3]int) bool {
	for i := range a {
		if a[i] != b[i] {
			return a[i] > b[i]
		}
	}
	return false
}

// versionNote renders "Version 0.4.7 · 214 MB".
func versionNote(version string, size int64) string {
	s := "Version " + version
	if size > 0 {
		s += fmt.Sprintf(" · %d MB", (size+500_000)/1_000_000)
	}
	return s
}

// fetchTag reads one release by tag; ok is false on any failure.
func (r *ReleaseResolver) fetchTag(ctx context.Context, tag string) (ghRelease, bool) {
	u := fmt.Sprintf("%s/repos/%s/%s/releases/tags/%s", r.apiBase, url.PathEscape(r.owner), url.PathEscape(r.repo), url.PathEscape(tag))
	req, err := http.NewRequestWithContext(ctx, "GET", u, nil)
	if err != nil {
		return ghRelease{}, false
	}
	req.Header.Set("User-Agent", "app-server")
	req.Header.Set("Accept", "application/vnd.github+json")
	res, err := r.client.Do(req)
	if err != nil {
		return ghRelease{}, false
	}
	defer res.Body.Close()
	if res.StatusCode != 200 {
		return ghRelease{}, false
	}
	var rel ghRelease
	if json.NewDecoder(io.LimitReader(res.Body, 1<<20)).Decode(&rel) != nil {
		return ghRelease{}, false
	}
	return rel, true
}
