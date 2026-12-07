package admin

import (
	"bytes"
	"testing"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/testkit"
)

func TestAdminPhoto(t *testing.T) {
	m, d, _ := newAccountEnv(t)
	ana := testkit.Account(t, d, "ana")
	bob := testkit.Account(t, d, "bob")
	path := "/admin/api/accounts/" + ana.AccountID + "/photo"
	if rec := call(t, m, "GET", path, nil); rec.Code != 404 || errCode(rec) != "not_found" {
		t.Fatalf("none: %d %s", rec.Code, rec.Body.String())
	}
	var list struct {
		Accounts []struct {
			Username       string
			HasPhoto       bool
			PhotoUpdatedAt *time.Time
		}
	}
	decodeBody(t, call(t, m, "GET", "/admin/api/accounts", nil), &list)
	if len(list.Accounts) != 2 {
		t.Fatalf("accounts %+v", list)
	}
	for _, a := range list.Accounts {
		if a.HasPhoto || a.PhotoUpdatedAt != nil {
			t.Errorf("%s has photo before upload", a.Username)
		}
	}
	jpg := []byte{0xFF, 0xD8, 0xFF, 1, 2, 3}
	mustExec(t, d, `insert into account_photos (account_id, jpeg, updated_at) values ($1, $2, $3)`, ana.AccountID, jpg, d.Now())
	rec := call(t, m, "GET", path, nil)
	if rec.Code != 200 || !bytes.Equal(rec.Body.Bytes(), jpg) {
		t.Fatalf("photo: %d %v", rec.Code, rec.Body.Bytes())
	}
	for k, v := range map[string]string{"Content-Type": "image/jpeg", "Cache-Control": "private, no-store", "X-Content-Type-Options": "nosniff"} {
		if got := rec.Header().Get(k); got != v {
			t.Errorf("%s = %q, want %q", k, got, v)
		}
	}
	if rec := call(t, m, "GET", "/admin/api/accounts/"+bob.AccountID+"/photo", nil); rec.Code != 404 {
		t.Errorf("bob: %d", rec.Code)
	}
	if rec := call(t, m, "GET", "/admin/api/accounts/nope/photo", nil); rec.Code != 404 {
		t.Errorf("bad id: %d", rec.Code)
	}
	decodeBody(t, call(t, m, "GET", "/admin/api/accounts", nil), &list)
	for _, a := range list.Accounts {
		if want := a.Username == "ana"; a.HasPhoto != want || (a.PhotoUpdatedAt != nil) != want {
			t.Errorf("%s: hasPhoto %v updated %v", a.Username, a.HasPhoto, a.PhotoUpdatedAt)
		}
	}
	var one struct {
		HasPhoto       bool
		PhotoUpdatedAt *time.Time
	}
	decodeBody(t, call(t, m, "GET", "/admin/api/accounts/"+ana.AccountID, nil), &one)
	if !one.HasPhoto || one.PhotoUpdatedAt == nil {
		t.Errorf("detail %+v", one)
	}
	if rowCount(t, d, `select count(*) from admin_audit where action like 'account.photo%'`) != 0 {
		t.Error("viewing a photo was audited")
	}
}

func TestAdminPhotoNeedsSession(t *testing.T) {
	m, d, _ := newAccountEnv(t)
	ana := testkit.Account(t, d, "ana")
	mustExec(t, d, `insert into account_photos (account_id, jpeg, updated_at) values ($1, '\xffd8ff', now())`, ana.AccountID)
	w := serveReq(m.Handler(), req("GET", "/admin/api/accounts/"+ana.AccountID+"/photo", "", nil))
	if w.Code != 401 {
		t.Fatalf("no session: %d", w.Code)
	}
}
