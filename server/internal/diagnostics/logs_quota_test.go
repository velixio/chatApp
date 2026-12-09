package diagnostics_test

import (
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
