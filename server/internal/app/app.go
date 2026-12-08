// Package app wires the server's modules into one http.Handler and dispatches
// admin CLI commands (spec section 4).
package app

import (
	"context"
	"errors"
	"expvar"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/drag0n-flyer/myApp/server/internal/admin"
	"github.com/drag0n-flyer/myApp/server/internal/attachments"
	"github.com/drag0n-flyer/myApp/server/internal/calls"
	"github.com/drag0n-flyer/myApp/server/internal/core"
	"github.com/drag0n-flyer/myApp/server/internal/delivery"
	"github.com/drag0n-flyer/myApp/server/internal/diagnostics"
	"github.com/drag0n-flyer/myApp/server/internal/httpx"
	"github.com/drag0n-flyer/myApp/server/internal/identity"
	"github.com/drag0n-flyer/myApp/server/internal/push"
	"github.com/drag0n-flyer/myApp/server/internal/realtime"
	"github.com/drag0n-flyer/myApp/server/internal/report"
	"github.com/drag0n-flyer/myApp/server/internal/serverinfo"
	"github.com/drag0n-flyer/myApp/server/internal/social"
	"github.com/drag0n-flyer/myApp/server/internal/turn"
)

// readyTimeout bounds the database ping behind /readyz.
const readyTimeout = 2 * time.Second

// App is the wired server.
type App struct {
	deps     core.Deps
	router   *httpx.Router
	admin    *admin.Module // admin listener only; it has no public routes
	modules  []any         // each has Routes; some have Run and Commands
	commands map[string]core.Command
	reporter *report.Reporter // nil unless CRASH_REPORT_DSN is set
}

// New wires the modules in dependency order and registers their routes. d.Blocks,
// d.Notify and d.Live are filled in here from the modules that provide them, and
// so is d.Push unless the caller already set one (tests do, with a fake).
//
// Modules are discovered by method, so a module that gains Run or Commands is
// picked up without changing this file.
func New(d core.Deps) *App {
	if d.Log == nil {
		d.Log = slog.New(slog.DiscardHandler)
	}
	soc := social.New(d)
	d.Blocks = soc
	pu := push.New(d)
	if d.Push == nil { // tests inject a fake; production leaves it nil
		d.Push = pu
	}
	rt := realtime.New(d)
	d.Notify = rt
	d.Live = rt

	dl := delivery.New(d)
	d.Groups = dl  // account deletion takes the account out of its groups
	d.Devices = dl // a new device tells the contacts' devices to reconcile
	id := identity.New(d)
	dl.HandleFrames(rt)
	cl := calls.New(d, rt)
	tn := turn.New(d)
	at := attachments.New(d)
	si := serverinfo.New(d)
	dg := diagnostics.New(d)

	ad := admin.New(d, admin.Sources{
		Started:  d.Now(),
		Live:     rt,
		Push:     pu,
		Relays:   tn,
		Identity: id,
		Reports:  soc,
		Info:     si,
		Updates:  si,
	})

	// Config.Load has already validated the address, so an error here means a
	// hand-built Config; reporting stays off.
	rep, _ := report.New(d.Config.CrashReportDSN, serverinfo.Version())

	a := &App{
		deps:     d,
		reporter: rep,
		router:   httpx.NewRouter(id, d.Log),
		admin:    ad,
		modules:  []any{soc, pu, rt, id, dl, cl, tn, at, si, dg, ad},
		commands: map[string]core.Command{},
	}
	for _, m := range a.modules {
		if r, ok := m.(interface{ Routes(*httpx.Router) }); ok {
			r.Routes(a.router)
		}
		if c, ok := m.(interface {
			Commands() map[string]core.Command
		}); ok {
			for name, cmd := range c.Commands() {
				if _, dup := a.commands[name]; dup {
					panic(fmt.Sprintf("app: command %q is defined by two modules", name))
				}
				a.commands[name] = cmd
			}
		}
	}
	return a
}

// Validate checks the configuration that serving depends on beyond what
// config.Load can see, so a bad setup stops startup with a clear error instead
// of failing on the first request:
//   - an escrow key file, whenever one is configured, must parse (and one is
//     required when new conversations are server-readable);
//   - with a push gateway, the server ID and signing key must be usable;
//   - the passkey relying party must build from the host.
func Validate(d core.Deps) error {
	if d.Policy.Encryption.NewConversations == "server_readable" && d.Config.EscrowKeyFile == "" {
		return errors.New("escrow key: encryption.newConversations is server_readable but no escrow key file is configured")
	}
	if d.Config.EscrowKeyFile != "" {
		if _, err := delivery.EscrowPublicKey(d.Config.EscrowKeyFile); err != nil {
			return err
		}
	}
	if err := push.Validate(d.Config); err != nil {
		return err
	}
	return identity.Validate(d.Config)
}

// Handler returns the public HTTP handler.
func (a *App) Handler() http.Handler { return a.reporter.Middleware(a.router) }

// AdminHandler returns the handler for the admin listener: /healthz, /readyz,
// /debug/vars and the dashboard under /admin/. It must not be exposed publicly.
func (a *App) AdminHandler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		_, _ = io.WriteString(w, "ok\n")
	})
	mux.HandleFunc("GET /readyz", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		ctx, cancel := context.WithTimeout(r.Context(), readyTimeout)
		defer cancel()
		if a.deps.DB == nil || a.deps.DB.Ping(ctx) != nil {
			w.WriteHeader(http.StatusServiceUnavailable)
			_, _ = io.WriteString(w, "not ready\n")
			return
		}
		_, _ = io.WriteString(w, "ok\n")
	})
	mux.Handle("GET /debug/vars", expvar.Handler())
	mux.Handle("/admin/", a.admin.Handler())
	mux.HandleFunc("GET /{$}", func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, "/admin/", http.StatusFound)
	})
	return a.reporter.Middleware(mux)
}

// Run starts every module's Run and returns when ctx is done and all of them
// have returned. Each Run must return promptly once ctx is cancelled.
func (a *App) Run(ctx context.Context) {
	var wg sync.WaitGroup
	for _, m := range a.modules {
		if r, ok := m.(interface{ Run(context.Context) }); ok {
			wg.Go(func() { a.reporter.Go(func() { r.Run(ctx) }) })
		}
	}
	wg.Wait()
}

// Wait blocks until the modules' detached background work (such as outgoing
// email) has finished, or ctx is done. Call it after Run has returned.
func (a *App) Wait(ctx context.Context) {
	done := make(chan struct{})
	go func() {
		defer close(done)
		// Reverse order: modules that start pushes (realtime, calls) drain
		// before the push module they hand sends to.
		for i := len(a.modules) - 1; i >= 0; i-- {
			if w, ok := a.modules[i].(interface{ WaitBackground() }); ok {
				w.WaitBackground()
			}
		}
	}()
	select {
	case <-done:
	case <-ctx.Done():
	}
}

// Command runs the admin subcommand named by the first three words of args, or
// the first two, or the first (longest match wins), giving it the remaining words. It
// returns "unknown command: <args>" if no module provides one.
func (a *App) Command(ctx context.Context, args []string, out io.Writer) error {
	for n := min(3, len(args)); n >= 1; n-- {
		if cmd, ok := a.commands[strings.Join(args[:n], " ")]; ok {
			return cmd(ctx, args[n:], out)
		}
	}
	return fmt.Errorf("unknown command: %s", strings.Join(args, " "))
}
