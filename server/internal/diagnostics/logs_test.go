package diagnostics_test

import (
	"bytes"
	"compress/gzip"
	"context"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/testkit"
)

const logsPath = "/v1/diagnostics/logs"

func (e env) line(at time.Time, msg string) map[string]any {
	return map[string]any{"at": at.UTC().Format("2006-01-02T15:04:05.000Z07:00"), "level": "info", "cat": "app.messenger/call", "msg": msg}
}

func (e env) logBody(lines ...map[string]any) map[string]any {
	ls := []any{}
	for _, l := range lines {
		ls = append(ls, l)
	}
	return map[string]any{"platform": "iphone", "appVersion": "0.5.0", "appBuild": "12", "lines": ls}
}

func (e env) logCount(t *testing.T) int {
	t.Helper()
	var n int
	if err := e.d.DB.QueryRow(context.Background(), `select count(*) from device_logs`).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func gz(t *testing.T, b []byte) []byte {
	t.Helper()
	var buf bytes.Buffer
	w := gzip.NewWriter(&buf)
	_, _ = w.Write(b)
	_ = w.Close()
	return buf.Bytes()
}

func TestLogsValidUpload(t *testing.T) {
	e := newEnv(t)
	l := e.line(e.d.Now(), "call connected")
	l["extra"] = "x"
	b := e.logBody(l, e.line(e.d.Now(), "second"))
	b["junk"] = 1
	if r := e.c.Do(&e.dev, "POST", logsPath, b); r.Status != 204 {
		t.Fatalf("status: %s", r)
	}
	var n int
	var level, cat, msg, plat, ver, acc string
	if err := e.d.DB.QueryRow(context.Background(),
		`select count(*) over (), level, cat, msg, platform, app_version, account_id::text from device_logs order by id limit 1`).
		Scan(&n, &level, &cat, &msg, &plat, &ver, &acc); err != nil {
		t.Fatal(err)
	}
	if n != 2 || level != "info" || cat != "app.messenger/call" || msg != "call connected" || plat != "iphone" || ver != "0.5.0" || acc != e.dev.AccountID {
		t.Fatalf("stored %d %s %s %s %s %s %s", n, level, cat, msg, plat, ver, acc)
	}
	if strings.Contains(e.log.String(), "call connected") || !strings.Contains(e.log.String(), "diagnostics logs") {
		t.Fatalf("log = %s", e.log)
	}
}

func TestLogsGzip(t *testing.T) {
	e := newEnv(t)
	raw := []byte(`{"platform":"android","appVersion":"0.5.0","appBuild":"3","lines":[{"at":"` + e.d.Now().Format("2006-01-02T15:04:05.000Z07:00") + `","level":"error","cat":"WebRTC","msg":"boom"}]}`)
	r := e.c.DoHeader(testkit.Token(e.dev), "POST", logsPath, gz(t, raw), "Content-Encoding", "gzip")
	if r.Status != 204 || e.logCount(t) != 1 {
		t.Fatalf("status: %s rows %d", r, e.logCount(t))
	}
	r = e.c.DoHeader(testkit.Token(e.dev), "POST", logsPath, []byte("not gzip"), "Content-Encoding", "gzip")
	if r.Status != 400 || r.Code() != "bad_request" {
		t.Fatalf("bad gzip: %s", r)
	}
}

func TestLogsBadBodies(t *testing.T) {
	e := newEnv(t)
	now := e.d.Now()
	cases := map[string]func(b map[string]any, l map[string]any){
		"platform":   func(b, l map[string]any) { b["platform"] = "palm" },
		"no version": func(b, l map[string]any) { b["appVersion"] = "" },
		"long ver":   func(b, l map[string]any) { b["appVersion"] = strings.Repeat("a", 65) },
		"no lines":   func(b, l map[string]any) { b["lines"] = []any{} },
		"2001 lines": func(b, l map[string]any) {
			ls := []any{}
			for i := 0; i < 2001; i++ {
				ls = append(ls, e.line(now, "x"))
			}
			b["lines"] = ls
		},
	}
	for name, mut := range cases {
		l := e.line(now, "hi")
		b := e.logBody(l)
		mut(b, l)
		if r := e.c.Do(&e.dev, "POST", logsPath, b); r.Status != 400 || r.Code() != "bad_request" {
			t.Errorf("%s: %s", name, r)
		}
	}
	if r := e.c.Do(&e.dev, "POST", logsPath, []byte("{nope")); r.Status != 400 {
		t.Errorf("bad json: %s", r)
	}
	if e.logCount(t) != 0 {
		t.Fatal("rows stored")
	}
}

// One bad line must not lose the batch: it is dropped or fixed, the rest is stored.
func TestLogsBadLineDoesNotLoseBatch(t *testing.T) {
	e := newEnv(t)
	now := e.d.Now()
	mk := func(f func(l map[string]any)) map[string]any { l := e.line(now, "ok"); f(l); return l }
	b := e.logBody(
		e.line(now, "good"),
		mk(func(l map[string]any) { l["level"] = "loud" }),
		mk(func(l map[string]any) { l["at"] = "yesterday" }),
		mk(func(l map[string]any) { delete(l, "cat") }),
		mk(func(l map[string]any) { l["msg"] = 5 }),
		mk(func(l map[string]any) { l["cat"] = "" }),
		mk(func(l map[string]any) { l["cat"] = strings.Repeat("a", 300) }),
		mk(func(l map[string]any) { l["msg"] = "a\u0000b" }),
	)
	if r := e.c.Do(&e.dev, "POST", logsPath, b); r.Status != 204 {
		t.Fatalf("%s", r)
	}
	// good, empty cat (unknown), long cat (cut), NUL (removed)
	if n := e.logCount(t); n != 4 {
		t.Fatalf("rows %d", n)
	}
	var cat, msg string
	if err := e.d.DB.QueryRow(context.Background(), `select (select cat from device_logs where cat='unknown'), (select msg from device_logs where msg like 'a%b')`).Scan(&cat, &msg); err != nil || msg != "ab" {
		t.Fatalf("%v %q", err, msg)
	}
	var cl int
	if err := e.d.DB.QueryRow(context.Background(), `select max(char_length(cat)) from device_logs`).Scan(&cl); err != nil || cl != 200 {
		t.Fatalf("cat len %d %v", cl, err)
	}
}

func TestLogsAllLinesBadStill204(t *testing.T) {
	e := newEnv(t)
	l := e.line(e.d.Now(), "x")
	l["level"] = "loud"
	if r := e.c.Do(&e.dev, "POST", logsPath, e.logBody(l)); r.Status != 204 || e.logCount(t) != 0 {
		t.Fatalf("%s", r)
	}
}

func TestLogsRejectionLogsReason(t *testing.T) {
	e := newEnv(t)
	b := e.logBody(e.line(e.d.Now(), "SECRETTEXT"))
	b["platform"] = "palm"
	if r := e.c.Do(&e.dev, "POST", logsPath, b); r.Status != 400 {
		t.Fatalf("%s", r)
	}
	if !strings.Contains(e.log.String(), "diagnostics logs rejected") || !strings.Contains(e.log.String(), "platform") || strings.Contains(e.log.String(), "SECRETTEXT") {
		t.Fatalf("log = %s", e.log)
	}
}

func TestLogsTwoThousandLinesAccepted(t *testing.T) {
	e := newEnv(t)
	ls := []map[string]any{}
	for i := 0; i < 2000; i++ {
		ls = append(ls, e.line(e.d.Now(), "x"))
	}
	if r := e.c.Do(&e.dev, "POST", logsPath, e.logBody(ls...)); r.Status != 204 || e.logCount(t) != 2000 {
		t.Fatalf("%s rows %d", r, e.logCount(t))
	}
}

func TestLogsMsgCutAt2000Chars(t *testing.T) {
	e := newEnv(t)
	long := strings.Repeat("é", 2500)
	if r := e.c.Do(&e.dev, "POST", logsPath, e.logBody(e.line(e.d.Now(), long))); r.Status != 204 {
		t.Fatalf("%s", r)
	}
	var n int
	if err := e.d.DB.QueryRow(context.Background(), `select char_length(msg) from device_logs`).Scan(&n); err != nil || n != 2000 {
		t.Fatalf("len %d err %v", n, err)
	}
}

func TestLogsOversize(t *testing.T) {
	e := newEnv(t)
	plain := []byte(`{"platform":"iphone","appVersion":"1","appBuild":"1","lines":[{"at":"` + e.d.Now().Format(time.RFC3339) + `","level":"info","cat":"c","msg":"` + strings.Repeat("a", 2<<20+10) + `"}]}`)
	if r := e.c.Do(&e.dev, "POST", logsPath, plain); r.Status != 413 || r.Code() != "too_large" {
		t.Fatalf("plain: %s", r)
	}
	// A gzip bomb: tiny on the wire, over 2 MiB after decompression.
	bomb := gz(t, plain)
	if len(bomb) > 100<<10 {
		t.Fatalf("bomb is %d bytes", len(bomb))
	}
	if r := e.c.DoHeader(testkit.Token(e.dev), "POST", logsPath, bomb, "Content-Encoding", "gzip"); r.Status != 413 || r.Code() != "too_large" {
		t.Fatalf("bomb: %s", r)
	}
	if e.logCount(t) != 0 {
		t.Fatal("rows stored")
	}
}

func TestLogsUnauthenticated(t *testing.T) {
	e := newEnv(t)
	if r := e.c.Do(nil, "POST", logsPath, e.logBody(e.line(e.d.Now(), "x"))); r.Status != 401 {
		t.Fatalf("status: %s", r)
	}
}

func TestLogsRateLimit120PerHour(t *testing.T) {
	e := newEnv(t)
	b := e.logBody(e.line(e.d.Now(), "x"))
	for i := 0; i < 120; i++ {
		if r := e.c.Do(&e.dev, "POST", logsPath, b); r.Status != 204 {
			t.Fatalf("call %d: %s", i, r)
		}
	}
	if r := e.c.Do(&e.dev, "POST", logsPath, b); r.Status != 429 {
		t.Fatalf("121st: %s", r)
	}
}

func TestLogsPurge(t *testing.T) {
	e := newEnv(t)
	now := e.d.Now()
	b := e.logBody(e.line(now.Add(-31*24*time.Hour), "old"), e.line(now.Add(-29*24*time.Hour), "fresh"))
	if r := e.c.Do(&e.dev, "POST", logsPath, b); r.Status != 204 {
		t.Fatalf("%s", r)
	}
	if err := e.m.PurgeOnce(context.Background()); err != nil {
		t.Fatal(err)
	}
	if e.logCount(t) != 1 {
		t.Fatalf("rows = %d", e.logCount(t))
	}
	var msg string
	_ = e.d.DB.QueryRow(context.Background(), `select msg from device_logs`).Scan(&msg)
	if msg != "fresh" {
		t.Fatalf("kept %s", msg)
	}
}

func TestLogsCrashLevelAndLongMsg(t *testing.T) {
	e := newEnv(t)
	now := e.d.Now()
	crash := e.line(now, strings.Repeat("c", 40000))
	crash["level"] = "crash"
	crash["cat"] = "app.crash"
	info := e.line(now, strings.Repeat("i", 3000))
	if r := e.c.Do(&e.dev, "POST", logsPath, e.logBody(crash, info)); r.Status != 204 {
		t.Fatalf("%s", r)
	}
	rows, err := e.d.DB.Query(context.Background(), `select level, char_length(msg) from device_logs order by id`)
	if err != nil {
		t.Fatal(err)
	}
	defer rows.Close()
	var got []string
	for rows.Next() {
		var lv string
		var n int
		if err := rows.Scan(&lv, &n); err != nil {
			t.Fatal(err)
		}
		got = append(got, lv+":"+strconv.Itoa(n))
	}
	if len(got) != 2 || got[0] != "crash:32000" || got[1] != "info:2000" {
		t.Fatalf("%v", got)
	}
}
