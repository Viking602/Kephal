package tern

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/binary"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
	"unicode/utf16"

	"github.com/MoeForge/moego/json"

	"vortex/internal/domain"
)

func TestBuildAgentCommandAcrossShellDialects(t *testing.T) {
	// 1. PowerShell dialect
	psSh := ResolvedShell{ID: domain.CLIShellPwsh, Label: "PowerShell 7", Path: "pwsh.exe", Dialect: "pwsh"}
	psCmd := buildPowerShellAgentCommand(psSh, "claude", "", "fix O'Brien bug")
	joinedPS := strings.Join(psCmd, " ")
	if !strings.Contains(joinedPS, "-NoExit") || !strings.Contains(joinedPS, "& claude 'fix O''Brien bug'") {
		t.Fatalf("unexpected PowerShell agent command: %v", psCmd)
	}
	psPlain := buildPowerShellAgentCommand(psSh, "shell", "", "")
	if len(psPlain) < 2 || psPlain[0] != "pwsh.exe" || psPlain[1] != "-NoLogo" {
		t.Fatalf("unexpected PowerShell plain shell: %v", psPlain)
	}

	// 2. CMD dialect
	cmdSh := ResolvedShell{ID: domain.CLIShellCMD, Label: "CMD", Path: "cmd.exe", Dialect: "cmd"}
	cmdRes := buildCMDAgentCommand(cmdSh, "agy", "", "review diff")
	joinedCMD := strings.Join(cmdRes, " ")
	if !strings.Contains(joinedCMD, "/K") || !strings.Contains(joinedCMD, `agy -i "review diff"`) {
		t.Fatalf("unexpected CMD agent command: %v", cmdRes)
	}

	// 3. POSIX dialect (bash/zsh/fish/git-bash)
	posixSh := ResolvedShell{ID: domain.CLIShellZsh, Label: "Zsh", Path: "/bin/zsh", Dialect: "posix"}
	posixRes := buildPosixAgentCommand(posixSh, "codex", "/tmp/task.md", "")
	joinedPosix := strings.Join(posixRes, " ")
	if !strings.Contains(joinedPosix, "-lc") || !strings.Contains(joinedPosix, "exec codex") || !strings.Contains(joinedPosix, "/tmp/task.md") {
		t.Fatalf("unexpected POSIX agent command: %v", posixRes)
	}
}

func TestBuildExternalTerminalCustomTemplate(t *testing.T) {
	tmp := t.TempDir()
	fakeTerm := filepath.Join(tmp, "myterm.exe")
	if err := os.WriteFile(fakeTerm, []byte("stub"), 0o755); err != nil {
		t.Fatal(err)
	}
	cfg := domain.CLITerminalConfig{
		Host:           domain.CLITermHostCustom,
		CustomHostPath: fakeTerm,
		CustomHostArgs: `--title {title} --cwd {cwd} -- {command}`,
		Shell:          domain.CLIShellAuto,
	}
	sh := ResolvedShell{ID: "pwsh", Label: "PowerShell 7", Path: "pwsh.exe", Dialect: "pwsh"}
	exe, args, err := buildExternalTerminalExec(cfg, sh, "CLAUDE CLI", `D:\repo`, []string{"pwsh.exe", "-NoLogo"})
	if err != nil {
		t.Fatalf("buildExternalTerminalExec custom: %v", err)
	}
	if exe != fakeTerm {
		t.Fatalf("expected exe %q, got %q", fakeTerm, exe)
	}
	want := []string{"--title", "CLAUDE CLI", "--cwd", `D:\repo`, "--", "pwsh.exe", "-NoLogo"}
	if strings.Join(args, "|") != strings.Join(want, "|") {
		t.Fatalf("unexpected custom args:\n got: %v\nwant: %v", args, want)
	}
}

