package httpx

import (
	"bytes"
	"log/slog"
	"net/http"
	"strings"
	"testing"

	"github.com/drag0n-flyer/myApp/server/internal/core"
)

func TestAccessLog(t *testing.T) {
	var buf bytes.Buffer
	log := slog.New(slog.NewJSONHandler(&buf, nil))
	rt := NewRouter(fakeVerifier{"good-token-SECRET", core.Principal{
		AccountID: "11111111-aaaa-bbbb-cccc-dddddddddddd", DeviceID: "22222222-aaaa-bbbb-cccc-dddddddddddd"}}, log)
	rt.Authed("POST /v1/things/{id}", func(w http.ResponseWriter, r *http.Request) error { w.WriteHeader(204); return nil })
	rt.Authed("GET /v1/boom", func(http.ResponseWriter, *http.Request) error { return Err("internal", "x") })
	rt.Public("GET /healthz", func(w http.ResponseWriter, r *http.Request) error { return nil })

	hdr := map[string]string{"Authorization": "Bearer good-token-SECRET"}
	do(rt, "POST", "/v1/things/abc-secret-id?email=bob@example.com&token=Q", `{"email":"bob@example.com","ciphertext":"SEALEDBLOB"}`, hdr)
	do(rt, "GET", "/healthz", "", nil)
	do(rt, "GET", "/v1/boom", "", hdr)
	out := buf.String()

	for _, want := range []string{`"route":"POST /v1/things/{id}"`, `"status":204`, `"acct":"11111111"`, `"dev":"22222222"`, `"duration_ms"`} {
		if !strings.Contains(out, want) {
			t.Errorf("log lacks %s:\n%s", want, out)
		}
	}
	for _, bad := range []string{"bob@example.com", "SEALEDBLOB", "good-token-SECRET", "abc-secret-id", "token=Q", "healthz", "192.0.2.1"} {
		if strings.Contains(out, bad) {
			t.Errorf("log leaks %q:\n%s", bad, out)
		}
	}
	if !strings.Contains(out, `"level":"ERROR"`) || !strings.Contains(out, `"code":"internal"`) {
		t.Errorf("5xx should log at ERROR with the code:\n%s", out)
	}
}
