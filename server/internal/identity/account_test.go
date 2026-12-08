package identity_test

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"regexp"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/core"
	"github.com/drag0n-flyer/myApp/server/internal/core/coretest"
	"github.com/drag0n-flyer/myApp/server/internal/identity/softauth"
	"github.com/drag0n-flyer/myApp/server/internal/testkit"
)

func (e *signupEnv) emailStart(t *testing.T, email string) *testkit.Response {
	t.Helper()
	r := e.c.Do(nil, "POST", "/v1/signin/email/start", map[string]string{"email": email})
	e.m.WaitBackground()
	return r
}

func (e *signupEnv) emailFinish(t *testing.T, email, code string) (*session, *testkit.Response) {
	t.Helper()
	r := e.c.Do(nil, "POST", "/v1/signin/email/finish", map[string]string{
		"email": email, "code": code, "deviceName": "My Mac", "platform": "mac"})
	var s session
	if r.Status == 200 {
		r.Decode(t, &s)
	}
	return &s, r
}

// emailSignIn signs in by email code and returns the new session.
func (e *signupEnv) emailSignIn(t *testing.T, email string) *session {
	t.Helper()
	if r := e.emailStart(t, email); r.Status != 202 {
		t.Fatalf("start: %s", r)
	}
	code := regexp.MustCompile(`is (\d{6})\.`).FindStringSubmatch(e.f.Mail.Last().Body)[1]
	s, r := e.emailFinish(t, email, code)
	if r.Status != 200 {
		t.Fatalf("finish: %s", r)
	}
	return s
}

func TestEmailSignInStartAlways202(t *testing.T) {
	e := newSignupEnv(t)
	e.signUp(t, "ana")
	e.f.Mail.Sent = nil
	known := e.emailStart(t, "ana@example.org")
	if len(e.f.Mail.Sent) != 1 {
		t.Fatalf("%d mails for known email", len(e.f.Mail.Sent))
	}
	unknown := e.emailStart(t, "nobody@example.org")
	bad := e.emailStart(t, "not an email")
	if len(e.f.Mail.Sent) != 1 {
		t.Fatalf("%d mails after unknown", len(e.f.Mail.Sent))
	}
	for _, r := range []*testkit.Response{known, unknown, bad} {
		if r.Status != 202 || string(r.Body) != string(known.Body) || string(r.Body) != "{}\n" {
			t.Fatalf("response %d %q", r.Status, r.Body)
		}
	}
}

func TestEmailSignInStartLimitLooksTheSame(t *testing.T) {
	e := newSignupEnv(t)
	e.signUp(t, "ana") // used 1 of 3 sends for this email
	e.f.Mail.Sent = nil
	for i := 0; i < 5; i++ {
		if r := e.emailStart(t, "ana@example.org"); r.Status != 202 || string(r.Body) != "{}\n" {
			t.Fatalf("start %d: %s", i, r)
		}
	}
	if len(e.f.Mail.Sent) != 2 {
		t.Fatalf("%d mails, want 2", len(e.f.Mail.Sent))
	}
}

func TestEmailSignInFinish(t *testing.T) {
	e := newSignupEnv(t)
	first, _ := e.signUp(t, "ana")
	e.emailStart(t, "Ana@example.org")
	code := regexp.MustCompile(`is (\d{6})\.`).FindStringSubmatch(e.f.Mail.Last().Body)[1]
	wrong := "000000"
	if code == wrong {
		wrong = "000001"
	}
	if _, r := e.emailFinish(t, "ana@example.org", wrong); r.Status != 400 || r.Code() != "code_invalid" {
		t.Fatalf("wrong: %s", r)
	}
	s, r := e.emailFinish(t, " ANA@example.org ", code)
	if r.Status != 200 || s.AccountID != first.AccountID || s.DeviceID == first.DeviceID {
		t.Fatalf("right: %s", r)
	}
	if _, r := e.emailFinish(t, "ana@example.org", code); r.Status != 400 || r.Code() != "code_invalid" {
		t.Fatalf("code reused: %s", r)
	}
	if e.count(t, `select count(*) from devices where account_id = $1`, first.AccountID) != 2 {
		t.Fatal("want 2 devices")
	}
	// An unknown email gives the same answer for any code.
	if _, r := e.emailFinish(t, "nobody@example.org", "123456"); r.Status != 400 || r.Code() != "code_invalid" {
		t.Fatalf("unknown: %s", r)
	}
}

