package identity

import (
	"context"
	"strings"
)

// deviceOSPart reports whether s is 1 to 64 printable ASCII characters.
func deviceOSPart(s string) bool {
	if s == "" || len(s) > 64 {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < 0x20 || s[i] > 0x7e {
			return false
		}
	}
	return true
}

// ParseDeviceOS splits an X-Device-OS header ("iOS 27.1; iPhone15,2") into
// the OS ("iOS 27.1") and the device model. Each part is trimmed, 1 to 64
// printable ASCII characters; anything else reports ok false.
func ParseDeviceOS(h string) (os, model string, ok bool) {
	a, b, found := strings.Cut(h, ";")
	if !found {
		return "", "", false
	}
	a, b = strings.TrimSpace(a), strings.TrimSpace(b)
	if !deviceOSPart(a) || !deviceOSPart(b) || strings.Contains(b, ";") {
		return "", "", false
	}
	return a, b, true
}

// RecordDeviceOS stores the OS version and model a device reports, only when
// the header differs from the last one stored. Invalid headers are ignored; a
// database error is logged without the header and dropped.
func (m *Module) RecordDeviceOS(ctx context.Context, deviceID, header string) {
	header = strings.TrimSpace(header)
	osv, model, ok := ParseDeviceOS(header)
	if !ok || m.osSeen.same(deviceID, header) {
		return
	}
	_, err := m.d.DB.Exec(ctx,
		`update devices set os_version = $2, device_model = $3
		 where id = $1 and (os_version, device_model) is distinct from ($2::text, $3::text)`,
		deviceID, osv, model)
	if err != nil {
		m.d.Log.Warn("record device os failed", "errType", "db")
		return
	}
	m.osSeen.set(deviceID, header)
}
