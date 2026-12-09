package app

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/store"
	"kephal/internal/terminal"
	"kephal/internal/tern"
)

func TestTerminalColorsWireFormat(t *testing.T) {
	colors := terminal.DefaultColors{Foreground: terminal.RGBColor(1, 2, 3), Background: terminal.RGBColor(4, 5, 6)}
	for _, tc := range []struct {
		params any
		want   bool
	}{
		{TernSpawnParams{}, false},
		{TerminalParams{}, false},
		{CLITerminalPTYParams{}, false},
		{TernSpawnParams{Colors: colors}, true},
		{TerminalParams{TerminalControl: TerminalControl{Colors: colors}}, true},
		{CLITerminalPTYParams{TerminalControl: TerminalControl{Colors: colors}}, true},
		{tern.SpawnParams{Colors: colors}, false},
	} {
		raw, err := json.Marshal(tc.params)
		if err != nil {
			t.Fatal(err)
		}
		var fields map[string]json.RawMessage
		if err := json.Unmarshal(raw, &fields); err != nil {
			t.Fatal(err)
		}
		data, ok := fields["colors"]
		if ok != tc.want {
			t.Fatalf("%T: unexpected colors field in %s", tc.params, raw)
		}
		if ok {
			var got terminal.DefaultColors
			if err := json.Unmarshal(data, &got); err != nil || got != colors {
				t.Fatalf("%T: decoding %s gave %+v, %v", tc.params, data, got, err)
			}
		}
	}
}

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

