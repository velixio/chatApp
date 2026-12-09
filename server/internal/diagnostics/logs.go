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
	maxLogBody  = 2 << 20 // after decompression
	maxLogLines = 2000
	maxLogMsg   = 2000  // characters; longer messages are cut
	maxCrashMsg = 32000 // characters, for level "crash" (signature, details, stack)
	maxLogCat   = 200
	maxLogsHour = 120
	// maxLogKiBDay is the log text one device may store per day: 16 MiB, counted
	// in KiB so the limiter's int tokens fit. The per-upload cap stays 2 MiB.
	maxLogKiBDay = 16 << 10
	// maxCrashKiBDay is the crash text one device may store per day, on top of
	// the log quota: crash lines are never refused because the quota is spent,
	// but they are capped too.
	maxCrashKiBDay = 4 << 10
	logTimeLayout  = time.RFC3339Nano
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

// uploadLogs logs the reason of a 400 as a short code (no content, no addresses).
func (m *Module) uploadLogs(w http.ResponseWriter, r *http.Request) error {
	err := m.uploadLogsInner(w, r)
	var he *httpx.Error
	if errors.As(err, &he) && he.Code == "bad_request" {
		m.d.Log.Warn("diagnostics logs rejected", "reason", he.Message, "dev", core.ShortID(httpx.PrincipalFrom(r.Context()).DeviceID))
	}
	return err
}

func (m *Module) uploadLogsInner(w http.ResponseWriter, r *http.Request) error {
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
	dropped := 0
	for _, raw := range in.Lines {
		l, ok := parseLogLine(raw, now)
		if !ok {
			dropped++
			continue
		}
		lines = append(lines, l)
	}
	if len(lines) > 0 {
		kept, err := m.chargeAndStore(w, r.Context(), p, in, lines, now)
		if err != nil {
			return err
		}
		lines = kept
	}
	// Never the lines: only the device and the count.
	m.d.Log.Info("diagnostics logs", "dev", core.ShortID(p.DeviceID), "lines", len(lines), "dropped", dropped)
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// chargeAndStore charges the day's quotas and stores what they allow. Crash
// lines count against their own, smaller quota and never against the log quota.
// When the log quota is spent, the other lines of a batch that has crash lines
// are dropped and the batch is accepted (204): the apps drop a batch on success
// only, resend it on 429, and a resend would store the crash lines again and
// stall the queue behind it. A batch with no crash lines is refused with 429,
// so the apps keep it and retry. It returns the lines stored.
func (m *Module) chargeAndStore(w http.ResponseWriter, ctx context.Context, p core.Principal, in logsBody, lines []logLine, now time.Time) ([]logLine, error) {
	var crash, other []logLine
	for _, l := range lines {
		if l.level == "crash" {
			crash = append(crash, l)
		} else {
			other = append(other, l)
		}
	}
	var charged []func() // refunds
	refund := func() {
		for _, f := range charged {
			f()
		}
	}
	keep := make([]logLine, 0, len(lines))
	if len(crash) > 0 {
		kib := storedKiB(crash)
		if ok, _ := m.crashBytes.AllowN(p.DeviceID, kib); ok {
			charged = append(charged, func() { m.crashBytes.Refund(p.DeviceID, kib) })
			keep = append(keep, crash...)
		}
	}
	if len(other) > 0 {
		kib := storedKiB(other)
		if ok, wait := m.logBytes.AllowN(p.DeviceID, kib); ok {
			charged = append(charged, func() { m.logBytes.Refund(p.DeviceID, kib) })
			keep = append(keep, other...)
		} else if len(crash) == 0 {
			w.Header().Set("Retry-After", strconv.Itoa(int(wait.Seconds())+1))
			return nil, httpx.Err("rate_limited", "too much log data today; try again later")
		}
	}
	if len(keep) == 0 {
		return nil, nil
	}
	if err := m.storeLogs(ctx, p, in, keep, now); err != nil {
		refund() // the client resends the batch; do not charge it twice
		return nil, err
	}
	return keep, nil
}

// storedKiB is the size of the text the batch stores (level, cat and msg), in
// KiB rounded up.
func storedKiB(lines []logLine) int {
	n := 0
	for _, l := range lines {
		n += len(l.level) + len(l.cat) + len(l.msg)
	}
	return (n + 1023) >> 10
}

// parseLogLine validates one line and returns it with unknown fields dropped.
// A line that cannot be used (wrong shape, bad time, unknown level) reports false
// and is dropped by the caller, so one bad line never loses the batch. Fixable
// problems are fixed: msg is cut at 2,000 characters, cat at 200, NUL characters
// are removed and an empty cat becomes "unknown".
func parseLogLine(raw json.RawMessage, now time.Time) (logLine, bool) {
	var s struct {
		At    *string `json:"at"`
		Level *string `json:"level"`
		Cat   *string `json:"cat"`
		Msg   *string `json:"msg"`
	}
	if err := json.Unmarshal(raw, &s); err != nil {
		return logLine{}, false
	}
	if s.At == nil || s.Level == nil || s.Cat == nil || s.Msg == nil {
		return logLine{}, false
	}
	at, err := time.Parse(logTimeLayout, *s.At)
	if err != nil || at.After(now.Add(maxFutureSkew)) {
		return logLine{}, false
	}
	if !logLevels[*s.Level] {
		return logLine{}, false
	}
	cat := strings.ToValidUTF8(strings.ReplaceAll(*s.Cat, "\x00", ""), "")
	if cat == "" {
		cat = "unknown"
	}
	if utf8.RuneCountInString(cat) > maxLogCat {
		cat = string([]rune(cat)[:maxLogCat])
	}
	msg := strings.ToValidUTF8(strings.ReplaceAll(*s.Msg, "\x00", ""), "")
	limit := maxLogMsg
	if *s.Level == "crash" {
		limit = maxCrashMsg
	}
	if utf8.RuneCountInString(msg) > limit {
		msg = string([]rune(msg)[:limit])
	}
	return logLine{at: at, level: *s.Level, cat: cat, msg: msg}, true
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
