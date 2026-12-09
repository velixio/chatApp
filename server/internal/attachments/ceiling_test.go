package attachments

import (
	"testing"
	"time"
)

func TestUploadCeiling(t *testing.T) {
	const gib = int64(1) << 30
	for _, c := range []struct {
		max  int64
		want time.Duration
	}{
		{0, 30 * time.Minute},
		{100 << 20, 30 * time.Minute},    // the default: 100 MiB is 1,600 s at 64 KiB/s
		{112 << 20, 30 * time.Minute},    // 1,792 s, still under the floor of 30 minutes
		{gib, 16384 * time.Second},       // 1 GiB at 64 KiB/s
		{10 * gib, 163840 * time.Second}, // grows with the configured maximum
	} {
		if got := uploadCeiling(c.max); got != c.want {
			t.Errorf("uploadCeiling(%d) = %v, want %v", c.max, got, c.want)
		}
	}
}
