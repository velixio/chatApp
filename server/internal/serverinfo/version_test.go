package serverinfo

import "testing"

func TestVersionParses(t *testing.T) {
	// Not pinned to a number: the VERSION file is bumped with each release.
	if _, ok := parseVersion(Version()); !ok {
		t.Fatalf("Version() = %q", Version())
	}
}

func TestIsNewer(t *testing.T) {
	for _, tc := range []struct {
		latest, cur string
		want        bool
	}{
		{"v0.10.0", "0.9.3", true},
		{"0.2.0", "0.1.0", true},
		{"v0.2.0", "v0.2.0", false},
		{"0.2", "0.2.0", false},
		{"0.2.1", "0.2", true},
		{"0.1.0", "0.2.0", false},
		{"1.0.0", "0.99.99", true},
		{"0.2.0-rc1", "0.1.0", true},
		{"", "0.1.0", false},
		{"banana", "0.1.0", false},
		{"0.2.0", "banana", false},
		{"0..1", "0.1.0", false},
		{"v", "0.1.0", false},
		{"1.2.x", "1.0.0", false},
		{"99999999999.0.0", "1.0.0", false},
	} {
		if got := IsNewer(tc.latest, tc.cur); got != tc.want {
			t.Errorf("IsNewer(%q,%q)=%v want %v", tc.latest, tc.cur, got, tc.want)
		}
	}
}
