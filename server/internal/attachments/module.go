// Package attachments is lane E: encrypted blob upload, download and expiry.
package attachments

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"io/fs"
	"net/http"
	"strconv"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/core"
	"github.com/drag0n-flyer/myApp/server/internal/httpx"
	"github.com/drag0n-flyer/myApp/server/internal/ratelimit"
	"github.com/jackc/pgx/v5"
)

// Module is the attachments module.
type Module struct {
	d     core.Deps
	store BlobStore
	// profileRate caps profile uploads per account: they are deleted on
	// replace, so the byte quota alone would not bound them.
	profileRate *ratelimit.Limiter
}

// New returns the attachments module, storing blobs under Config.DataDir.
func New(d core.Deps) *Module {
	return &Module{d: d, store: NewDirStore(d.Config.DataDir), profileRate: ratelimit.New(20, 24*time.Hour, d.Now)}
}

const (
	minUploadCeiling = 30 * time.Minute
	uploadFloorSpeed = 64 << 10 // bytes per second the slowest accepted upload must reach
)

// uploadCeiling is the most time one upload may take to send its body: the
// largest allowed attachment at 64 KiB/s, and never under 30 minutes. A stalled
// body is cut off sooner by the router's idle limit.
func uploadCeiling(maxBytes int64) time.Duration {
	if maxBytes < 0 {
		maxBytes = 0
	}
	d := time.Duration(maxBytes/uploadFloorSpeed) * time.Second
	return max(d, minUploadCeiling)
}

// Routes registers the attachment endpoints.
func (m *Module) Routes(r *httpx.Router) {
	r.AuthedBodyCeiling("POST /v1/attachments", uploadCeiling(m.d.Policy.Limits.AttachmentBytes), m.upload)
	r.Authed("DELETE /v1/attachments/profile", m.deleteProfile)
	r.Authed("GET /v1/attachments/{id}", m.download)
}

func newID() (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", err
	}
	return hex.EncodeToString(b[:]), nil
}

func (m *Module) upload(w http.ResponseWriter, r *http.Request) error {
	limits := m.d.Policy.Limits
	// The 1 MiB cap lives in httpx.Decode only, so enforce ours here.
	size := r.ContentLength
	if size <= 0 {
		return httpx.Err("bad_request", "Content-Length is required")
	}
	if size > limits.AttachmentBytes {
		return httpx.Err("too_large", "attachment is over the size limit")
	}
	// The kind rides in the query string, as other endpoints take theirs; the
	// body is raw bytes. A missing kind is message, so old clients keep working.
	kind := r.URL.Query().Get("kind")
	if kind == "" {
		kind = kindMessage
	}
	if kind != kindMessage && kind != kindProfile {
		return httpx.Err("bad_request", "kind must be message or profile")
	}
	if kind == kindProfile && size > maxProfileBytes {
		return httpx.Err("too_large", "profile photo is over the size limit")
	}
	me := httpx.PrincipalFrom(r.Context()).AccountID
	now := m.d.Now()
	if kind == kindProfile {
		if ok, wait := m.profileRate.Allow(me); !ok {
			w.Header().Set("Retry-After", strconv.Itoa(int(wait.Seconds())+1))
			return httpx.Err("rate_limited", "too many profile photo uploads today")
		}
	}

	id, err := newID()
	if err != nil {
		return err
	}
	expires := now.Add(time.Duration(m.d.Policy.Retention.AttachmentDays) * 24 * time.Hour)
	if err := m.reserve(r.Context(), id, me, kind, size, now, expires); err != nil {
		var e *httpx.Error
		if errors.As(err, &e) && e.Code == "rate_limited" {
			w.Header().Set("Retry-After", "3600")
		}
		return err
	}
	// MaxBytesReader stops a body longer than it declared; the body is streamed
	// to disk, never held in memory. The row above already counts against the
	// quota, so parallel uploads cannot overshoot it; any failure releases it.
	n, err := m.store.Put(r.Context(), id, http.MaxBytesReader(w, r.Body, size))
	if err == nil && n != size {
		err = errShort
	}
	if err != nil {
		m.release(id)
		var tooBig *http.MaxBytesError
		switch {
		case errors.As(err, &tooBig):
			return httpx.Err("too_large", "body is longer than Content-Length")
		case errors.Is(err, errShort):
			return httpx.Err("bad_request", "body is shorter than Content-Length")
		}
		return err // disk or I/O failure: 500
	}
	out := struct {
		ID        string     `json:"id"`
		ExpiresAt *time.Time `json:"expiresAt,omitempty"`
	}{ID: id}
	if kind == kindMessage {
		e := expires.UTC()
		out.ExpiresAt = &e
	} else if err := m.replaceProfile(r.Context(), id, me); err != nil {
		m.release(id)
		return err
	}
	httpx.JSON(w, http.StatusOK, out)
	return nil
}

// maxProfileBytes is the largest profile photo upload: the 1,000,000-byte photo
// plus the attachment cipher's 16-byte tag per 65,536-byte chunk (16 chunks).
const maxProfileBytes = 1_000_000 + 16*((1_000_000+65_535)/65_536)

const (
	kindMessage = "message"
	kindProfile = "profile"
)