func TestEmailSignInLocksAfterFiveWrongCodes(t *testing.T) {
	e := newSignupEnv(t)
	e.signUp(t, "ana")
	e.emailStart(t, "ana@example.org")
	code := regexp.MustCompile(`is (\d{6})\.`).FindStringSubmatch(e.f.Mail.Last().Body)[1]
	wrong := "000000"
	if code == wrong {
		wrong = "000001"
	}
	for _, email := range []string{"ana@example.org", "nobody@example.org"} {
		for i := 0; i < 5; i++ {
			if _, r := e.emailFinish(t, email, wrong); r.Code() != "code_invalid" {
				t.Fatalf("%s wrong %d: %s", email, i, r)
			}
		}
		if _, r := e.emailFinish(t, email, code); r.Status != 429 || r.Code() != "rate_limited" {
			t.Fatalf("%s locked: %s", email, r)
		}
	}
}

func TestSignupWithoutPasskeyThenEmailSignIn(t *testing.T) {
	e := newSignupEnv(t)
	id := e.verifiedSignup(t, "ana")
	first, _, _ := e.finish(t, id, nil)
	s := e.emailSignIn(t, "ana@example.org")
	if s.AccountID != first.AccountID || s.SessionToken == "" {
		t.Fatalf("session %+v", s)
	}
}

func TestAddPasskeyAfterRecovery(t *testing.T) {
	e := newSignupEnv(t)
	id := e.verifiedSignup(t, "ana")
	e.finish(t, id, nil)
	s := e.emailSignIn(t, "ana@example.org")
	opts := e.c.DoToken(s.SessionToken, "POST", "/v1/me/passkeys/options", nil)
	a := softauth.New(testRPID, testOrigin)
	r := e.c.DoToken(s.SessionToken, "POST", "/v1/me/passkeys", map[string]any{"credential": json.RawMessage(a.Create(opts.Body))})
	if r.Status != 200 {
		t.Fatalf("add: %s", r)
	}
	if _, status, code := e.signin(t, a, nil); status != 200 {
		t.Fatalf("signin: %d %s", status, code)
	}
}

func TestMe(t *testing.T) {
	e := newSignupEnv(t)
	s, _ := e.signUp(t, "ana")
	r := e.c.DoToken(s.SessionToken, "GET", "/v1/me", nil)
	var raw map[string]any
	r.Decode(t, &raw)
	want := map[string]any{"accountID": s.AccountID, "username": "ana", "email": "ana@example.org", "displayName": "", "findByEmail": false}
	if r.Status != 200 || len(raw) != len(want) {
		t.Fatalf("me: %s", r)
	}
	for k, v := range want {
		if raw[k] != v {
			t.Errorf("%s = %v, want %v", k, raw[k], v)
		}
	}
	if r := e.c.Do(nil, "GET", "/v1/me", nil); r.Status != 401 {
		t.Fatalf("no token: %s", r)
	}
}

func TestDevicesList(t *testing.T) {
	e := newSignupEnv(t)
	d1, _ := e.signUp(t, "ana")
	e.f.Clock.Advance(time.Second) // devices are listed by creation time
	d2 := e.emailSignIn(t, "ana@example.org")
	e.signUp(t, "bob")
	r := e.c.DoToken(d2.SessionToken, "GET", "/v1/devices", nil)
	var out struct {
		Devices []struct {
			ID, Name, Platform, CreatedAt, LastSeenAt string
			Current                                   bool
		}
	}
	r.Decode(t, &out)
	if r.Status != 200 || len(out.Devices) != 2 {
		t.Fatalf("list: %s", r)
	}
	for _, d := range out.Devices {
		if d.Name == "" || d.Platform == "" || d.CreatedAt == "" || d.LastSeenAt == "" {
			t.Errorf("incomplete %+v", d)
		}
		if d.Current != (d.ID == d2.DeviceID) {
			t.Errorf("device %s current=%v", d.ID, d.Current)
		}
	}
	if out.Devices[0].ID != d1.DeviceID {
		t.Error("devices not oldest first")
	}
}

