package social_test

import (
	"context"
	"testing"

	"github.com/drag0n-flyer/myApp/server/internal/core"
	"github.com/drag0n-flyer/myApp/server/internal/testkit"
)

func shareConversation(t *testing.T, d core.Deps, a, b string) string {
	t.Helper()
	ctx := context.Background()
	var id string
	if err := d.DB.QueryRow(ctx, `insert into conversations (id, mode) values (gen_random_uuid(), 'e2ee') returning id`).Scan(&id); err != nil {
		t.Fatal(err)
	}
	if _, err := d.DB.Exec(ctx, `insert into conversation_accounts (conversation_id, account_id) values ($1, $2), ($1, $3)`, id, a, b); err != nil {
		t.Fatal(err)
	}
	return id
}

// sendFrom records that p sent a message into the conversation, the way
// postMessage does (a client_messages row for the sending device).
func sendFrom(t *testing.T, d core.Deps, p core.Principal, conv string) {
	t.Helper()
	if _, err := d.DB.Exec(context.Background(),
		`insert into client_messages (device_id, conversation_id, client_msg_id, seq) values ($1, $2, 'm1', 1)`,
		p.DeviceID, conv); err != nil {
		t.Fatal(err)
	}
}

func randomID(t *testing.T, d core.Deps) string {
	t.Helper()
	var id string
	if err := d.DB.QueryRow(context.Background(), `select gen_random_uuid()::text`).Scan(&id); err != nil {
		t.Fatal(err)
	}
	return id
}

func TestAccountProfile(t *testing.T) {
	c, d := setup(t)
	me := testkit.Account(t, d, "bob")
	ana := testkit.Account(t, d, "ana")
	zed := testkit.Account(t, d, "zed")
	conv := shareConversation(t, d, me.AccountID, ana.AccountID)
	sendFrom(t, d, ana, conv)

	var f found
	res := c.Do(&me, "GET", "/v1/accounts/"+me.AccountID+"/profile", nil)
	if res.Status != 200 {
		t.Fatalf("own: %s", res)
	}
	res.Decode(t, &f)
	if f.AccountID != me.AccountID || f.Username != "bob" {
		t.Fatalf("own got %+v", f)
	}

	res = c.Do(&me, "GET", "/v1/accounts/"+ana.AccountID+"/profile", nil)
	if res.Status != 200 {
		t.Fatalf("shared: %s", res)
	}
	f = found{}
	res.Decode(t, &f)
	if f.AccountID != ana.AccountID || f.Username != "ana" {
		t.Fatalf("shared got %+v", f)
	}

	noShare := c.Do(&me, "GET", "/v1/accounts/"+zed.AccountID+"/profile", nil)
	unknown := c.Do(&me, "GET", "/v1/accounts/"+randomID(t, d)+"/profile", nil)
	malformed := c.Do(&me, "GET", "/v1/accounts/not-an-id/profile", nil)
	if noShare.Status != 404 || unknown.Status != 404 || malformed.Status != 404 {
		t.Fatalf("noShare=%s unknown=%s malformed=%s", noShare, unknown, malformed)
	}
	if string(noShare.Body) != string(unknown.Body) || string(noShare.Body) != string(malformed.Body) {
		t.Fatalf("bodies differ: %q %q %q", noShare.Body, unknown.Body, malformed.Body)
	}

	if res := c.DoToken("", "GET", "/v1/accounts/"+ana.AccountID+"/profile", nil); res.Status != 401 {
		t.Fatalf("unauthenticated: %s", res)
	}
}

func TestAccountProfileBlocked(t *testing.T) {
	c, d := setup(t)
	me := testkit.Account(t, d, "bob")
	ana := testkit.Account(t, d, "ana")
	conv := shareConversation(t, d, me.AccountID, ana.AccountID)
	sendFrom(t, d, ana, conv)
	if res := c.Do(&ana, "PUT", "/v1/blocks/"+me.AccountID, nil); res.Status/100 != 2 {
		t.Fatalf("block: %s", res)
	}
	if res := c.Do(&me, "GET", "/v1/accounts/"+ana.AccountID+"/profile", nil); res.Status != 404 {
		t.Fatalf("blocked by them: %s", res)
	}
	if res := c.Do(&ana, "GET", "/v1/accounts/"+me.AccountID+"/profile", nil); res.Status != 404 {
		t.Fatalf("blocker side: %s", res)
	}
}

func TestAccountProfileNeedsTargetToHaveSent(t *testing.T) {
	c, d := setup(t)
	attacker := testkit.Account(t, d, "eve")
	victim := testkit.Account(t, d, "vic")
	conv := shareConversation(t, d, attacker.AccountID, victim.AccountID)
	path := "/v1/accounts/" + victim.AccountID + "/profile"

	if res := c.Do(&attacker, "GET", path, nil); res.Status != 404 {
		t.Fatalf("victim has sent nothing: %s", res)
	}
	sendFrom(t, d, attacker, conv) // the attacker's own message must not count
	if res := c.Do(&attacker, "GET", path, nil); res.Status != 404 {
		t.Fatalf("attacker sent: %s", res)
	}
	sendFrom(t, d, victim, conv)
	if res := c.Do(&attacker, "GET", path, nil); res.Status != 200 {
		t.Fatalf("victim sent: %s", res)
	}
}