// replaceProfile marks id complete and deletes the account's other completed
// profile rows, then their blobs, in one transaction. Rows still uploading
// have no completed_at and are never touched, so overlapping uploads cannot
// delete each other: whichever completes last survives. It runs after the new
// blob is complete, so a failed upload leaves the previous photo in place. A
// profile never expires, so its row stores expires_at = infinity.
func (m *Module) replaceProfile(ctx context.Context, id, account string) error {
	tx, err := m.d.DB.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)
	if _, err := tx.Exec(ctx, `select pg_advisory_xact_lock(hashtext($1))`, account); err != nil {
		return err
	}
	// Completions are serialized by the lock, so clock_timestamp() orders them.
	tag, err := tx.Exec(ctx,
		`update attachments set completed_at = clock_timestamp() where id = $1 and account_id = $2 and kind = 'profile'`,
		id, account)
	if err != nil {
		return err
	}
	if tag.RowsAffected() != 1 {
		return httpx.Err("not_found", "upload was cancelled")
	}
	rows, err := tx.Query(ctx,
		`delete from attachments o using attachments n
		  where n.id = $2 and o.account_id = $1 and o.kind = 'profile' and o.id <> n.id
		    and o.completed_at is not null and o.completed_at <= n.completed_at
		  returning o.id`, account, id)
	if err != nil {
		return err
	}
	old, err := pgx.CollectRows(rows, pgx.RowTo[string])
	if err != nil {
		return err
	}
	if err := tx.Commit(ctx); err != nil {
		return err
	}
	m.deleteBlobs(ctx, old)
	return nil
}

func (m *Module) deleteBlobs(ctx context.Context, ids []string) {
	for _, o := range ids {
		if err := m.store.Delete(ctx, o); err != nil {
			m.d.Log.Error("profile blob not deleted")
		}
	}
}

// deleteProfile removes the account's profile photo: rows, then blobs.
func (m *Module) deleteProfile(w http.ResponseWriter, r *http.Request) error {
	me := httpx.PrincipalFrom(r.Context()).AccountID
	rows, err := m.d.DB.Query(r.Context(),
		`delete from attachments where account_id = $1 and kind = 'profile' returning id`, me)
	if err != nil {
		return err
	}
	ids, err := pgx.CollectRows(rows, pgx.RowTo[string])
	if err != nil {
		return err
	}
	m.deleteBlobs(r.Context(), ids)
	w.WriteHeader(http.StatusNoContent)
	return nil
}

var errShort = errors.New("attachments: short body")

// reserve takes the account's quota for size bytes by inserting the row before
// any byte is streamed. An advisory lock per account serializes the check and
// the insert; it is held only for this short transaction.
func (m *Module) reserve(ctx context.Context, id, account, kind string, size int64, now, expires time.Time) error {
	tx, err := m.d.DB.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)
	if _, err := tx.Exec(ctx, `select pg_advisory_xact_lock(hashtext($1))`, account); err != nil {
		return err
	}
	var used int64
	if err := tx.QueryRow(ctx,
		`select coalesce(sum(size), 0) from attachments where account_id = $1 and created_at > $2`,
		account, now.Add(-24*time.Hour)).Scan(&used); err != nil {
		return err
	}
	if used+size > m.d.Policy.Limits.AttachmentBytesPerDay {
		return httpx.Err("rate_limited", "daily attachment quota used up")
	}
	if _, err := tx.Exec(ctx,
		`insert into attachments (id, account_id, size, created_at, expires_at, kind)
		 values ($1, $2, $3, $4, case when $6 = 'profile' then 'infinity'::timestamptz else $5::timestamptz end, $6)`,
		id, account, size, now, expires, kind); err != nil {
		return err
	}
	return tx.Commit(ctx)
}

// release drops a reservation and any partial file. It uses a fresh context
// because the request's may be cancelled, which is often why we are here.
func (m *Module) release(id string) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	_ = m.store.Delete(ctx, id)
	_, _ = m.d.DB.Exec(ctx, `delete from attachments where id = $1`, id)
}

func (m *Module) download(w http.ResponseWriter, r *http.Request) error {
	id := r.PathValue("id")
	notFound := httpx.Err("not_found", "no such attachment")
	if !validID(id) {
		return notFound
	}
	var live bool
	if err := m.d.DB.QueryRow(r.Context(),
		`select exists (select 1 from attachments where id = $1 and ((kind = 'profile' and completed_at is not null) or (kind = 'message' and expires_at > $2)))`,
		id, m.d.Now()).Scan(&live); err != nil {
		return err
	}
	if !live {
		return notFound
	}
	f, err := m.store.Open(r.Context(), id)
	if errors.Is(err, fs.ErrNotExist) {
		return notFound
	}
	if err != nil {
		return err
	}
	defer f.Close()
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Cache-Control", "private, no-store")
	http.ServeContent(w, r, "", time.Time{}, f)
	return nil
}

// PruneOnce deletes every expired attachment, file first, then row.
func (m *Module) PruneOnce(ctx context.Context) error {
	rows, err := m.d.DB.Query(ctx, `select id from attachments where kind = 'message' and expires_at <= $1 order by id`, m.d.Now())
	if err != nil {
		return err
	}
	var ids []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			rows.Close()
			return err
		}
		ids = append(ids, id)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return err
	}
	// One bad blob must not stop the rest: keep going and report all failures.
	var errs []error
	for _, id := range ids {
		if err := m.store.Delete(ctx, id); err != nil {
			errs = append(errs, err)
			continue
		}
		if _, err := m.d.DB.Exec(ctx, `delete from attachments where id = $1`, id); err != nil {
			errs = append(errs, err)
		}
	}
	return errors.Join(errs...)
}

// Run deletes expired attachments every hour until ctx is cancelled.
func (m *Module) Run(ctx context.Context) {
	t := time.NewTicker(time.Hour)
	defer t.Stop()
	for {
		if err := m.PruneOnce(ctx); err != nil && ctx.Err() == nil {
			m.d.Log.Error("attachment prune failed")
		}
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}
