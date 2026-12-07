package httpx

import (
	"context"
	"errors"
	"net/http"
	"strings"

	"github.com/drag0n-flyer/myApp/server/internal/core"
)

type principalKey struct{}

// PrincipalFrom returns the caller set by the Authed middleware. On a route
// registered with Public it is the zero value.
func PrincipalFrom(ctx context.Context) core.Principal {
	p, _ := ctx.Value(principalKey{}).(core.Principal)
	return p
}

// AppVersionRecorder is an optional extra on a SessionVerifier. After a
// successful Verify, authenticate hands it the raw X-App-Version header. It
// has no error to return: it must never fail or hold up the request.
type AppVersionRecorder interface {
	RecordAppVersion(ctx context.Context, deviceID, header string)
}

// DeviceOSRecorder is the same kind of optional extra for the X-Device-OS
// header. Implementations must never log the header.
type DeviceOSRecorder interface {
	RecordDeviceOS(ctx context.Context, deviceID, header string)
}

// authenticate checks the "Authorization: Bearer <token>" header, and nothing
// else, with the verifier. A missing, malformed, unknown or revoked token is
// the same 401. Any other verifier error (a database outage, say) is returned
// as is and becomes a retryable 500, because clients treat 401 as signed out.
func authenticate(v core.SessionVerifier, h HandlerFunc) HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) error {
		// The scheme name is case-insensitive (RFC 9110 section 11.1).
		scheme, token, ok := strings.Cut(r.Header.Get("Authorization"), " ")
		if !ok || !strings.EqualFold(scheme, "Bearer") || token == "" {
			return Err("unauthorized", "missing or malformed bearer token")
		}
		p, err := v.Verify(r.Context(), token)
		if errors.Is(err, core.ErrNotFound) {
			return Err("unauthorized", "invalid session")
		}
		if errors.Is(err, core.ErrSuspended) {
			return Err("account_suspended", "this account is suspended")
		}
		if err != nil {
			return err
		}
		if rec, ok := v.(AppVersionRecorder); ok {
			if hv := r.Header.Get("X-App-Version"); hv != "" {
				rec.RecordAppVersion(r.Context(), p.DeviceID, hv)
			}
		}
		if rec, ok := v.(DeviceOSRecorder); ok {
			if hv := r.Header.Get("X-Device-OS"); hv != "" {
				rec.RecordDeviceOS(r.Context(), p.DeviceID, hv)
			}
		}
		if h := accessFrom(r.Context()); h != nil {
			h.p = p
		}
		ctx := context.WithValue(r.Context(), principalKey{}, p)
		return h(w, r.WithContext(ctx))
	}
}
