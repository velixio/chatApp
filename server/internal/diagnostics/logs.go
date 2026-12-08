package diagnostics

import (
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/drag0n-flyer/myApp/server/internal/core"
	"github.com/drag0n-flyer/myApp/server/internal/httpx"
	"github.com/jackc/pgx/v5"
)

const (
	maxLogBody    = 2 << 20 // after decompression
	maxLogLines   = 2000
	maxLogMsg     = 2000  // characters; longer messages are cut
	maxCrashMsg   = 32000 // characters, for level "crash" (signature, details, stack)
	maxLogCat     = 200
	maxLogsHour   = 120
	logTimeLayout = time.RFC3339Nano
)

var logLevels = map[string]bool{"debug": true, "info": true, "notice": true, "error": true, "fault": true, "crash": true}

type logsBody struct {
	Platform   string            `json:"platform"`
	AppVersion string            `json:"appVersion"`
	AppBuild   string            `json:"appBuild"`
	Lines      []json.RawMessage `json:"lines"`
}

type logLine struct {
	at    time.Time
	level string
	cat   string
	msg   string
}

func tooLarge() error { return httpx.Err("too_large", "request body is over 2 MiB") }

// readLogBody returns the request body, decompressed when it is gzip. Both the
// bytes on the wire and the bytes after decompression are capped at 2 MiB.
func readLogBody(w http.ResponseWriter, r *http.Request) ([]byte, error) {
	var src io.Reader = http.MaxBytesReader(w, r.Body, maxLogBody)
	switch enc := strings.ToLower(strings.TrimSpace(r.Header.Get("Content-Encoding"))); enc {
	case "", "identity":
	case "gzip":
		zr, err := gzip.NewReader(src)
		if err != nil {
			var mbe *http.MaxBytesError
			if errors.As(err, &mbe) {
				return nil, tooLarge()
			}
			return nil, bad("request body is not valid gzip")
		}
		defer zr.Close()
		src = zr
	default:
		return nil, bad("Content-Encoding must be gzip or absent")
	}
	raw, err := io.ReadAll(io.LimitReader(src, maxLogBody+1))
	if err != nil {
		var mbe *http.MaxBytesError
		if errors.As(err, &mbe) {
			return nil, tooLarge()
		}
		return nil, bad("request body is unreadable")
	}
	if len(raw) > maxLogBody {
		return nil, tooLarge()
	}
	return raw, nil
}

func (m *Module) uploadLogs(w http.ResponseWriter, r *http.Request) error {
	p := httpx.PrincipalFrom(r.Context())
	if ok, wait := m.logLimit.Allow(p.DeviceID); !ok {
		w.Header().Set("Retry-After", strconv.Itoa(int(wait.Seconds())+1))
		return httpx.Err("rate_limited", "too many uploads; try again later")
	}
	raw, err := readLogBody(w, r)
	if err != nil {
		return err
	}
	var in logsBody
	if err := json.Unmarshal(raw, &in); err != nil {
		return bad("request body is not valid JSON")
	}
	switch in.Platform {
	case "iphone", "mac", "android":
	default:
		return bad("platform must be iphone, mac or android")
	}
	for _, s := range []string{in.AppVersion, in.AppBuild} {
		if s == "" || len(s) > maxStringLen {
			return bad("appVersion and appBuild must be 1 to 64 characters")
		}
	}
	if len(in.Lines) == 0 {
		return bad("nothing to store")
	}
	if len(in.Lines) > maxLogLines {
		return bad("too many lines")
	}
	now := m.d.Now()
	lines := make([]logLine, 0, len(in.Lines))
	for _, raw := range in.Lines {
		l, err := parseLogLine(raw, now)
		if err != nil {
			return err
		}
		lines = append(lines, l)
	}
	if err := m.storeLogs(r.Context(), p, in, lines, now); err != nil {
		return err
	}
	// Never the lines: only the device and the count.
	m.d.Log.Info("diagnostics logs", "dev", core.ShortID(p.DeviceID), "lines", len(lines))
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// parseLogLine validates one line and returns it with unknown fields dropped
// and msg cut at 2,000 characters.
func parseLogLine(raw json.RawMessage, now time.Time) (logLine, error) {
	var s struct {
		At    *string `json:"at"`
		Level *string `json:"level"`
		Cat   *string `json:"cat"`
		Msg   *string `json:"msg"`
	}
	if err := json.Unmarshal(raw, &s); err != nil {
		return logLine{}, bad("a line has a field of the wrong type")
	}
	if s.At == nil || s.Level == nil || s.Cat == nil || s.Msg == nil {
		return logLine{}, bad("a line is missing a required field")
	}
	at, err := time.Parse(logTimeLayout, *s.At)
	if err != nil || at.After(now.Add(maxFutureSkew)) {
		return logLine{}, bad("a line has a bad time")
	}
	if !logLevels[*s.Level] {
		return logLine{}, bad("a line has an unknown level")
	}
	if *s.Cat == "" || utf8.RuneCountInString(*s.Cat) > maxLogCat {
		return logLine{}, bad("cat must be 1 to 200 characters")
	}
	if strings.IndexByte(*s.Cat, 0) >= 0 || strings.IndexByte(*s.Msg, 0) >= 0 {
		return logLine{}, bad("a line contains a NUL character")
	}
	msg := *s.Msg
	limit := maxLogMsg
	if *s.Level == "crash" {
		limit = maxCrashMsg
	}
	if utf8.RuneCountInString(msg) > limit {
		msg = string([]rune(msg)[:limit])
	}
	return logLine{at: at, level: *s.Level, cat: *s.Cat, msg: msg}, nil
}

func (m *Module) storeLogs(ctx context.Context, p core.Principal, in logsBody, lines []logLine, now time.Time) error {
	tx, err := m.d.DB.Begin(ctx)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback(ctx) }()
	var b pgx.Batch
	for _, l := range lines {
		b.Queue(`insert into device_logs (device_id, account_id, at, level, cat, msg, platform, app_version, received_at)
			values ($1, $2, $3, $4, $5, $6, $7, $8, $9)`,
			p.DeviceID, p.AccountID, l.at, l.level, l.cat, l.msg, in.Platform, in.AppVersion, now)
	}
	br := tx.SendBatch(ctx, &b)
	for range lines {
		if _, err := br.Exec(); err != nil {
			_ = br.Close()
			return err
		}
	}
	if err := br.Close(); err != nil {
		return err
	}
	return tx.Commit(ctx)
}
