package app

import (
	"context"
	"testing"

	"github.com/MoeForge/moego/json"

	"vortex/internal/domain"
	"vortex/internal/ipc"
	"vortex/internal/store"
)

func TestCLITerminalConfigRPCAndPersistence(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	dir := t.TempDir()
	db, err := store.Open(ctx, dir)
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer db.Close()

	a, err := New(ctx, dir, db, nil, cancel)
	if err != nil {
		t.Fatalf("New app: %v", err)
	}
	defer func() {
		cancel()
		a.Wait()
	}()

	// 1. tern.config.get returns defaults (builtin + auto shell) & detected options
	raw, err := a.Handle(ctx, ipc.Request{Method: "tern.config.get"})
	if err != nil {
		t.Fatalf("tern.config.get: %v", err)
	}
	caps, ok := raw.(domain.CLITerminalCapabilities)
	if !ok {
		t.Fatalf("expected CLITerminalCapabilities, got %T", raw)
	}
	if caps.Config.Host != domain.CLITermHostBuiltin || caps.Config.Shell != domain.CLIShellAuto {
		t.Fatalf("unexpected default CLI config: %+v", caps.Config)
	}
	if len(caps.Hosts) < 2 || len(caps.Shells) < 2 || caps.LaunchPreview == "" {
		t.Fatalf("expected detected hosts, shells, and preview, got %+v", caps)
	}

	// 2. tern.config.save persists custom host + shell into settings.json
	saveBody, _ := json.Marshal(domain.CLITerminalConfig{
		Host:            domain.CLITermHostCustom,
		CustomHostPath:  "/usr/local/bin/my-term",
		CustomHostArgs:  "--cwd {cwd} -- {command}",
		Shell:           domain.CLIShellCustom,
		CustomShellPath: "/bin/zsh",
		CustomShellArgs: "-l",
	})
	rawSaved, err := a.Handle(ctx, ipc.Request{Method: "tern.config.save", Params: saveBody})
	if err != nil {
		t.Fatalf("tern.config.save: %v", err)
	}
	savedCaps := rawSaved.(domain.CLITerminalCapabilities)
	if savedCaps.Config.Host != domain.CLITermHostCustom || savedCaps.Config.CustomHostPath != "/usr/local/bin/my-term" || savedCaps.Config.CustomShellPath != "/bin/zsh" {
		t.Fatalf("unexpected saved CLI config: %+v", savedCaps.Config)
	}

	// 3. Reloading settings.json preserves CLITerminalConfig
	reloaded, err := LoadRuntimeSettings(dir)
	if err != nil {
		t.Fatalf("LoadRuntimeSettings: %v", err)
	}
	if reloaded.CLITerminal.Host != domain.CLITermHostCustom || reloaded.CLITerminal.CustomHostArgs != "--cwd {cwd} -- {command}" || reloaded.CLITerminal.Shell != domain.CLIShellCustom {
		t.Fatalf("CLITerminal did not survive reload: %+v", reloaded.CLITerminal)
	}

	// 4. tern.status strictly honors configured host: non-Tern host never leaks external Tern daemon blocks.
	rawSt, err := a.Handle(ctx, ipc.Request{Method: "tern.status"})
	if err != nil {
		t.Fatalf("tern.status: %v", err)
	}
	st, ok := rawSt.(TernStatus)
	if !ok {
		t.Fatalf("expected TernStatus, got %T", rawSt)
	}
	if !st.Available || st.Capabilities == nil || st.Capabilities.Config.Host != domain.CLITermHostCustom {
		t.Fatalf("expected tern.status synced to saved CLI terminal config, got %+v", st)
	}
	for _, tb := range st.Tabs {
		if tb.HostKind == domain.CLITermHostTern {
			t.Fatalf("non-Tern host %q must not leak stale Tern daemon tab %+v", st.Capabilities.Config.Host, tb)
		}
	}
}
