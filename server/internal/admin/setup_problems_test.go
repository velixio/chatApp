package admin

import (
	"reflect"
	"testing"

	"github.com/drag0n-flyer/myApp/server/internal/config"
)

func TestSetupProblems(t *testing.T) {
	android := []config.AndroidApp{{Package: "me.example.app", Fingerprint: make([]byte, 32)}}
	cases := []struct {
		name string
		cfg  config.Config
		want []string
	}{
		{"nothing set", config.Config{}, []string{problemNoAppleApps, problemNoAndroidApps}},
		{"apple only", config.Config{AppleAppIDs: []string{"ABCDE12345.me.example.app"}}, []string{problemNoAndroidApps}},
		{"android only", config.Config{AndroidApps: android}, []string{problemNoAppleApps}},
		{"both", config.Config{AppleAppIDs: []string{"ABCDE12345.me.example.app"}, AndroidApps: android}, []string{}},
	}
	for _, c := range cases {
		if got := setupProblems(c.cfg); !reflect.DeepEqual(got, c.want) {
			t.Errorf("%s: got %q, want %q", c.name, got, c.want)
		}
	}
}
