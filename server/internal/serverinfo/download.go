package serverinfo

import (
	"crypto/sha256"
	"encoding/base64"
	"html/template"
	"net/http"
)

// DefaultDownloadURL is the releases page used when APP_DOWNLOAD_URL is unset.
const DefaultDownloadURL = "https://github.com/drag0n-flyer/myApp/releases"

const downloadCSS = `body{font-family:-apple-system,system-ui,sans-serif;margin:0;padding:2rem 1rem;background:#fff;color:#111}
main{max-width:28rem;margin:0 auto}
h1{font-size:1.75rem;margin:0 0 1.5rem}
.p{margin:0 0 1.25rem}
.b{display:block;box-sizing:border-box;width:100%;padding:.9rem 1rem;border-radius:.75rem;background:#0a84ff;color:#fff;text-align:center;font-size:1.1rem;font-weight:600;text-decoration:none}
.b.off{background:#e5e5ea;color:#6c6c70}
.p.me .b{outline:3px solid #111;outline-offset:2px}
small a{color:inherit}
small{display:block;margin-top:.4rem;color:#6c6c70}
@media(prefers-color-scheme:dark){body{background:#000;color:#fff}.b.off{background:#2c2c2e;color:#98989d}.p.me .b{outline-color:#fff}small{color:#98989d}}`

// downloadJS only marks the visitor's platform; the page works without it.
const downloadJS = `var u=navigator.userAgent,k=/iPhone|iPad|iPod/.test(u)?"ios":/Android/.test(u)?"android":/Macintosh/.test(u)?"mac":"",e=k&&document.getElementById(k);if(e)e.className+=" me"`

var downloadTmpl = template.Must(template.New("download").Parse(`<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Download [App]</title>
<style>` + downloadCSS + `</style>
</head>
<body>
<main>
<h1>Download [App]</h1>
<div class="p" id="ios">
{{if .TestFlight}}<a class="b" href="{{.TestFlight}}">iPhone</a><small>Install with TestFlight</small>
{{else}}<span class="b off">iPhone</span><small>Coming soon</small>
{{end}}</div>
<div class="p" id="android">
{{if .Direct}}<a class="b" href="{{.AndroidURL}}">Android</a><small>{{.AndroidNote}}</small>
{{else}}<a class="b" href="{{.Releases}}">Android</a><small>Download the .apk from the newest release</small>
{{end}}
</div>
<div class="p" id="mac">
{{if .Direct}}<a class="b" href="{{.MacURL}}">Mac</a><small>{{.MacNote}}</small>
{{else}}<a class="b" href="{{.Releases}}">Mac</a><small>Open the .dmg from the newest release</small>
{{end}}
</div>
<div class="p" id="windows">
<span class="b off">Windows</span><small>Coming soon</small>
</div>
<div class="p" id="linux">
<span class="b off">Linux</span><small>Coming soon</small>
</div>
<p class="p"><small><a href="{{.Releases}}">All releases</a></small></p>
</main>
<script>` + downloadJS + `</script>
</body>
</html>
`))

func hashOf(s string) string {
	h := sha256.Sum256([]byte(s))
	return "'sha256-" + base64.StdEncoding.EncodeToString(h[:]) + "'"
}

var downloadCSP = "default-src 'none'; style-src " + hashOf(downloadCSS) + "; script-src " + hashOf(downloadJS)

// download serves GET /download. Settings are escaped by html/template.
func (m *Module) download(w http.ResponseWriter, _ *http.Request) error {
	releases := m.d.Config.DownloadURL
	if releases == "" {
		releases = DefaultDownloadURL
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Referrer-Policy", "no-referrer")
	w.Header().Set("Content-Security-Policy", downloadCSP)
	data := struct {
		TestFlight, Releases, AndroidURL, MacURL, AndroidNote, MacNote string
		Direct                                                         bool
	}{TestFlight: m.d.Config.TestFlightURL, Releases: releases}
	if l, ok := m.releases.Links(); ok {
		data.Direct = true
		data.AndroidURL, data.MacURL = l.AndroidURL, l.MacURL
		data.AndroidNote = versionNote(l.Version, l.AndroidSize)
		data.MacNote = versionNote(l.Version, l.MacSize)
	}
	return downloadTmpl.Execute(w, data)
}
