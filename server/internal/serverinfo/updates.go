package serverinfo

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"math/rand/v2"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/config"
)

const (
	checkEvery     = 12 * time.Hour
	checkFirstWait = 30 * time.Second
	checkTimeout   = 30 * time.Second
	maxReleaseBody = 1 << 20
)

// Asset is one downloadable file of a release.
type Asset struct {
	URL    string
	SHA256 string // lower-case hex, or "" when GitHub gave no usable digest
}

// Release is the latest published release the checker has seen. Version has no
// leading "v". URL is the release page, or "" when it is not on the configured
// repository. Mac is nil when there is no Mac download on the repository.
type Release struct {
	Version string
	URL     string
	Mac     *Asset
}

// Checker looks for a newer release of the project on GitHub. The server never
// updates itself: this only remembers what the latest release is. It makes no
// request at all when the switch (APP_UPDATE_CHECK) is off.
type Checker struct {
	// Client is the HTTP client; tests replace it. Redirects to anything but
	// https are refused whichever client is used.
	Client *http.Client

	on         bool
	url        string
	downloads  string // the only prefix a download URL may have
	pages      string // the only prefix a release page URL may have
	log        *slog.Logger
	firstDelay time.Duration

	mu     sync.Mutex
	latest Release
	have   bool
}

// NewChecker returns a Checker for cfg.
func NewChecker(cfg config.Config, log *slog.Logger) *Checker {
	if log == nil {
		log = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	base := "https://github.com/" + cfg.UpdateRepo + "/"
	return &Checker{
		Client:     &http.Client{},
		on:         cfg.UpdateCheck,
		url:        cfg.UpdateURL,
		downloads:  base + "releases/download/",
		pages:      base + "releases/",
		log:        log,
		firstDelay: checkFirstWait,
	}
}

// Enabled reports whether the checker is switched on.
func (c *Checker) Enabled() bool { return c.on }

// Latest returns the latest release seen, and whether there is one. A failed
// check keeps the last good result.
func (c *Checker) Latest() (Release, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.latest, c.have
}

// Run checks shortly after start and then about every 12 hours, until ctx is
// done. With the switch off it returns at once and sends nothing.
func (c *Checker) Run(ctx context.Context) {
	if !c.on {
		return
	}
	wait := c.firstDelay
	for {
		t := time.NewTimer(wait)
		select {
		case <-ctx.Done():
			t.Stop()
			return
		case <-t.C:
		}
		if err := c.Check(ctx); err != nil && ctx.Err() == nil {
			c.log.Debug("update check failed", "err", err)
		}
		// 12 hours, give or take 10 percent, so servers do not all call together.
		wait = checkEvery + time.Duration((rand.Float64()*0.2-0.1)*float64(checkEvery))
	}
}

type releaseDoc struct {
	TagName string `json:"tag_name"`
	Draft   bool   `json:"draft"`
	HTMLURL string `json:"html_url"`
	Assets  []struct {
		Name string `json:"name"`
		URL  string `json:"browser_download_url"`
		// Digest looks like "sha256:<hex>"; GitHub may leave it out.
		Digest string `json:"digest"`
	} `json:"assets"`
}

// Check asks for the latest release once and, on success, remembers it. On
// failure the previous result stays. It does nothing and returns an error when
// the switch is off.
func (c *Checker) Check(ctx context.Context) error {
	if !c.on {
		return errors.New("update check is off")
	}
	ctx, cancel := context.WithTimeout(ctx, checkTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, c.url, nil)
	if err != nil {
		return err
	}
	// A plain product name and version: nothing that identifies this server.
	req.Header.Set("User-Agent", "AppServer/"+Version())
	req.Header.Set("Accept", "application/vnd.github+json")
	client := *c.Client
	client.Timeout = checkTimeout
	client.CheckRedirect = func(r *http.Request, via []*http.Request) error {
		if r.URL.Scheme != "https" {
			return errors.New("redirect to a non-https URL refused")
		}
		if len(via) >= 5 {
			return errors.New("too many redirects")
		}
		return nil
	}
	res, err := client.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return fmt.Errorf("release check: status %d", res.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(res.Body, maxReleaseBody+1))
	if err != nil {
		return err
	}
	if len(body) > maxReleaseBody {
		return errors.New("release check: response too large")
	}
	doc, err := pickRelease(body)
	if err != nil {
		return err
	}
	rel, err := c.fromDoc(doc)
	if err != nil {
		return err
	}
	c.mu.Lock()
	c.latest, c.have = rel, true
	c.mu.Unlock()
	return nil
}

// pickRelease reads either one release (an APP_UPDATE_URL pointing at /releases/latest)
// or a release list (the default), where it takes the highest app version that is not a
// draft. Pre-releases count: the app releases are published as pre-releases, and the
// repository also holds releases that are not app versions (the WebRTC binaries).
func pickRelease(body []byte) (releaseDoc, error) {
	if t := bytes.TrimSpace(body); len(t) == 0 || t[0] != '[' {
		var doc releaseDoc
		if err := json.Unmarshal(body, &doc); err != nil {
			return releaseDoc{}, fmt.Errorf("release check: %w", err)
		}
		return doc, nil
	}
	var docs []releaseDoc
	if err := json.Unmarshal(body, &docs); err != nil {
		return releaseDoc{}, fmt.Errorf("release check: %w", err)
	}
	var best releaseDoc
	found := false
	for _, d := range docs {
		if d.Draft || !strings.HasPrefix(d.TagName, "v") {
			continue
		}
		if _, ok := parseVersion(d.TagName); !ok {
			continue
		}
		if !found || IsNewer(trimV(d.TagName), trimV(best.TagName)) {
			best, found = d, true
		}
	}
	if !found {
		return releaseDoc{}, errors.New("release check: no app release in the list")
	}
	return best, nil
}

func (c *Checker) fromDoc(doc releaseDoc) (Release, error) {
	if _, ok := parseVersion(doc.TagName); !ok {
		return Release{}, errors.New("release check: no usable tag_name")
	}
	rel := Release{Version: trimV(doc.TagName)}
	if strings.HasPrefix(doc.HTMLURL, c.pages) && cleanURL(doc.HTMLURL) {
		rel.URL = doc.HTMLURL
	}
	for _, a := range doc.Assets {
		if strings.HasSuffix(a.Name, "-mac.dmg") && c.allowedDownload(a.URL) {
			rel.Mac = &Asset{URL: a.URL, SHA256: digestHex(a.Digest)}
			break
		}
	}
	return rel, nil
}

// allowedDownload accepts only a file under this repository's release
// downloads, over https.
func (c *Checker) allowedDownload(u string) bool {
	return strings.HasPrefix(u, c.downloads) && len(u) > len(c.downloads) && cleanURL(u)
}

// cleanURL rejects URLs with a path trick, query, fragment or control
// character, so a prefix check means what it looks like.
func cleanURL(u string) bool {
	if strings.Contains(u, "..") || strings.ContainsAny(u, "?#\\ ") {
		return false
	}
	for _, r := range u {
		if r < 0x21 || r > 0x7e {
			return false
		}
	}
	return true
}

// digestHex returns the hex of a "sha256:<64 hex>" digest in lower case, or "".
func digestHex(d string) string {
	h, ok := strings.CutPrefix(d, "sha256:")
	if !ok || len(h) != 64 {
		return ""
	}
	h = strings.ToLower(h)
	for _, r := range h {
		if (r < '0' || r > '9') && (r < 'a' || r > 'f') {
			return ""
		}
	}
	return h
}
