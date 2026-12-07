package identity

import (
	"context"
	"regexp"
	"strings"
	"sync"
)

var appVersionRE = regexp.MustCompile(`^(ios|macos|android)/([0-9]{1,4}(?:\.[0-9]{1,4}){1,3})(?: \(([0-9]{1,10})\))?$`)

// ParseAppVersion splits an X-App-Version header ("ios/0.4.3 (57)") into
// platform, version and build (empty when absent). Anything that does not
// match, or is longer than 40 bytes, reports ok false.
func ParseAppVersion(h string) (platform, version, build string, ok bool) {
	if len(h) > 40 {
		return "", "", "", false
	}
	m := appVersionRE.FindStringSubmatch(h)
	if m == nil {
		return "", "", "", false
	}
	return m[1], m[2], m[3], true
}

// appSeenMax bounds the cache of last stored header values. When full it is
// emptied; the cost is one redundant write per active device.
const appSeenMax = 10000

type appSeenCache struct {
	mu sync.Mutex
	m  map[string]string
}

func (c *appSeenCache) same(dev, h string) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.m[dev] == h
}

func (c *appSeenCache) set(dev, h string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.m == nil || len(c.m) >= appSeenMax {
		c.m = make(map[string]string)
	}
	c.m[dev] = h
}

// RecordAppVersion stores the app version a device reports, only when it
// differs from the last value stored. Invalid headers are ignored. A database
// error is logged and dropped: this never fails a request, and costs one small
// update only when the value changes.
func (m *Module) RecordAppVersion(ctx context.Context, deviceID, header string) {
	header = strings.TrimSpace(header)
	platform, version, build, ok := ParseAppVersion(header)
	if !ok || m.appSeen.same(deviceID, header) {
		return
	}
	var b *string
	if build != "" {
		b = &build
	}
	_, err := m.d.DB.Exec(ctx,
		`update devices set app_platform = $2, app_version = $3, app_build = $4, app_seen_at = $5
		 where id = $1 and (app_platform, app_version, app_build) is distinct from ($2::text, $3::text, $4::text)`,
		deviceID, platform, version, b, m.d.Now())
	if err != nil {
		m.d.Log.Warn("record app version failed", "errType", "db")
		return
	}
	m.appSeen.set(deviceID, header)
}
