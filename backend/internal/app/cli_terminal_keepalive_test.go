//go:build darwin || linux

package app

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/store"
	"kephal/internal/terminal"
	"kephal/internal/tern"
)

func frameText(f terminal.Frame) string {
	var sb strings.Builder
	for _, p := range f.Panes {
		for _, row := range p.Rows {
			for _, run := range row.Runs {
				sb.WriteString(run.Text)
			}
			sb.WriteByte('\n')
		}
	}
	return sb.String()
}

func waitPTYFrameContains(t *testing.T, ctx context.Context, client ipc.Client, blockID, owner, needle string) string {
	t.Helper()
	deadline := time.Now().Add(8 * time.Second)
	var lastScreen string
	for time.Now().Before(deadline) {
		var frame terminal.Frame
		err := client.Call(ctx, "tern.pty.frame", "", CLITerminalPTYParams{
			BlockID:    blockID,
			Attachment: owner,
		}, &frame)
		if err != nil {
			t.Fatalf("tern.pty.frame (%s): %v", owner, err)
		}
		lastScreen = frameText(frame)
		if strings.Contains(lastScreen, needle) {
			return lastScreen
		}
		time.Sleep(40 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for %q in PTY %s (%s); last screen:\n%s", needle, blockID, owner, lastScreen)
	return ""
}

func TestCLITerminalSurvivesClientDisconnectAndIdleTimeout(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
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

	// Configure builtin host + /bin/sh for deterministic PTY tests.
	saveBody, _ := json.Marshal(domain.CLITerminalConfig{
		Host:            domain.CLITermHostBuiltin,
		Shell:           domain.CLIShellCustom,
		CustomShellPath: "/bin/sh",
	})
	if _, err := a.Handle(ctx, ipc.Request{Method: "tern.config.save", Params: saveBody}); err != nil {
		t.Fatalf("tern.config.save: %v", err)
	}

	listener, err := ipc.Listen(dir)
	if err != nil {
		t.Fatalf("ipc.Listen: %v", err)
	}
	srvDone := make(chan struct{})
	go func() {
		defer close(srvDone)
		_ = ipc.Serve(ctx, listener, a.Handle)
	}()
	defer func() {
		cancel()
		<-srvDone
	}()

	client := ipc.Client{DataDir: dir}

	var tab TernTab
	if err := client.Call(ctx, "tern.spawn", "", TernSpawnParams{
		Name:          "Keepalive Shell",
		AgentKind:     "shell",
		Cwd:           dir,
		HostOverride:  domain.CLITermHostBuiltin,
		ShellOverride: domain.CLIShellCustom,
	}, &tab); err != nil {
		t.Fatalf("tern.spawn: %v", err)
	}
	if !strings.HasPrefix(tab.BlockID, "vpty-") || !tab.Live {
		t.Fatalf("unexpected spawned tab: %+v", tab)
	}

	// Client 1 attaches, sends Turn 1, verifies output, then disconnects.
	var att1 TerminalAttachment
	if err := client.Call(ctx, "tern.pty.attach", "", CLITerminalPTYParams{
		BlockID:         tab.BlockID,
		Attachment:      "client-1",
		TerminalControl: TerminalControl{Protocol: NativeTerminalProtocol},
	}, &att1); err != nil {
		t.Fatalf("attach client-1: %v", err)
	}
	if err := client.Call(ctx, "tern.pty.input", "", CLITerminalPTYParams{
		BlockID:         tab.BlockID,
		Attachment:      "client-1",
		TerminalControl: TerminalControl{Pane: 1, Input: []byte("printf 'ALIVE_BEFORE_DISCONNECT\\n'\r")},
	}, nil); err != nil {
		t.Fatalf("input client-1: %v", err)
	}
	waitPTYFrameContains(t, ctx, client, tab.BlockID, "client-1", "ALIVE_BEFORE_DISCONNECT")

	// With zero connected event clients, ping must still report ActiveTerminals == 1
	// so the daemon idle watcher never tears down live user terminals.
	var ping ConnectInfo
	if err := client.Call(ctx, "ping", "", nil, &ping); err != nil {
		t.Fatalf("ping: %v", err)
	}
	if ping.ActiveTerminals < 1 {
		t.Fatalf("expected ActiveTerminals >= 1 after client disconnect, got %+v", ping)
	}

	// Client 2 reattaches and confirms full screen replay + live interactive I/O.
	var att2 TerminalAttachment
	if err := client.Call(ctx, "tern.pty.attach", "", CLITerminalPTYParams{
		BlockID:         tab.BlockID,
		Attachment:      "client-2",
		TerminalControl: TerminalControl{Protocol: NativeTerminalProtocol},
	}, &att2); err != nil {
		t.Fatalf("attach client-2: %v", err)
	}
	waitPTYFrameContains(t, ctx, client, tab.BlockID, "client-2", "ALIVE_BEFORE_DISCONNECT")

	if err := client.Call(ctx, "tern.pty.input", "", CLITerminalPTYParams{
		BlockID:         tab.BlockID,
		Attachment:      "client-2",
		TerminalControl: TerminalControl{Pane: 1, Input: []byte("printf 'ALIVE_AFTER_REATTACH\\n'\r")},
	}, nil); err != nil {
		t.Fatalf("input client-2: %v", err)
	}
	waitPTYFrameContains(t, ctx, client, tab.BlockID, "client-2", "ALIVE_AFTER_REATTACH")
}

func TestCLITerminalDaemonRestartClaudeResumeAndNoSecrets(t *testing.T) {
	dir := t.TempDir()
	workDir := t.TempDir()
	logFile := filepath.Join(dir, "fake-claude.log")

	fakeClaude := filepath.Join(dir, "fake-claude")
	script := `#!/bin/sh
echo "ARGV:$*" >> "` + logFile + `"
echo "CFG:${CLAUDE_CONFIG_DIR}" >> "` + logFile + `"
# Stay alive until killed or EOF
while IFS= read -r line; do
  if [ "$line" = "EXIT_NOW" ]; then
    exit 0
  fi
done
`
	if err := os.WriteFile(fakeClaude, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake claude: %v", err)
	}

	// Persist runtime settings with fake claude executable and a secret env var that MUST NOT leak into cli-tabs.json.
	rtSettings := domain.DefaultRuntimeSettings()
	rtSettings.CLITerminal = domain.CLITerminalConfig{
		Host:            domain.CLITermHostBuiltin,
		Shell:           domain.CLIShellCustom,
		CustomShellPath: "/bin/sh",
	}
	rtSettings.Runtimes["claude"] = domain.RuntimeConfig{
		Executable: fakeClaude,
		Model:      "sonnet",
		Env: []domain.EnvVar{
			{Key: "ANTHROPIC_API_KEY", Value: "sk-secret-must-not-persist-pr4"},
		},
	}
	if err := SaveRuntimeSettings(dir, rtSettings); err != nil {
		t.Fatalf("SaveRuntimeSettings: %v", err)
	}

	// ── Daemon Instance #1: spawn 2 Claude tabs (one with transcript, one 0-turn) ──
	ctx1, cancel1 := context.WithTimeout(context.Background(), 20*time.Second)
	db1, err := store.Open(ctx1, dir)
	if err != nil {
		t.Fatalf("open store 1: %v", err)
	}
	a1, err := New(ctx1, dir, db1, nil, cancel1)
	if err != nil {
		t.Fatalf("New app 1: %v", err)
	}

	spawnClaude := func(name string) TernTab {
		t.Helper()
		rawBody, _ := json.Marshal(TernSpawnParams{
			Name:          name,
			AgentKind:     "claude",
			Model:         "sonnet",
			Cwd:           workDir,
			HostOverride:  domain.CLITermHostBuiltin,
			ShellOverride: domain.CLIShellCustom,
		})
		res, err := a1.Handle(ctx1, ipc.Request{Method: "tern.spawn", Params: rawBody})
		if err != nil {
			t.Fatalf("tern.spawn %s: %v", name, err)
		}
		return res.(TernTab)
	}

	tab1 := spawnClaude("Claude Resumed")
	tab2 := spawnClaude("Claude ZeroTurn")

	// Wait briefly for fake-claude to record initial launches.
	time.Sleep(300 * time.Millisecond)

	// Verify cli-tabs.json permissions (0600) and zero secret leakage.
	tabsPath := filepath.Join(dir, "cli-tabs.json")
	info, err := os.Stat(tabsPath)
	if err != nil {
		t.Fatalf("stat cli-tabs.json: %v", err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("cli-tabs.json mode = %#o, want 0600", perm)
	}
	rawJSON, err := os.ReadFile(tabsPath)
	if err != nil {
		t.Fatalf("read cli-tabs.json: %v", err)
	}
	if strings.Contains(string(rawJSON), "sk-secret-must-not-persist-pr4") || strings.Contains(string(rawJSON), "ANTHROPIC_API_KEY") {
		t.Fatalf("secret env leaked into cli-tabs.json: %s", string(rawJSON))
	}

	var persisted persistedCLITabsFile
	if err := json.Unmarshal(rawJSON, &persisted); err != nil {
		t.Fatalf("unmarshal cli-tabs.json: %v", err)
	}
	if len(persisted.Tabs) != 2 {
		t.Fatalf("expected 2 persisted tabs, got %d", len(persisted.Tabs))
	}
	var uuid1, uuid2 string
	for _, pt := range persisted.Tabs {
		switch pt.BlockID {
		case tab1.BlockID:
			uuid1 = pt.ClaudeSessionID
		case tab2.BlockID:
			uuid2 = pt.ClaudeSessionID
		}
	}
	if uuid1 == "" || uuid2 == "" || uuid1 == uuid2 {
		t.Fatalf("expected distinct ClaudeSessionIDs, got uuid1=%q uuid2=%q", uuid1, uuid2)
	}

	// Simulate Claude having written a session transcript for tab1 (turn >= 1), while tab2 has 0 turns.
	spec, _ := a1.buildCLIAgentLaunchSpec("claude", workDir)
	cfgDir := resolveClaudeConfigDir(spec)
	if cfgDir == "" {
		t.Fatal("expected resolved CLAUDE_CONFIG_DIR")
	}
	transcriptDir := filepath.Join(cfgDir, "projects", "test-slug")
	if err := os.MkdirAll(transcriptDir, 0o700); err != nil {
		t.Fatalf("mkdir transcript dir: %v", err)
	}
	if err := os.WriteFile(filepath.Join(transcriptDir, uuid1+".jsonl"), []byte(`{"type":"user","text":"hello"}`+"\n"), 0o600); err != nil {
		t.Fatalf("write transcript: %v", err)
	}

	// Clear log before restart so we inspect ONLY restart argv lines.
	if err := os.WriteFile(logFile, nil, 0o600); err != nil {
		t.Fatalf("clear fake-claude.log: %v", err)
	}

	// Cleanly shut down Daemon #1 (must NOT delete cli-tabs.json).
	cancel1()
	a1.Wait()
	_ = db1.Close()

	// ── Daemon Instance #2: automatically restores both tabs ──
	ctx2, cancel2 := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel2()
	db2, err := store.Open(ctx2, dir)
	if err != nil {
		t.Fatalf("open store 2: %v", err)
	}
	defer db2.Close()
	a2, err := New(ctx2, dir, db2, nil, cancel2)
	if err != nil {
		t.Fatalf("New app 2: %v", err)
	}
	defer func() {
		cancel2()
		a2.Wait()
	}()

	rawSt, err := a2.Handle(ctx2, ipc.Request{Method: "tern.status"})
	if err != nil {
		t.Fatalf("tern.status after restart: %v", err)
	}
	st := rawSt.(TernStatus)
	if len(st.Tabs) != 2 {
		t.Fatalf("expected 2 restored tabs after restart, got %+v", st.Tabs)
	}
	for _, tb := range st.Tabs {
		if !tb.Live {
			t.Fatalf("expected restored tab %s to be live, got %+v", tb.BlockID, tb)
		}
	}

	// Wait for both restored fake-claude processes to write their launch args.
	deadline := time.Now().Add(5 * time.Second)
	var logText string
	for time.Now().Before(deadline) {
		b, _ := os.ReadFile(logFile)
		logText = string(b)
		if strings.Contains(logText, uuid1) && strings.Contains(logText, uuid2) {
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	if !strings.Contains(logText, "--resume "+uuid1) || !strings.Contains(logText, "--model sonnet") {
		t.Fatalf("expected tab1 restored with --resume %s --model sonnet, log:\n%s", uuid1, logText)
	}
	if !strings.Contains(logText, "--session-id "+uuid2) || strings.Contains(logText, "--resume "+uuid2) {
		t.Fatalf("expected 0-turn tab2 restored with --session-id %s (not --resume), log:\n%s", uuid2, logText)
	}

	// Test tern.reopen restarts tab1 in place cleanly.
	reopenBody, _ := json.Marshal(TernReopenParams{BlockID: tab1.BlockID})
	reopenedRaw, err := a2.Handle(ctx2, ipc.Request{Method: "tern.reopen", Params: reopenBody})
	if err != nil {
		t.Fatalf("tern.reopen: %v", err)
	}
	reopened := reopenedRaw.(TernTab)
	if reopened.BlockID != tab1.BlockID || !reopened.Live {
		t.Fatalf("unexpected tern.reopen result: %+v", reopened)
	}

	// Explicitly closing tab1 removes it from cli-tabs.json.
	closeBody, _ := json.Marshal(TernBlockParams{BlockID: tab1.BlockID})
	if _, err := a2.Handle(ctx2, ipc.Request{Method: "tern.close", Params: closeBody}); err != nil {
		t.Fatalf("tern.close: %v", err)
	}
	rawAfterClose, err := os.ReadFile(tabsPath)
	if err != nil {
		t.Fatalf("read cli-tabs.json after close: %v", err)
	}
	if strings.Contains(string(rawAfterClose), tab1.BlockID) {
		t.Fatalf("expected closed tab %s removed from cli-tabs.json: %s", tab1.BlockID, string(rawAfterClose))
	}
}

func TestCLITerminalOSC7577RestoreAndThreadResumeStatus(t *testing.T) {
	dir := t.TempDir()
	workDir := t.TempDir()
	envOut := filepath.Join(dir, "osc7577-env.txt")

	// Set a decoy host CLAUDE_CONFIG_DIR and configure an explicit isolated runtime override
	// to ensure mergeResumeProcessEnv + buildPTYEnv override matching host env vars on OSC 7577 restore.
	isolatedClaudeDir := filepath.Join(dir, "isolated-claude-profile")
	t.Setenv("CLAUDE_CONFIG_DIR", filepath.Join(dir, "host-decoy-claude"))

	// Seed a persisted CLI tab and an OSC 7577 resume record for both the CLI tab and a thread terminal.
	rs := terminal.OpenResumeStore(filepath.Join(dir, "terminal-resume.json"))
	if err := rs.Save("cli:vpty-1:1", &terminal.ResumeRecord{
		Cwd:       workDir,
		Argv:      []string{"/bin/sh", "-c", `printf '%s\n' "$CLAUDE_CONFIG_DIR" > "` + envOut + `"; sleep 30`},
		UpdatedAt: time.Now().Unix(),
	}); err != nil {
		t.Fatalf("save cli resume record: %v", err)
	}
	if err := rs.Save("thread:thr-resume-1:1", &terminal.ResumeRecord{
		Cwd:       workDir,
		Argv:      []string{"/bin/sh", "-c", "sleep 30"},
		UpdatedAt: time.Now().Unix(),
	}); err != nil {
		t.Fatalf("save thread resume record: %v", err)
	}

	tabsState := persistedCLITabsFile{
		NextSeq:  1,
		ActiveID: "vpty-1",
		Tabs: []persistedCLITab{{
			BlockID:   "vpty-1",
			Seq:       1,
			Title:     "CLAUDE OSC7577",
			AgentKind: "claude",
			Cwd:       workDir,
			CreatedAt: time.Now(),
		}},
	}
	raw, _ := json.Marshal(tabsState)
	if err := os.WriteFile(filepath.Join(dir, "cli-tabs.json"), raw, 0o600); err != nil {
		t.Fatalf("write cli-tabs.json: %v", err)
	}

	rtSettings := domain.DefaultRuntimeSettings()
	rtSettings.CLITerminal = domain.CLITerminalConfig{
		Host:            domain.CLITermHostBuiltin,
		Shell:           domain.CLIShellCustom,
		CustomShellPath: "/bin/sh",
	}
	rtSettings.Runtimes["claude"] = domain.RuntimeConfig{
		Env: []domain.EnvVar{
			{Key: "CLAUDE_CONFIG_DIR", Value: isolatedClaudeDir},
		},
	}
	if err := SaveRuntimeSettings(dir, rtSettings); err != nil {
		t.Fatalf("SaveRuntimeSettings: %v", err)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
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

	// 1. CLI tab restored via OSC 7577 with isolated runtime env overriding host decoy.
	deadline := time.Now().Add(5 * time.Second)
	var gotCfg string
	for time.Now().Before(deadline) {
		if b, err := os.ReadFile(envOut); err == nil && strings.TrimSpace(string(b)) != "" {
			gotCfg = strings.TrimSpace(string(b))
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	if gotCfg != isolatedClaudeDir {
		t.Fatalf("expected isolated CLAUDE_CONFIG_DIR=%q on OSC 7577 restore, got %q", isolatedClaudeDir, gotCfg)
	}

	// 2. terminal.status returns true when thread resume record exists after Daemon restart.
	stBody, _ := json.Marshal(TerminalParams{ThreadID: "thr-resume-1"})
	stRaw, err := a.Handle(ctx, ipc.Request{Method: "terminal.status", Params: stBody})
	if err != nil {
		t.Fatalf("terminal.status: %v", err)
	}
	if exists, ok := stRaw.(bool); !ok || !exists {
		t.Fatalf("expected terminal.status == true for persisted OSC 7577 thread resume record, got %v (%T)", stRaw, stRaw)
	}
}

func TestBuiltinPlainShellTitleAndLiveLocationSnapshot(t *testing.T) {
	dir := t.TempDir()
	workDir := filepath.Join(dir, "shark-cmdb")
	if err := os.MkdirAll(workDir, 0o755); err != nil {
		t.Fatalf("mkdir workDir: %v", err)
	}
	nextDir := filepath.Join(dir, "akivili-next")
	if err := os.MkdirAll(nextDir, 0o755); err != nil {
		t.Fatalf("mkdir nextDir: %v", err)
	}

	rtSettings := domain.DefaultRuntimeSettings()
	rtSettings.CLITerminal = domain.CLITerminalConfig{
		Host:            domain.CLITermHostBuiltin,
		Shell:           domain.CLIShellCustom,
		CustomShellPath: "/bin/sh",
	}
	if err := SaveRuntimeSettings(dir, rtSettings); err != nil {
		t.Fatalf("SaveRuntimeSettings: %v", err)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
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

	// Passing legacy "SHELL CLI" for a plain shell tab must normalize to the directory basename.
	tab, err := a.spawnCLITab(ctx, tern.SpawnParams{
		Name:          "SHELL CLI",
		AgentKind:     "shell",
		Cwd:           workDir,
		HostOverride:  domain.CLITermHostBuiltin,
		ShellOverride: domain.CLIShellCustom,
	})
	if err != nil {
		t.Fatalf("spawnCLITab: %v", err)
	}
	if tab.Title != "shark-cmdb" {
		t.Fatalf("expected plain shell title 'shark-cmdb', got %q", tab.Title)
	}

	// Emitting OSC 7 and a remote prompt updates LiveCwd and LiveLocation in cliStatus().
	if ok, err := a.cliTerms.sendInput(tern.SendParams{
		BlockID: tab.BlockID,
		Kind:    "text",
		Value:   fmt.Sprintf("printf '\\033]7;file://%s\\007[maintain@shark-26-73 ~]$ '\n", nextDir),
	}); !ok || err != nil {
		t.Fatalf("sendInput: ok=%v err=%v", ok, err)
	}
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		st, serr := a.cliStatus(ctx)
		if serr == nil && len(st.Tabs) == 1 && st.Tabs[0].LiveCwd == nextDir && st.Tabs[0].LiveLocation == "maintain@shark-26-73:~" {
			return
		}
		time.Sleep(40 * time.Millisecond)
	}
	st, _ := a.cliStatus(ctx)
	t.Fatalf("expected cliStatus to reflect live Cwd=%q and LiveLocation='maintain@shark-26-73:~', got %+v", nextDir, st.Tabs)
}
