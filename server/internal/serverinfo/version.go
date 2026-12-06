package serverinfo

import (
	_ "embed"
	"strconv"
	"strings"
)

//go:embed VERSION
var versionFile string

// Version returns the server's release version without a leading "v", for
// example "0.2.0". Bump the VERSION file with each release.
func Version() string { return strings.TrimSpace(versionFile) }

// parseVersion reads a dotted numeric version with an optional leading "v" and
// optional pre-release or build suffix ("1.2.3-rc1" counts as 1.2.3). Each part
// must be a plain number; anything else is not a version.
func parseVersion(s string) ([]int, bool) {
	s = strings.TrimPrefix(strings.TrimSpace(s), "v")
	if i := strings.IndexAny(s, "-+"); i >= 0 {
		s = s[:i]
	}
	if s == "" {
		return nil, false
	}
	var out []int
	for _, p := range strings.Split(s, ".") {
		if p == "" || len(p) > 9 {
			return nil, false
		}
		for _, c := range p {
			if c < '0' || c > '9' {
				return nil, false
			}
		}
		n, _ := strconv.Atoi(p)
		out = append(out, n)
	}
	return out, true
}

// IsNewer reports whether latest is a higher version than current. If either
// side is not a version, it is false.
func IsNewer(latest, current string) bool {
	a, ok1 := parseVersion(latest)
	b, ok2 := parseVersion(current)
	if !ok1 || !ok2 {
		return false
	}
	for i := 0; i < max(len(a), len(b)); i++ {
		var x, y int
		if i < len(a) {
			x = a[i]
		}
		if i < len(b) {
			y = b[i]
		}
		if x != y {
			return x > y
		}
	}
	return false
}

func trimV(s string) string { return strings.TrimPrefix(strings.TrimSpace(s), "v") }
