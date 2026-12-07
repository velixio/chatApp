package identity

import (
	"bytes"
	"errors"
	"io"
	"mime"
	"net/http"

	"github.com/drag0n-flyer/myApp/server/internal/httpx"
)

// maxPhotoBytes is the largest server-visible profile photo (the small
// 256 px JPEG the profile message carries).
const maxPhotoBytes = 24576

var jpegMarker = []byte{0xFF, 0xD8, 0xFF}

// putPhoto answers PUT /v1/me/photo: the account's small profile photo,
// stored unencrypted for the admin console. It replaces any earlier one.
func (m *Module) putPhoto(w http.ResponseWriter, r *http.Request) error {
	if mt, _, err := mime.ParseMediaType(r.Header.Get("Content-Type")); err != nil || mt != "image/jpeg" {
		return httpx.Err("bad_request", "Content-Type must be image/jpeg")
	}
	if r.ContentLength > maxPhotoBytes {
		return httpx.Err("too_large", "photo is over 24,576 bytes")
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxPhotoBytes))
	var tooBig *http.MaxBytesError
	if errors.As(err, &tooBig) {
		return httpx.Err("too_large", "photo is over 24,576 bytes")
	}
	if err != nil {
		return err
	}
	if !bytes.HasPrefix(body, jpegMarker) {
		return httpx.Err("bad_request", "photo must be a JPEG")
	}
	p := httpx.PrincipalFrom(r.Context())
	if _, err := m.d.DB.Exec(r.Context(),
		`insert into account_photos (account_id, jpeg, updated_at) values ($1, $2, $3)
		 on conflict (account_id) do update set jpeg = excluded.jpeg, updated_at = excluded.updated_at`,
		p.AccountID, body, m.d.Now()); err != nil {
		return err
	}
	short := p.AccountID
	if len(short) > 8 {
		short = short[:8]
	}
	m.d.Log.Info("profile photo uploaded", "account", short, "bytes", len(body))
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// deletePhoto answers DELETE /v1/me/photo; 204 also when there was none.
func (m *Module) deletePhoto(w http.ResponseWriter, r *http.Request) error {
	p := httpx.PrincipalFrom(r.Context())
	if _, err := m.d.DB.Exec(r.Context(), `delete from account_photos where account_id = $1`, p.AccountID); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}
