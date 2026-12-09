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

func TestBodyReadDeadline(t *testing.T) {
	rt := newRouter()
	rt.bodyTimeout = 200 * time.Millisecond
	rt.Authed("POST /json", readAll)
	rt.Public("POST /pub", readAll)
	rt.AuthedBodyTimeout("POST /upload", time.Minute, readAll)
	srv := httptest.NewServer(rt)
	defer srv.Close()

	for _, p := range []string{"/json", "/pub"} {
		start := time.Now()
		out := stall(t, srv, p)
		if el := time.Since(start); el > 3*time.Second {
			t.Errorf("%s: a stalled body held the connection for %v", p, el)
		}
		if strings.Contains(out, "200 OK") || strings.Contains(out, "204") {
			t.Errorf("%s: unexpected success: %q", p, out)
		}
	}

	// The upload route has its own, longer deadline: still waiting after 1 s.
	c, err := net.Dial("tcp", srv.Listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	fmt.Fprint(c, "POST /upload HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer good\r\nContent-Length: 1000\r\n\r\npartial")
	_ = c.SetReadDeadline(time.Now().Add(time.Second))
	if n, err := c.Read(make([]byte, 1)); err == nil || n != 0 {
		t.Errorf("upload route was cut off by the short deadline")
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
