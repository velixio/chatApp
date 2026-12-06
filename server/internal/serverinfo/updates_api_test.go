package serverinfo_test

import (
	"testing"

	"github.com/drag0n-flyer/myApp/server/internal/serverinfo"
	"github.com/drag0n-flyer/myApp/server/internal/testkit"
)

type fakeSource struct {
	rel serverinfo.Release
	ok  bool
}

func (f fakeSource) Latest() (serverinfo.Release, bool) { return f.rel, f.ok }

func TestUpdatesEndpoint(t *testing.T) {
	cur := serverinfo.Version()
	for name, tc := range map[string]struct {
		src  fakeSource
		want string
	}{
		"unknown": {fakeSource{}, `{"server":{"current":"` + cur + `","latest":""}}`},
		"newer with mac": {
			fakeSource{serverinfo.Release{Version: "0.2.0", Mac: &serverinfo.Asset{URL: "https://github.com/o/r/releases/download/v0.2.0/App-v0.2.0-mac.dmg", SHA256: "ab"}}, true},
			`{"server":{"current":"` + cur + `","latest":"0.2.0"},"mac":{"version":"0.2.0","url":"https://github.com/o/r/releases/download/v0.2.0/App-v0.2.0-mac.dmg","sha256":"ab"}}`,
		},
		"no mac asset": {
			fakeSource{serverinfo.Release{Version: "0.2.0"}, true},
			`{"server":{"current":"` + cur + `","latest":"0.2.0"}}`,
		},
		"mac without digest": {
			fakeSource{serverinfo.Release{Version: "0.2.0", Mac: &serverinfo.Asset{URL: "https://github.com/o/r/releases/download/v0.2.0/m-mac.dmg"}}, true},
			`{"server":{"current":"` + cur + `","latest":"0.2.0"},"mac":{"version":"0.2.0","url":"https://github.com/o/r/releases/download/v0.2.0/m-mac.dmg","sha256":""}}`,
		},
	} {
		t.Run(name, func(t *testing.T) {
			d, _ := testkit.NewDeps(t)
			m := serverinfo.New(d)
			m.SetUpdateSource(tc.src)
			c := testkit.Serve(t, d, m)
			res := c.Do(nil, "GET", "/v1/updates", nil)
			if res.Status != 200 {
				t.Fatal(res.Status, string(res.Body))
			}
			if string(res.Body) != tc.want && !jsonEqual(t, res.Body, tc.want) {
				t.Errorf("body %s\nwant %s", res.Body, tc.want)
			}
			if got := res.Header.Get("Cache-Control"); got != "public, max-age=300" {
				t.Errorf("cache-control %q", got)
			}
			if got := res.Header.Get("Content-Type"); got != "application/json" && got != "application/json; charset=utf-8" {
				t.Errorf("content type %q", got)
			}
		})
	}
}

func jsonEqual(t *testing.T, got []byte, want string) bool {
	t.Helper()
	a, b := decode(t, string(got)), decode(t, want)
	return len(a) == len(b) && sameJSON(a, b)
}

func sameJSON(a, b map[string]any) bool {
	for k, av := range a {
		bv, ok := b[k]
		if !ok {
			return false
		}
		am, aIsMap := av.(map[string]any)
		bm, bIsMap := bv.(map[string]any)
		if aIsMap != bIsMap || (aIsMap && (len(am) != len(bm) || !sameJSON(am, bm))) || (!aIsMap && av != bv) {
			return false
		}
	}
	return true
}

func TestUpdateStatus(t *testing.T) {
	d, _ := testkit.NewDeps(t)
	d.Config.UpdateRepo = "o/r"
	m := serverinfo.New(d)
	m.SetUpdateSource(fakeSource{serverinfo.Release{Version: "99.0.0", URL: "https://github.com/o/r/releases/tag/v99.0.0"}, true})
	st := m.UpdateStatus()
	if !st.Available || st.Latest != "99.0.0" || st.Current != serverinfo.Version() || st.URL == "" ||
		st.UpgradeURL != "https://github.com/o/r/blob/main/docs/server/admin-guide.md#backups-restore-upgrade-rollback" {
		t.Errorf("%+v", st)
	}
	m.SetUpdateSource(fakeSource{serverinfo.Release{Version: serverinfo.Version()}, true})
	if m.UpdateStatus().Available {
		t.Error("same version reported as available")
	}
	m.SetUpdateSource(fakeSource{})
	if s := m.UpdateStatus(); s.Available || s.Latest != "" {
		t.Errorf("%+v", s)
	}
}