func TestDetectHostAndShellOptionsIncludeBuiltinAndCustom(t *testing.T) {
	cfg := domain.DefaultCLITerminalConfig()
	hosts := DetectTerminalHostOptions(cfg)
	hasBuiltin, hasTern, hasCustom := false, false, false
	for _, h := range hosts {
		switch h.ID {
		case domain.CLITermHostBuiltin:
			hasBuiltin = h.Available
		case domain.CLITermHostTern:
			hasTern = true
		case domain.CLITermHostCustom:
			hasCustom = true
		}
	}
	if !hasBuiltin || !hasTern || !hasCustom {
		t.Fatalf("expected builtin(available), tern, custom hosts, got %+v", hosts)
	}

	shells := DetectShellOptions(cfg)
	hasAuto, hasCustomShell := false, false
	for _, sh := range shells {
		if sh.ID == domain.CLIShellAuto && sh.Available {
			hasAuto = true
		}
		if sh.ID == domain.CLIShellCustom {
			hasCustomShell = true
		}
	}
	if !hasAuto || !hasCustomShell {
		t.Fatalf("expected auto(available) and custom shell options, got %+v", shells)
	}
	if prev := BuildLaunchPreview(cfg); prev == "" {
		t.Fatal("expected non-empty launch preview")
	}
}

func decodeUTF16LEBase64(t *testing.T, b64 string) string {
	t.Helper()
	raw, err := base64.StdEncoding.DecodeString(b64)
	if err != nil {
		t.Fatalf("decode base64: %v", err)
	}
	if len(raw)%2 != 0 {
		t.Fatalf("expected even UTF-16LE byte length, got %d", len(raw))
	}
	u16 := make([]uint16, len(raw)/2)
	for i := range u16 {
		u16[i] = binary.LittleEndian.Uint16(raw[i*2:])
	}
	return string(utf16.Decode(u16))
}

func TestBuildTernLaunchCommandAcrossDialects(t *testing.T) {
	// Plain interactive shell must return nil so Tern launches `sh.Path` natively with no wrapper.
	psSh := ResolvedShell{ID: domain.CLIShellPowerShell, Label: "Windows PowerShell", Path: `C:\WINDOWS\System32\WindowsPowerShell\v1.0\powershell.exe`, Dialect: "pwsh"}
	if got := BuildTernLaunchCommand("shell", "", "", psSh); got != nil {
		t.Fatalf("expected nil launch cmd for plain shell in Tern, got %v", got)
	}

	// PowerShell agent launch uses single-token EncodedCommand so special chars & Chinese survive losslessly.
	psCmd := BuildTernLaunchCommand("claude", "", `fix O'Brien "quotes" $var 中文`, psSh)
	if len(psCmd) != 1 {
		t.Fatalf("expected single-token PowerShell command for Tern, got %v", psCmd)
	}
	idx := strings.Index(psCmd[0], "-EncodedCommand ")
	if idx < 0 {
		t.Fatalf("expected -EncodedCommand in PowerShell Tern launch cmd, got %q", psCmd[0])
	}
	decoded := decodeUTF16LEBase64(t, strings.TrimSpace(psCmd[0][idx+len("-EncodedCommand "):]))
	if !strings.Contains(decoded, `& claude 'fix O''Brien "quotes" $var 中文'`) {
		t.Fatalf("unexpected decoded PowerShell script: %q", decoded)
	}

	// CMD agent launch uses single-token `cmd /K "..."` (avoids Tern POSIX single-quoting multi-token args).
	cmdSh := ResolvedShell{ID: domain.CLIShellCMD, Label: "CMD", Path: `C:\WINDOWS\System32\cmd.exe`, Dialect: "cmd"}
	cmdToks := BuildTernLaunchCommand("codex", "", "run tests", cmdSh)
	if len(cmdToks) != 1 || !strings.HasPrefix(cmdToks[0], `cmd /K "`) || !strings.Contains(cmdToks[0], `codex`) {
		t.Fatalf("unexpected CMD Tern launch cmd: %v", cmdToks)
	}

	// Nushell agent launch uses valid Nushell syntax (not POSIX `command -v`).
	nuSh := ResolvedShell{ID: domain.CLIShellNushell, Label: "Nushell", Path: `C:\Users\me\AppData\Local\Programs\nu\bin\nu.exe`, Dialect: "nu"}
	nuToks := BuildTernLaunchCommand("claude", "", "hello", nuSh)
	if len(nuToks) != 1 || !strings.Contains(nuToks[0], "which claude | is-not-empty") || strings.Contains(nuToks[0], "command -v") {
		t.Fatalf("unexpected Nushell Tern launch cmd: %v", nuToks)
	}

	// WSL agent launch keeps the script token space-free so Tern's whitespace split preserves it.
	wslSh := ResolvedShell{ID: domain.CLIShellWSL, Label: "WSL", Path: `C:\WINDOWS\System32\wsl.exe`, Dialect: "wsl"}
	wslToks := BuildTernLaunchCommand("agy", "", "check diff", wslSh)
	if len(wslToks) != 3 || wslToks[0] != "sh" || wslToks[1] != "-lc" || strings.ContainsAny(wslToks[2], " \t") {
		t.Fatalf("unexpected WSL Tern launch cmd: %v", wslToks)
	}
}

