package admin

import (
	"testing"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/testkit"
)

func TestAccountsReportAppVersions(t *testing.T) {
	m, d, _ := newAccountEnv(t)
	ana := testkit.Account(t, d, "ana")
	mac := testkit.Device(t, d, ana.AccountID, "mac")
	pixel := testkit.Device(t, d, ana.AccountID, "android")
	testkit.Device(t, d, ana.AccountID, "iphone") // old app: no report
	mustExec(t, d, `update devices set app_platform='ios', app_version='0.4.3', app_build='57', app_seen_at=now(), os_version='iOS 27.1', device_model='iPhone15,2' where id = $1`, ana.DeviceID)
	mustExec(t, d, `update devices set app_platform='macos', app_version='0.4.2', app_seen_at=now() where id = $1`, mac.DeviceID)
	mustExec(t, d, `update devices set app_platform='ios', app_version='0.4.3', app_build='58', app_seen_at=now() where id = $1`, pixel.DeviceID)

	rec := call(t, m, "GET", "/admin/api/accounts?q=ana", nil)
	var list struct {
		Accounts []struct {
			Username    string
			Devices     int
			UnknownApps int
			Apps        []struct{ Platform, Version, OS string }
		}
	}
	decodeBody(t, rec, &list)
	if len(list.Accounts) != 1 {
		t.Fatalf("%s", rec.Body.String())
	}
	a := list.Accounts[0]
	if a.Devices != 4 || a.UnknownApps != 1 || len(a.Apps) != 3 ||
		a.Apps[1].Platform != "ios" || a.Apps[1].Version != "0.4.3" || a.Apps[2].Platform != "macos" || a.Apps[2].Version != "0.4.2" ||
		a.Apps[1].OS != "iOS 27.1" || a.Apps[0].OS != "" || a.Apps[2].OS != "" {
		t.Fatalf("%+v", a)
	}

	rec = call(t, m, "GET", "/admin/api/accounts/"+ana.AccountID, nil)
	var out struct {
		Devices []struct {
			ID                                string
			AppPlatform, AppVersion, AppBuild *string
			AppSeenAt                         *time.Time
			OSVersion, DeviceModel            *string
		}
	}
	decodeBody(t, rec, &out)
	unknown := 0
	for _, dv := range out.Devices {
		switch {
		case dv.ID == ana.DeviceID:
			if dv.AppPlatform == nil || *dv.AppPlatform != "ios" || *dv.AppVersion != "0.4.3" || *dv.AppBuild != "57" || dv.AppSeenAt == nil ||
				dv.OSVersion == nil || *dv.OSVersion != "iOS 27.1" || dv.DeviceModel == nil || *dv.DeviceModel != "iPhone15,2" {
				t.Errorf("iphone %+v", dv)
			}
		case dv.ID == mac.DeviceID:
			if dv.AppBuild != nil || dv.AppVersion == nil {
				t.Errorf("mac %+v", dv)
			}
		case dv.AppPlatform == nil && dv.AppVersion == nil && dv.AppSeenAt == nil:
			unknown++
		}
	}
	if unknown != 1 {
		t.Errorf("unknown devices %d", unknown)
	}
}