func TestRevokeDevice(t *testing.T) {
	e := newSignupEnv(t)
	d1, _ := e.signUp(t, "ana")
	d2 := e.emailSignIn(t, "ana@example.org")
	other, _ := e.signUp(t, "bob")

	if r := e.c.DoToken(d1.SessionToken, "DELETE", "/v1/devices/"+other.DeviceID, nil); r.Status != 404 || r.Code() != "not_found" {
		t.Fatalf("other account: %s", r)
	}
	if r := e.c.DoToken(d1.SessionToken, "DELETE", "/v1/devices/not-a-uuid", nil); r.Status != 404 {
		t.Fatalf("bad id: %s", r)
	}
	if len(e.f.Live.Disconnected) != 0 {
		t.Fatal("disconnect before revoke")
	}
	if r := e.c.DoToken(d1.SessionToken, "DELETE", "/v1/devices/"+d2.DeviceID, nil); r.Status != 204 {
		t.Fatalf("revoke: %s", r)
	}
	if _, err := e.m.Verify(context.Background(), d2.SessionToken); !errors.Is(err, core.ErrNotFound) {
		t.Fatalf("revoked token: %v", err)
	}
	if got := e.f.Live.Disconnected; len(got) != 1 || got[0] != (coretest.Disconnect{DeviceID: d2.DeviceID, Code: 4003}) {
		t.Fatalf("disconnected %+v", got)
	}
	ev := e.f.Notify.Events(d1.DeviceID)
	if len(ev) != 1 || ev[0].Type != "device.revoked" || ev[0].Data.(map[string]string)["deviceID"] != d2.DeviceID {
		t.Fatalf("events %+v", ev)
	}
	if len(e.f.Notify.Events(d2.DeviceID)) != 0 {
		t.Fatal("revoked device notified")
	}
	if r := e.c.DoToken(d2.SessionToken, "GET", "/v1/me", nil); r.Status != 401 {
		t.Fatalf("revoked token: %s", r)
	}
	if _, err := e.m.Verify(context.Background(), d1.SessionToken); err != nil {
		t.Fatal(err)
	}
}

func TestDeleteAccount(t *testing.T) {
	e := newSignupEnv(t)
	d1, _ := e.signUp(t, "ana")
	d2 := e.emailSignIn(t, "ana@example.org")
	bob, _ := e.signUp(t, "bob")
	if r := e.c.DoToken(d1.SessionToken, "DELETE", "/v1/me", nil); r.Status != 204 {
		t.Fatalf("delete: %s", r)
	}
	got := map[string]int{}
	for _, d := range e.f.Live.Disconnected {
		got[d.DeviceID] = d.Code
	}
	if len(got) != 2 || got[d1.DeviceID] != 4003 || got[d2.DeviceID] != 4003 {
		t.Fatalf("disconnected %+v", e.f.Live.Disconnected)
	}
	if e.count(t, `select count(*) from accounts where username = 'ana'`) != 0 {
		t.Fatal("account row remains")
	}
	for _, table := range []string{"devices", "sessions", "passkeys"} {
		if e.count(t, `select count(*) from `+table+` where account_id = $1`, d1.AccountID) != 0 {
			t.Fatalf("%s rows remain", table)
		}
	}
	if e.count(t, `select count(*) from accounts where id = $1`, bob.AccountID) != 1 {
		t.Fatal("other account affected")
	}
	r := e.c.Do(nil, "GET", "/v1/usernames/ana", nil)
	var out struct{ Available bool }
	r.Decode(t, &out)
	if !out.Available {
		t.Fatal("username not released")
	}
	if _, err := e.m.Verify(context.Background(), d1.SessionToken); !errors.Is(err, core.ErrNotFound) {
		t.Fatalf("token of deleted account: %v", err)
	}
}

type deviceSpy struct {
	mu  sync.Mutex
	got []string
}

func (s *deviceSpy) DeviceCreated(_ context.Context, accountID, deviceID string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.got = append(s.got, accountID+" "+deviceID)
}

func (s *deviceSpy) has(accountID, deviceID string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return slices.Contains(s.got, accountID+" "+deviceID)
}