func TestPrepareTernShellConfigDirAndShellLabelDetection(t *testing.T) {
	tmp := t.TempDir()
	m := NewManager(tmp)
	sh := ResolvedShell{
		ID:      domain.CLIShellPowerShell,
		Label:   "Windows PowerShell",
		Path:    `C:\WINDOWS\System32\WindowsPowerShell\v1.0\powershell.exe`,
		Dialect: "pwsh",
	}
	cfgDir, err := m.prepareTernShellConfigDir(sh)
	if err != nil {
		t.Fatalf("prepareTernShellConfigDir: %v", err)
	}
	raw, err := os.ReadFile(filepath.Join(cfgDir, "settings.json"))
	if err != nil {
		t.Fatalf("read generated settings.json: %v", err)
	}
	if bytes.HasPrefix(raw, []byte{0xEF, 0xBB, 0xBF}) {
		t.Fatal("generated settings.json must not contain UTF-8 BOM")
	}
	var obj map[string]any
	if err := json.Unmarshal(raw, &obj); err != nil {
		t.Fatalf("unmarshal generated settings.json: %v", err)
	}
	if got, _ := obj["shell"].(string); got != sh.Path {
		t.Fatalf("expected shell=%q in settings.json, got %q", sh.Path, got)
	}

	// Shell label detection handles both native blk.Program AND legacy wrapped blk.Command.
	fallback := domain.DefaultCLITerminalConfig()
	cases := []struct {
		program, command, want string
	}{
		{`C:\WINDOWS\System32\WindowsPowerShell\v1.0\powershell.exe`, "", "Windows PowerShell"},
		{`C:\Users\me\AppData\Local\Programs\nu\bin\nu.exe`, `C:\WINDOWS\System32\WindowsPowerShell\v1.0\powershell.exe -NoLogo`, "Windows PowerShell"},
		{`C:\Users\me\AppData\Local\Programs\nu\bin\nu.exe`, `^'C:\Program Files\Git\bin\bash.exe' -lc 'echo hi'`, "Git Bash"},
		{`C:\WINDOWS\System32\cmd.exe`, `cmd /K "echo hi"`, "CMD"},
		{`C:\Users\me\AppData\Local\Programs\nu\bin\nu.exe`, "", "Nushell"},
	}
	for _, tc := range cases {
		if got := detectTernBlockShellLabel(tc.program, tc.command, fallback); got != tc.want {
			t.Errorf("detectTernBlockShellLabel(%q, %q) = %q, want %q", tc.program, tc.command, got, tc.want)
		}
	}
}

func TestResolveTernBinaryUnderMinimalLaunchServicesPATH(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix/macOS LaunchServices PATH test")
	}
	fakeHome := t.TempDir()
	localBin := filepath.Join(fakeHome, ".local", "bin")
	if err := os.MkdirAll(localBin, 0o755); err != nil {
		t.Fatal(err)
	}
	ternBin := filepath.Join(localBin, "tern")
	if err := os.WriteFile(ternBin, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}

	t.Setenv("HOME", fakeHome)
	t.Setenv("VORTEX_TERN", "")
	// Simulate macOS Finder / LaunchServices minimal PATH without ~/.local/bin or /opt/homebrew/bin.
	t.Setenv("PATH", "/usr/bin:/bin:/usr/sbin:/sbin")

	got := ResolveTernBinary("")
	if got != ternBin {
		t.Fatalf("expected ResolveTernBinary to find %q under minimal PATH, got %q", ternBin, got)
	}

	// Remove ~/.local/bin/tern and verify ~/Applications/Tern.app/Contents/MacOS/tern fallback on darwin.
	if runtime.GOOS == "darwin" {
		if err := os.Remove(ternBin); err != nil {
			t.Fatal(err)
		}
		appBin := filepath.Join(fakeHome, "Applications", "Tern.app", "Contents", "MacOS", "tern")
		if err := os.MkdirAll(filepath.Dir(appBin), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(appBin, []byte("#!/bin/sh\n"), 0o755); err != nil {
			t.Fatal(err)
		}
		gotApp := ResolveTernBinary("")
		// On hosts that also have /Applications/Tern.app installed, either /Applications or ~/Applications is valid.
		if gotApp == "" {
			t.Fatalf("expected ResolveTernBinary to find Tern.app binary on darwin under minimal PATH")
		}
	}
}

