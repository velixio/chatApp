package admin

import "github.com/drag0n-flyer/myApp/server/internal/config"

// Words shown on the overview when the server is set up in a way that breaks sign-in.
const (
	problemNoAppleApps   = "No iPhone or Mac app is set (APP_APPLE_APP_IDS), so passkeys and links don't work in those apps."
	problemNoAndroidApps = "No Android app is set (APP_ANDROID_APPS), so passkeys don't work in the Android app."
)

// setupProblems lists settings whose absence breaks sign-in for users. Empty when all is set.
func setupProblems(cfg config.Config) []string {
	out := []string{}
	if len(cfg.AppleAppIDs) == 0 {
		out = append(out, problemNoAppleApps)
	}
	if len(cfg.AndroidApps) == 0 {
		out = append(out, problemNoAndroidApps)
	}
	return out
}
