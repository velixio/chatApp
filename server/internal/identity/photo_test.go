package identity_test

import (
	"bytes"
	"context"
	"testing"

	"github.com/drag0n-flyer/myApp/server/internal/testkit"
)

func jpegBody(n int) []byte {
	b := bytes.Repeat([]byte{7}, n)
	copy(b, []byte{0xFF, 0xD8, 0xFF})
	return b
}

func (e *signupEnv) putPhoto(token string, body []byte, ctype string) *testkit.Response {
	return e.c.DoHeader(token, "PUT", "/v1/me/photo", body, "Content-Type", ctype)
}

func (e *signupEnv) photo(t *testing.T, accountID string) (b []byte, found bool) {
	t.Helper()
	err := e.d.DB.QueryRow(context.Background(), `select jpeg from account_photos where account_id = $1`, accountID).Scan(&b)
	return b, err == nil
}

func TestPhotoPutReplaceDelete(t *testing.T) {
	e := newSignupEnv(t)
	s, _ := e.signUp(t, "ana")
	first := jpegBody(100)
	if r := e.putPhoto(s.SessionToken, first, "image/jpeg"); r.Status != 204 {
		t.Fatal(r)
	}
	if got, ok := e.photo(t, s.AccountID); !ok || !bytes.Equal(got, first) {
		t.Fatal("photo not stored")
	}
	second := jpegBody(24576) // exactly the cap
	if r := e.putPhoto(s.SessionToken, second, "image/jpeg"); r.Status != 204 {
		t.Fatal(r)
	}
	if got, _ := e.photo(t, s.AccountID); !bytes.Equal(got, second) {
		t.Fatal("photo not replaced")
	}
	var n int
	_ = e.d.DB.QueryRow(context.Background(), `select count(*) from account_photos`).Scan(&n)
	if n != 1 {
		t.Fatalf("rows %d", n)
	}
	for i := 0; i < 2; i++ { // idempotent
		if r := e.c.DoToken(s.SessionToken, "DELETE", "/v1/me/photo", nil); r.Status != 204 {
			t.Fatal(r)
		}
	}
	if _, ok := e.photo(t, s.AccountID); ok {
		t.Fatal("photo remains")
	}
}

func TestPhotoValidation(t *testing.T) {
	e := newSignupEnv(t)
	s, _ := e.signUp(t, "ana")
	if r := e.putPhoto(s.SessionToken, jpegBody(24577), "image/jpeg"); r.Status != 413 || r.Code() != "too_large" {
		t.Errorf("over cap: %s", r)
	}
	if r := e.putPhoto(s.SessionToken, append([]byte{0x89, 'P', 'N', 'G'}, make([]byte, 50)...), "image/jpeg"); r.Status != 400 || r.Code() != "bad_request" {
		t.Errorf("not jpeg: %s", r)
	}
	if r := e.putPhoto(s.SessionToken, []byte{0xFF, 0xD8}, "image/jpeg"); r.Status != 400 {
		t.Errorf("short: %s", r)
	}
	if r := e.putPhoto(s.SessionToken, nil, "image/jpeg"); r.Status != 400 {
		t.Errorf("empty: %s", r)
	}
	if r := e.putPhoto(s.SessionToken, jpegBody(100), "image/png"); r.Status != 400 {
		t.Errorf("wrong type: %s", r)
	}
	if _, ok := e.photo(t, s.AccountID); ok {
		t.Fatal("a refused upload stored something")
	}
}

func TestPhotoAuthRequired(t *testing.T) {
	e := newSignupEnv(t)
	if r := e.putPhoto("", jpegBody(10), "image/jpeg"); r.Status != 401 {
		t.Errorf("put: %s", r)
	}
	if r := e.c.DoToken("", "DELETE", "/v1/me/photo", nil); r.Status != 401 {
		t.Errorf("delete: %s", r)
	}
}

func TestPhotoRateLimit(t *testing.T) {
	e := newSignupEnv(t)
	s, _ := e.signUp(t, "ana")
	for i := 0; i < 20; i++ {
		if r := e.putPhoto(s.SessionToken, jpegBody(10), "image/jpeg"); r.Status != 204 {
			t.Fatalf("upload %d: %s", i, r)
		}
	}
	if r := e.putPhoto(s.SessionToken, jpegBody(10), "image/jpeg"); r.Status != 429 || r.Code() != "rate_limited" {
		t.Fatalf("21st: %s", r)
	}
	// Another account is not affected.
	o, _ := e.signUp(t, "bob")
	if r := e.putPhoto(o.SessionToken, jpegBody(10), "image/jpeg"); r.Status != 204 {
		t.Fatalf("other account: %s", r)
	}
}

func TestPhotoRemovedWithAccount(t *testing.T) {
	e := newSignupEnv(t)
	s, _ := e.signUp(t, "ana")
	if r := e.putPhoto(s.SessionToken, jpegBody(10), "image/jpeg"); r.Status != 204 {
		t.Fatal(r)
	}
	if r := e.c.DoToken(s.SessionToken, "DELETE", "/v1/me", nil); r.Status != 204 {
		t.Fatal(r)
	}
	if _, ok := e.photo(t, s.AccountID); ok {
		t.Fatal("photo survived account deletion")
	}
}