func TestBuildDimCLILaunchUsesAlphaCommand(t *testing.T) {
	binDir := t.TempDir()
	exe := filepath.Join(binDir, "dima")
	if runtime.GOOS == "windows" {
		exe += ".exe"
	}
	if err := os.WriteFile(exe, nil, 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", binDir)

	a := &App{}
	spec, _ := a.buildCLIAgentLaunchSpec("dim", "")
	if spec == nil || !strings.EqualFold(spec.Executable, exe) {
		t.Fatalf("DimAgent CLI launch spec = %+v, want executable %q", spec, exe)
	}
}

func TestBuildCLIAgentLaunchSpecZeroIntrusion(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	fakeHome := t.TempDir()
	t.Setenv("HOME", fakeHome)
	t.Setenv("USERPROFILE", fakeHome)
	t.Setenv("CLAUDE_CONFIG_DIR", "")
	t.Setenv("ANTHROPIC_API_KEY", "")
	t.Setenv("ANTHROPIC_AUTH_TOKEN", "")
	for _, sub := range []string{".codex", ".claude", filepath.Join(".gemini", "antigravity-cli")} {
		if err := os.MkdirAll(filepath.Join(fakeHome, sub), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	_ = os.WriteFile(filepath.Join(fakeHome, ".codex", "auth.json"), []byte(`{"token":"cx"}`), 0o600)
	_ = os.WriteFile(filepath.Join(fakeHome, ".claude", ".credentials.json"), []byte(`{"token":"cc"}`), 0o600)
	_ = os.WriteFile(filepath.Join(fakeHome, ".gemini", "antigravity-cli", "antigravity-oauth-token"), []byte("agy"), 0o600)

	dir := t.TempDir()
	work := t.TempDir()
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

	// Add a secret custom env var on codex and verify it stays in processEnv (never in command-line spec.Env).
	a.mu.Lock()
	if a.settings.Runtimes == nil {
		a.settings.Runtimes = make(map[string]domain.RuntimeConfig)
	}
	cxCfg := a.settings.Runtimes["codex"]
	cxCfg.Env = []domain.EnvVar{{Key: "OPENAI_API_KEY", Value: "sk-secret-test"}}
	a.settings.Runtimes["codex"] = cxCfg
	a.mu.Unlock()

	// 1. Plain shell must never be altered.
	if spec, penv := a.buildCLIAgentLaunchSpec("shell", work); spec != nil || len(penv) != 0 {
		t.Fatalf("expected nil spec/env for plain shell, got spec=%+v env=%v", spec, penv)
	}

	// 2. Codex CLI uses isolated CODEX_HOME under <dataDir>/runtime-profiles/codex/cli.
	cxSpec, cxProcEnv := a.buildCLIAgentLaunchSpec("codex", work)
	if cxSpec == nil {
		t.Fatal("expected non-nil codex CLI launch spec")
	}
	wantCodexHome := filepath.Join(dir, "runtime-profiles", "codex", "cli")
	foundCodexHome := false
	for _, kv := range cxSpec.Env {
		if kv.Key == "OPENAI_API_KEY" {
			t.Fatalf("user secret env must not be embedded in CLI command spec.Env: %+v", cxSpec.Env)
		}
		if kv.Key == "CODEX_HOME" && kv.Value == wantCodexHome {
			foundCodexHome = true
		}
	}
	if !foundCodexHome {
		t.Fatalf("expected CODEX_HOME=%q in codex CLI spec.Env, got %+v", wantCodexHome, cxSpec.Env)
	}
	if !strings.Contains(strings.Join(cxProcEnv, "\n"), "OPENAI_API_KEY=sk-secret-test") {
		t.Fatalf("expected custom runtime env in processEnv, got %v", cxProcEnv)
	}

	// 3. AGY CLI uses `--gemini_dir <dataDir>/runtime-profiles/agy/cli-*`, followed by
	// the runtime permission flags (default full-access).
	agySpec, _ := a.buildCLIAgentLaunchSpec("agy", work)
	if agySpec == nil || len(agySpec.ExtraArgs) != 3 || agySpec.ExtraArgs[2] != "--dangerously-skip-permissions" || agySpec.ExtraArgs[0] != "--gemini_dir" ||
		!strings.HasPrefix(agySpec.ExtraArgs[1], filepath.Join(dir, "runtime-profiles", "agy", "cli-")) {
		t.Fatalf("unexpected AGY CLI launch spec: %+v", agySpec)
	}

	// 4. Claude CLI uses isolated CLAUDE_CONFIG_DIR + strict flags.
	ccSpec, _ := a.buildCLIAgentLaunchSpec("claude", work)
	if ccSpec == nil {
		t.Fatal("expected non-nil claude CLI launch spec")
	}
	joinedCCArgs := strings.Join(ccSpec.ExtraArgs, " ")
	for _, want := range []string{"--setting-sources=", "--strict-mcp-config", "--mcp-config", "--settings"} {
		if !strings.Contains(joinedCCArgs, want) {
			t.Fatalf("expected Claude CLI args to contain %q, got %v", want, ccSpec.ExtraArgs)
		}
	}
	wantClaudeDir := filepath.Join(dir, "runtime-profiles", "claude", "cli")
	foundClaudeDir := false
	for _, kv := range ccSpec.Env {
		if kv.Key == "CLAUDE_CONFIG_DIR" && kv.Value == wantClaudeDir {
			foundClaudeDir = true
		}
	}
	if !foundClaudeDir {
		t.Fatalf("expected CLAUDE_CONFIG_DIR=%q in claude CLI spec.Env, got %+v", wantClaudeDir, ccSpec.Env)
	}
}

func TestCLITerminalCloseIdempotentAndNoExternalTernFallthrough(t *testing.T) {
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

	const extID = "ext-test-close-1"
	a.cliTerms.mu.Lock()
	a.cliTerms.external[extID] = &cliExternalTab{}
	a.cliTerms.activeID = extID
	a.cliTerms.lastSpawnID = extID
	a.cliTerms.mu.Unlock()

	call := func(method string, params any) (any, error) {
		raw, err := json.Marshal(params)
		if err != nil {
			t.Fatalf("marshal %s: %v", method, err)
		}
		return a.Handle(ctx, ipc.Request{Method: method, Params: raw})
	}

	if _, err := call("tern.close", TernBlockParams{BlockID: extID}); err != nil {
		t.Fatalf("first tern.close failed: %v", err)
	}
	a.cliTerms.mu.Lock()
	lastSpawn := a.cliTerms.lastSpawnID
	active := a.cliTerms.activeID
	a.cliTerms.mu.Unlock()
	if lastSpawn != "" || active != "" {
		t.Fatalf("expected activeID and lastSpawnID cleared after close, got active=%q lastSpawn=%q", active, lastSpawn)
	}

	if _, err := call("tern.close", TernBlockParams{BlockID: extID}); err != nil {
		t.Fatalf("duplicate tern.close for ext block should succeed idempotently, got %v", err)
	}
	if _, err := call("tern.close", TernBlockParams{BlockID: "vpty-already-closed"}); err != nil {
		t.Fatalf("tern.close for missing vpty block should succeed idempotently, got %v", err)
	}
	if _, err := call("tern.focus", TernBlockParams{BlockID: "vpty-already-closed"}); err != nil {
		t.Fatalf("tern.focus for closed vpty block should not fall through to external tern, got %v", err)
	}
	if _, err := call("terminal.stop", TerminalParams{ThreadID: "nonexistent-thread", Attachment: "att-1"}); err != nil {
		t.Fatalf("terminal.stop on missing session should be idempotent, got %v", err)
	}
}

func TestSessionTerminalStopDiscardsSessionBeforeReopen(t *testing.T) {
	shellName, shellArgs := "sh", "-i"
	if runtime.GOOS == "windows" {
		shellName, shellArgs = "cmd.exe", "/d"
	}
	shell, err := exec.LookPath(shellName)
	if err != nil {
		t.Skipf("test shell unavailable: %v", err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	db, err := store.Open(ctx, t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	dir := t.TempDir()
	const id = "terminal-thread"
	if _, err := db.Command(ctx, "setup-terminal", "setup-terminal", func(c *store.Command) (any, error) {
		if _, err := c.Import(domain.Project{ID: "terminal-project", Path: dir}, dir); err != nil {
			return nil, err
		}
		return c.CreateThread(domain.Thread{ID: id, ProjectID: "terminal-project", Worktree: dir})
	}); err != nil {
		t.Fatal(err)
	}
	a := &App{db: db}
	a.settings.CLITerminal = domain.CLITerminalConfig{
		Shell: domain.CLIShellCustom, CustomShellPath: shell, CustomShellArgs: shellArgs,
	}
	a.terminals.sessions = make(map[string]*terminalSession)
	defer a.closeTerminals()

	attach := func(owner string) *DirectTerminal {
		t.Helper()
		term, err := a.AttachDirectTerminal(ctx, "terminal.", TerminalParams{
			ThreadID: id, Attachment: owner, TerminalControl: TerminalControl{Protocol: NativeTerminalProtocol},
		})
		if err != nil {
			t.Fatal(err)
		}
		return term
	}
	waitForShellExit := func(closed *DirectTerminal) {
		t.Helper()
		exited := make(chan struct{})
		go func() {
			closed.session.term.Wait()
			close(exited)
		}()
		select {
		case <-exited:
		case <-ctx.Done():
			t.Fatal("closing the terminal did not exit its shell")
		}
	}
	first := attach("first-owner")
	if err := a.StopThreadTerminal(id, "first-owner"); err != nil {
		t.Fatal(err)
	}
	if a.HasThreadTerminal(id) || first.scope.Err() == nil {
		t.Fatal("explicit stop left the shell registered or its stream attached")
	}
	waitForShellExit(first)
	fresh := attach("fresh-owner")
	if fresh.session == first.session {
		t.Fatal("reopened terminal reused the stopped session and its history")
	}
	if err := first.Control("stop", TerminalControl{}); !errors.Is(err, domain.ErrConflict) || !a.HasThreadTerminal(id) {
		t.Fatalf("a stale close request touched the reopened terminal: %v", err)
	}
	raw, err := json.Marshal(TerminalParams{ThreadID: id, Attachment: "fresh-owner"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := a.Handle(ctx, ipc.Request{Method: "terminal.stop", Params: raw}); err != nil {
		t.Fatal(err)
	}
	if a.HasThreadTerminal(id) || fresh.scope.Err() == nil {
		t.Fatal("IPC stop left the reopened terminal registered")
	}
	waitForShellExit(fresh)
}
