package diagnostics_test

import (
	"context"
	"encoding/json"
	"strings"
	"testing"

	"github.com/drag0n-flyer/myApp/server/internal/testkit"
)

// A gzip body of repetitive 2,000-character lines is small on the wire and about
// 2 MB stored; the stored-byte quota per device per day stops it.
func TestLogsByteQuotaPerDay(t *testing.T) {
	e := newEnv(t)
	ls := []map[string]any{}
	for i := 0; i < 1000; i++ {
		ls = append(ls, e.line(e.d.Now(), strings.Repeat("a", 2000)))
	}
	raw, err := json.Marshal(e.logBody(ls...))
	if err != nil {
		t.Fatal(err)
	}
	body := gz(t, raw)
	if len(body) > 100<<10 {
		t.Fatalf("body is %d bytes", len(body))
	}
	ok := 0
	for ; ok < 30; ok++ {
		r := e.c.DoHeader(testkit.Token(e.dev), "POST", logsPath, body, "Content-Encoding", "gzip")
		if r.Status == 204 {
			continue
		}
		if r.Status != 429 || r.Code() != "rate_limited" {
			t.Fatalf("upload %d: %s", ok, r)
		}
		break
	}
	// 16 MiB at about 2.02 MB a batch: eight fit, the ninth does not and stores nothing.
	if ok != 8 || e.logCount(t) != 8000 {
		t.Fatalf("accepted %d uploads, %d rows", ok, e.logCount(t))
	}
}

// bigLogs is a gzip body of n lines of the given level and message length.
func (e env) bigLogs(t *testing.T, level string, n, size int) []byte {
	t.Helper()
	ls := []map[string]any{}
	for i := 0; i < n; i++ {
		l := e.line(e.d.Now(), strings.Repeat("a", size))
		l["level"] = level
		ls = append(ls, l)
	}
	raw, err := json.Marshal(e.logBody(ls...))
	if err != nil {
		t.Fatal(err)
	}
	return gz(t, raw)
}

func (e env) postGz(body []byte) int {
	return e.c.DoHeader(testkit.Token(e.dev), "POST", logsPath, body, "Content-Encoding", "gzip").Status
}

// A failed store gives the charge back: the client resends the batch.
func TestLogsQuotaRefundedWhenStoreFails(t *testing.T) {
	e := newEnv(t)
	body := e.bigLogs(t, "info", 1000, 2000)
	ctx := context.Background()
	if _, err := e.d.DB.Exec(ctx, `alter table device_logs rename to device_logs_off`); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 12; i++ { // 12 x 2 MB is more than the day's quota
		if st := e.postGz(body); st != 500 {
			t.Fatalf("failing upload %d: %d", i, st)
		}
	}
	if _, err := e.d.DB.Exec(ctx, `alter table device_logs_off rename to device_logs`); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 8; i++ {
		if st := e.postGz(body); st != 204 {
			t.Fatalf("upload %d after recovery: %d", i, st)
		}
	}
}

func (e env) crashCount(t *testing.T) int {
	t.Helper()
	var n int
	if err := e.d.DB.QueryRow(context.Background(), `select count(*) from device_logs where level = 'crash'`).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

// A spent log quota never blocks crash lines. A batch with crash lines is
// accepted (204, so the apps drop it instead of resending) and keeps only them.
func TestLogsCrashLinesSurviveSpentQuota(t *testing.T) {
	e := newEnv(t)
	body := e.bigLogs(t, "info", 1000, 2000)
	for i := 0; i < 8; i++ {
		if st := e.postGz(body); st != 204 {
			t.Fatalf("fill %d: %d", i, st)
		}
	}
	if st := e.postGz(body); st != 429 {
		t.Fatalf("spent quota, no crash line: %d", st)
	}
	before := e.logCount(t)
	crash := e.line(e.d.Now(), "boom")
	crash["level"] = "crash"
	if r := e.c.Do(&e.dev, "POST", logsPath, e.logBody(crash)); r.Status != 204 {
		t.Fatalf("crash only: %s", r)
	}
	big := strings.Repeat("a", 2000) // the quota has about 0.6 MB left; these do not fit
	mixed := e.logBody(crash, e.line(e.d.Now(), big), e.line(e.d.Now(), big))
	for i := 0; i < 400; i++ {
		mixed["lines"] = append(mixed["lines"].([]any), e.line(e.d.Now(), big))
	}
	if r := e.c.Do(&e.dev, "POST", logsPath, mixed); r.Status != 204 {
		t.Fatalf("mixed: %s", r)
	}
	if got := e.logCount(t) - before; got != 2 || e.crashCount(t) != 2 {
		t.Fatalf("stored %d new rows, %d crash rows; want 2 and 2", got, e.crashCount(t))
	}
}

// Crash lines have their own cap of 4 MiB a day, so the exemption is no flood path.
func TestLogsCrashBytesCapped(t *testing.T) {
	e := newEnv(t)
	body := e.bigLogs(t, "crash", 40, 32000) // about 1.28 MB
	for i := 0; i < 6; i++ {
		if st := e.postGz(body); st != 204 {
			t.Fatalf("upload %d: %d", i, st)
		}
	}
	var bytes int
	if err := e.d.DB.QueryRow(context.Background(), `select coalesce(sum(length(msg)), 0) from device_logs where level = 'crash'`).Scan(&bytes); err != nil {
		t.Fatal(err)
	}
	if bytes == 0 || bytes > 4<<20 {
		t.Fatalf("stored crash bytes %d, want 1..4 MiB", bytes)
	}
}