// Every way of getting a device tells the observer, once the commit is done.
func TestNewDeviceTellsDeviceObserver(t *testing.T) {
	spy := &deviceSpy{}
	e := newSignupEnv(t, func(d *core.Deps) { d.Devices = spy })
	first, _ := e.signUp(t, "ana")
	e.m.WaitBackground()
	if !spy.has(first.AccountID, first.DeviceID) {
		t.Fatalf("sign-up: %v", spy.got)
	}
	s := e.emailSignIn(t, "ana@example.org")
	e.m.WaitBackground()
	if !spy.has(s.AccountID, s.DeviceID) {
		t.Fatalf("email sign-in: %v", spy.got)
	}
	// Device link.
	l := e.linkStart(t)
	if r := e.approve(first.SessionToken, l, l.Secret, "aGk"); r.Status != 204 {
		t.Fatalf("approve: %s", r)
	}
	var out session
	e.claim(l).Decode(t, &out)
	e.m.WaitBackground()
	if out.DeviceID == "" || !spy.has(first.AccountID, out.DeviceID) {
		t.Fatalf("link: %v", spy.got)
	}
	// Lab session.
	d, m, cmd := labCmdWith(t, spy)
	var buf bytes.Buffer
	if err := cmd(context.Background(), []string{"--username", "lab", "--device", "x", "--platform", "mac"}, &buf); err != nil {
		t.Fatal(err)
	}
	m.WaitBackground()
	f := strings.Fields(buf.String())
	if !spy.has(f[0], f[1]) {
		t.Fatalf("lab: %v", spy.got)
	}
	_ = d
}

func TestPasskeySignInTellsDeviceObserver(t *testing.T) {
	spy := &deviceSpy{}
	e := newSignupEnv(t, func(d *core.Deps) { d.Devices = spy })
	_, a := e.signUp(t, "ana")
	s, status, code := e.signin(t, a, nil)
	if status != 200 {
		t.Fatalf("signin: %d %s", status, code)
	}
	e.m.WaitBackground()
	if !spy.has(s.AccountID, s.DeviceID) {
		t.Fatalf("passkey sign-in: %v", spy.got)
	}
}

func (e *signupEnv) deviceCount(t *testing.T, acct string) int {
	t.Helper()
	var n int
	if err := e.d.DB.QueryRow(context.Background(), `select count(*) from devices where account_id = $1`, acct).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

// An account holds at most 10 devices. The 11th sign-in first drops the stale
// device that was seen longest ago; with none stale it is refused.
func TestDeviceCap(t *testing.T) {
	e := newSignupEnv(t)
	first, _ := e.signUp(t, "ana")
	for i := 1; i < 10; i++ {
		testkit.Device(t, e.d, first.AccountID, "mac")
	}
	if n := e.deviceCount(t, first.AccountID); n != 10 {
		t.Fatalf("setup: %d", n)
	}
	if r := e.emailStart(t, "ana@example.org"); r.Status != 202 {
		t.Fatal(r)
	}
	code := regexp.MustCompile(`is (\d{6})\.`).FindStringSubmatch(e.f.Mail.Last().Body)[1]
	_, r := e.emailFinish(t, "ana@example.org", code)
	if r.Status != 409 || r.Code() != "too_many_devices" {
		t.Fatalf("11th device: %s", r)
	}
	if n := e.deviceCount(t, first.AccountID); n != 10 {
		t.Fatalf("refused sign-in changed devices: %d", n)
	}
	// Make two stale; the older one goes.
	rows, err := e.d.DB.Query(context.Background(), `select id::text from devices where account_id = $1 and id <> $2 order by id limit 2`, first.AccountID, first.DeviceID)
	if err != nil {
		t.Fatal(err)
	}
	var ids []string
	for rows.Next() {
		var id string
		rows.Scan(&id)
		ids = append(ids, id)
	}
	rows.Close()
	e.d.DB.Exec(context.Background(), `update devices set last_seen_at = $2 where id = $1`, ids[0], e.f.Clock.Now().Add(-40*24*time.Hour))
	e.d.DB.Exec(context.Background(), `update devices set last_seen_at = $2 where id = $1`, ids[1], e.f.Clock.Now().Add(-35*24*time.Hour))
	s := e.emailSignIn(t, "ana@example.org")
	if n := e.deviceCount(t, first.AccountID); n != 10 {
		t.Fatalf("after: %d", n)
	}
	var gone0, gone1, newDev int
	e.d.DB.QueryRow(context.Background(), `select count(*) from devices where id = $1`, ids[0]).Scan(&gone0)
	e.d.DB.QueryRow(context.Background(), `select count(*) from devices where id = $1`, ids[1]).Scan(&gone1)
	e.d.DB.QueryRow(context.Background(), `select count(*) from devices where id = $1`, s.DeviceID).Scan(&newDev)
	if gone0 != 0 || gone1 != 1 || newDev != 1 {
		t.Fatalf("oldest stale kept=%d, other stale kept=%d, new=%d", gone0, gone1, newDev)
	}
}