func TestLiveTernShellOverride(t *testing.T) {
	if os.Getenv("VORTEX_TEST_LIVE_TERN") != "1" {
		t.Skip("set VORTEX_TEST_LIVE_TERN=1 to run live host Tern shell verification")
	}
	if ResolveTernBinary("") == "" {
		t.Skip("tern binary not installed")
	}
	tmp := t.TempDir()
	m := NewManager(tmp)
	sessName := "vortex-live-shell-test"
	t.Cleanup(func() {
		_, _ = m.runTern(context.Background(), "kill", "session", sessName)
		m.Close()
	})
	ctx := context.Background()

	cases := []struct {
		shellID   string
		wantLabel string
		wantProg  string
	}{
		{domain.CLIShellPowerShell, "Windows PowerShell", "powershell.exe"},
		{domain.CLIShellCMD, "CMD", "cmd.exe"},
		{domain.CLIShellGitBash, "Git Bash", "bash.exe"},
		{domain.CLIShellNushell, "Nushell", "nu.exe"},
	}
	for _, tc := range cases {
		cfg := domain.CLITerminalConfig{Host: domain.CLITermHostTern, Shell: tc.shellID}
		sh := ResolveShell(cfg)
		if sh.ID != tc.shellID {
			t.Logf("skipping %s (resolved to %s)", tc.shellID, sh.ID)
			continue
		}
		m.SetConfig(cfg)
		tab, err := m.SpawnAgentTab(ctx, SpawnParams{
			Name:          "Test " + tc.wantLabel,
			SessionName:   sessName,
			AgentKind:     "shell",
			Cwd:           tmp,
			ShellOverride: tc.shellID,
		})
		if err != nil {
			t.Fatalf("SpawnAgentTab(%s): %v", tc.shellID, err)
		}
		t.Logf("spawned %s -> block=%s program=%q shellLabel=%q", tc.shellID, tab.BlockID, tab.Program, tab.ShellLabel)
		if tab.ShellLabel != tc.wantLabel {
			t.Errorf("shell %s: got ShellLabel=%q, want %q", tc.shellID, tab.ShellLabel, tc.wantLabel)
		}
		if !strings.Contains(strings.ToLower(tab.Program), tc.wantProg) {
			t.Errorf("shell %s: got Program=%q, want containing %q", tc.shellID, tab.Program, tc.wantProg)
		}
	}
	// Also test CMD agent launch command (single-token `cmd /K "..."`) executes cleanly without POSIX single-quote error.
	m.SetConfig(domain.CLITerminalConfig{Host: domain.CLITermHostTern, Shell: domain.CLIShellCMD})
	cmdTab, err := m.SpawnAgentTab(ctx, SpawnParams{
		Name:          "Test CMD Echo",
		SessionName:   sessName,
		AgentKind:     "shell",
		Cwd:           tmp,
		InitialPrompt: "echo VORTEX_CMD_E2E_OK",
		ShellOverride: domain.CLIShellCMD,
	})
	if err != nil {
		t.Fatalf("SpawnAgentTab(cmd prompt): %v", err)
	}
	deadline := time.Now().Add(3 * time.Second)
	var capOut string
	for time.Now().Before(deadline) {
		txt, _ := m.CaptureText(ctx, cmdTab.BlockID)
		if strings.Contains(txt, "VORTEX_CMD_E2E_OK") {
			capOut = txt
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	if !strings.Contains(capOut, "VORTEX_CMD_E2E_OK") {
		t.Fatalf("expected VORTEX_CMD_E2E_OK in CMD Tern pane, got %q", capOut)
	}
}
