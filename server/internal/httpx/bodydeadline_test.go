package httpx

import (
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func readAll(w http.ResponseWriter, r *http.Request) error {
	_, err := io.ReadAll(r.Body)
	return err
}

// stall sends headers announcing a body, sends part of it and waits. It
// returns the response text, or "" when the server just closed the connection.
func stall(t *testing.T, srv *httptest.Server, path string) string {
	t.Helper()
	c, err := net.Dial("tcp", srv.Listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	fmt.Fprintf(c, "POST %s HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer good\r\nContent-Length: 1000\r\n\r\npartial", path)
	_ = c.SetReadDeadline(time.Now().Add(5 * time.Second))
	b, _ := io.ReadAll(c)
	return string(b)
}

// drip sends a body of total bytes, one byte every gap, and returns the response.
func drip(t *testing.T, srv *httptest.Server, path string, length, total int, gap time.Duration) string {
	t.Helper()
	c, err := net.Dial("tcp", srv.Listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	fmt.Fprintf(c, "POST %s HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer good\r\nContent-Length: %d\r\n\r\n", path, length)
	for i := 0; i < total; i++ {
		if _, err := c.Write([]byte("a")); err != nil {
			break
		}
		time.Sleep(gap)
	}
	_ = c.SetReadDeadline(time.Now().Add(5 * time.Second))
	b, _ := io.ReadAll(c)
	return string(b)
}

func TestBodyIdleDeadline(t *testing.T) {
	rt := newRouter()
	rt.bodyTimeout = 200 * time.Millisecond
	rt.bodyCeiling = 5 * time.Second
	rt.Authed("POST /json", readAll)
	rt.Public("POST /pub", readAll)
	srv := httptest.NewServer(rt)
	defer srv.Close()

	// Slow but progressing: 1 s in total, far past the idle deadline, succeeds.
	if out := drip(t, srv, "/json", 10, 10, 100*time.Millisecond); !strings.Contains(out, "200 OK") {
		t.Errorf("progressing body: %q", out)
	}
	// Stalled: headers and a few bytes, then nothing. 408 in the error shape.
	for _, p := range []string{"/json", "/pub"} {
		start := time.Now()
		out := stall(t, srv, p)
		if el := time.Since(start); el > 3*time.Second {
			t.Errorf("%s: a stalled body held the connection for %v", p, el)
		}
		if !strings.Contains(out, "408 Request Timeout") || !strings.Contains(out, `"request_timeout"`) {
			t.Errorf("%s: want 408 request_timeout, got %q", p, out)
		}
	}
}

func TestBodyCeiling(t *testing.T) {
	rt := newRouter()
	rt.bodyTimeout = 300 * time.Millisecond
	rt.bodyCeiling = 600 * time.Millisecond
	rt.Authed("POST /json", readAll)
	rt.AuthedBodyCeiling("POST /upload", 10*time.Second, readAll)
	srv := httptest.NewServer(rt)
	defer srv.Close()

	// A byte every 100 ms never idles, but the ceiling cuts it off.
	start := time.Now()
	out := drip(t, srv, "/json", 1000, 40, 100*time.Millisecond)
	if !strings.Contains(out, "408 Request Timeout") || time.Since(start) > 3*time.Second {
		t.Errorf("trickle: %v %q", time.Since(start), out)
	}
	// The upload route has a higher ceiling: the same trickle of 1 s completes.
	if out := drip(t, srv, "/upload", 10, 10, 100*time.Millisecond); !strings.Contains(out, "200 OK") {
		t.Errorf("upload route: %q", out)
	}
}

func TestBodyDeadlineSkipsStreamingAndBodylessRoutes(t *testing.T) {
	rt := newRouter()
	rt.bodyTimeout = 200 * time.Millisecond
	slow := func(w http.ResponseWriter, r *http.Request) error {
		select { // a long response with no request body, such as a download
		case <-r.Context().Done():
			return r.Context().Err()
		case <-time.After(700 * time.Millisecond):
		}
		_, _ = w.Write([]byte("done"))
		return nil
	}
	rt.Authed("GET /slow", slow)
	rt.AuthedStream("POST /stream", slow)
	srv := httptest.NewServer(rt)
	defer srv.Close()
	for _, c := range []struct{ method, path string }{{"GET", "/slow"}, {"POST", "/stream"}} {
		req, _ := http.NewRequest(c.method, srv.URL+c.path, nil)
		req.Header.Set("Authorization", "Bearer good")
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		b, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		if string(b) != "done" {
			t.Errorf("%s: got %q, want done", c.path, b)
		}
	}
}

func TestBodyDeadlineClearedAfterBodyRead(t *testing.T) {
	rt := newRouter()
	rt.bodyTimeout = 200 * time.Millisecond
	rt.Public("POST /x", func(w http.ResponseWriter, r *http.Request) error {
		_, _ = io.ReadAll(r.Body)
		time.Sleep(600 * time.Millisecond) // slow work after the body is in
		if r.Context().Err() != nil {
			return r.Context().Err()
		}
		_, _ = w.Write([]byte("ok"))
		return nil
	})
	srv := httptest.NewServer(rt)
	defer srv.Close()
	resp, err := http.Post(srv.URL+"/x", "text/plain", strings.NewReader("hi"))
	if err != nil {
		t.Fatal(err)
	}
	b, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if string(b) != "ok" {
		t.Errorf("got %q", b)
	}
}
