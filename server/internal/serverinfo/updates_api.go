package serverinfo

import (
	"net/http"

	"github.com/drag0n-flyer/myApp/server/internal/httpx"
)

// UpdateSource is where the module reads the latest release; tests replace it.
type UpdateSource interface {
	Latest() (Release, bool)
}

// SetUpdateSource replaces the release source (for tests).
func (m *Module) SetUpdateSource(s UpdateSource) { m.updates = s }

// UpdateStatus is what the admin dashboard shows: whether a newer release
// exists. It only informs; nothing here changes the server.
type UpdateStatus struct {
	Current    string
	Latest     string // "" when unknown or the check is off
	Available  bool
	URL        string // release notes page on the configured repository, or ""
	UpgradeURL string // the upgrade section of the admin guide
}

// UpdateStatus returns the current update notice.
func (m *Module) UpdateStatus() UpdateStatus {
	st := UpdateStatus{Current: Version(),
		UpgradeURL: "https://github.com/" + m.d.Config.UpdateRepo + "/blob/main/docs/server/admin-guide.md#backups-restore-upgrade-rollback"}
	if r, ok := m.updates.Latest(); ok {
		st.Latest, st.URL = r.Version, r.URL
		st.Available = IsNewer(r.Version, st.Current)
	}
	return st
}

// updatesHandler answers GET /v1/updates for the apps, so they ask their own
// server and no third party sees the user's address on each check.
func (m *Module) updatesHandler(w http.ResponseWriter, _ *http.Request) error {
	type obj = map[string]any
	server := obj{"current": Version(), "latest": ""}
	out := obj{"server": server}
	if r, ok := m.updates.Latest(); ok {
		server["latest"] = r.Version
		if r.Mac != nil {
			out["mac"] = obj{"version": r.Version, "url": r.Mac.URL, "sha256": r.Mac.SHA256}
		}
	}
	w.Header().Set("Cache-Control", "public, max-age=300")
	httpx.JSON(w, http.StatusOK, out)
	return nil
}
