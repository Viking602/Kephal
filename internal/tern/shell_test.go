package tern

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/binary"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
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

func TestBuildAgentCommandWithSpecIsolationAcrossDialects(t *testing.T) {
	spec := &AgentLaunchSpec{
		Executable: "/opt/bin/agy",
		ExtraArgs:  []string{"--gemini_dir", "/Users/me/.vortex/runtime-profiles/agy/cli-wt-1"},
		Env: []domain.EnvVar{
			{Key: "VORTEX_AGY_BRAIN_DIR", Value: "/Users/me/.vortex/runtime-profiles/agy/state/brain"},
			{Key: "AGY_CLI_DISABLE_AUTO_UPDATE", Value: "true"},
			{Key: "BAD;INJECT", Value: "nope"},
		},
		UnsetEnv: []string{"CLAUDECODE", "CODEX_THREAD_ID", "INVALID KEY"},
	}

	// 1. POSIX (zsh)
	zsh := ResolvedShell{ID: domain.CLIShellZsh, Label: "Zsh", Path: "/bin/zsh", Dialect: "posix"}
	zshCmd := buildAgentCommandWithShellSpec("agy", "", "check diff", zsh, spec)
	zshScript := zshCmd[len(zshCmd)-1]
	for _, want := range []string{
		`[ -x '/opt/bin/agy' ]`,
		`unset CLAUDECODE CODEX_THREAD_ID;`,
		`exec env VORTEX_AGY_BRAIN_DIR='/Users/me/.vortex/runtime-profiles/agy/state/brain' AGY_CLI_DISABLE_AUTO_UPDATE='true' '/opt/bin/agy' --gemini_dir '/Users/me/.vortex/runtime-profiles/agy/cli-wt-1' -i 'check diff'`,
	} {
		if !strings.Contains(zshScript, want) {
			t.Fatalf("POSIX isolated script missing %q:\n%s", want, zshScript)
		}
	}
	if strings.Contains(zshScript, "BAD;INJECT") || strings.Contains(zshScript, "INVALID KEY") {
		t.Fatalf("POSIX script leaked invalid env keys:\n%s", zshScript)
	}

	// 2. Fish
	fish := ResolvedShell{ID: domain.CLIShellFish, Label: "Fish", Path: "/opt/homebrew/bin/fish", Dialect: "posix"}
	fishCmd := buildAgentCommandWithShellSpec("agy", "", "check O'Brien", fish, spec)
	fishScript := fishCmd[len(fishCmd)-1]
	if !strings.Contains(fishScript, `set -e CLAUDECODE CODEX_THREAD_ID;`) ||
		!strings.Contains(fishScript, `test -x '/opt/bin/agy'`) ||
		!strings.Contains(fishScript, `--gemini_dir '/Users/me/.vortex/runtime-profiles/agy/cli-wt-1' -i 'check O\'Brien'`) {
		t.Fatalf("unexpected Fish isolated script:\n%s", fishScript)
	}

	// 3. PowerShell (restores env in finally block)
	psSh := ResolvedShell{ID: domain.CLIShellPwsh, Label: "PowerShell 7", Path: "pwsh.exe", Dialect: "pwsh"}
	claudeSpec := &AgentLaunchSpec{
		ExtraArgs: []string{"--setting-sources=", "--strict-mcp-config", "--mcp-config", `C:\vortex\mcp.json`},
		Env:       []domain.EnvVar{{Key: "CLAUDE_CONFIG_DIR", Value: `C:\vortex\claude\cli`}},
		UnsetEnv:  []string{"CLAUDECODE"},
	}
	psCmd := buildAgentCommandWithShellSpec("claude", "", "hello", psSh, claudeSpec)
	psScript := psCmd[len(psCmd)-1]
	for _, want := range []string{
		`Remove-Item Env:CLAUDECODE -ErrorAction SilentlyContinue;`,
		`$env:CLAUDE_CONFIG_DIR = 'C:\vortex\claude\cli';`,
		`& claude '--setting-sources=' --strict-mcp-config --mcp-config 'C:\vortex\mcp.json' 'hello'`,
		`finally`,
	} {
		if !strings.Contains(psScript, want) {
			t.Fatalf("PowerShell isolated script missing %q:\n%s", want, psScript)
		}
	}

	// 4. CMD (uses setlocal / endlocal)
	cmdSh := ResolvedShell{ID: domain.CLIShellCMD, Label: "CMD", Path: "cmd.exe", Dialect: "cmd"}
	codexSpec := &AgentLaunchSpec{
		Env:      []domain.EnvVar{{Key: "CODEX_HOME", Value: `C:\vortex\codex\cli`}},
		UnsetEnv: []string{"CODEX_THREAD_ID"},
	}
	cmdToks := buildAgentCommandWithShellSpec("codex", "", "run tests", cmdSh, codexSpec)
	cmdScript := cmdToks[len(cmdToks)-1]
	for _, want := range []string{`setlocal`, `set "CODEX_THREAD_ID="`, `set "CODEX_HOME=C:\vortex\codex\cli"`, `codex "run tests"`, `endlocal`} {
		if !strings.Contains(cmdScript, want) {
			t.Fatalf("CMD isolated script missing %q:\n%s", want, cmdScript)
		}
	}

	// 5. Nushell (uses do { hide-env -i ...; with-env { ... } { ... } })
	nuSh := ResolvedShell{ID: domain.CLIShellNushell, Label: "Nushell", Path: "/opt/homebrew/bin/nu", Dialect: "nu"}
	nuCmd := buildAgentCommandWithShellSpec("codex", "", "hi", nuSh, codexSpec)
	nuScript := nuCmd[len(nuCmd)-1]
	if !strings.Contains(nuScript, `do { hide-env -i CODEX_THREAD_ID; with-env { CODEX_HOME: 'C:\vortex\codex\cli' } { ^codex 'hi' } }`) {
		t.Fatalf("unexpected Nushell isolated script:\n%s", nuScript)
	}

	// 6. WSL strips host Windows C:\ paths so Linux agents inside WSL are not broken.
	wslSh := ResolvedShell{ID: domain.CLIShellWSL, Label: "WSL", Path: "wsl.exe", Dialect: "wsl"}
	wslSpec := &AgentLaunchSpec{
		Executable: `C:\Users\me\.local\bin\codex.exe`,
		ExtraArgs:  []string{"--gemini_dir", `C:\Users\me\.vortex\agy`},
		Env: []domain.EnvVar{
			{Key: "CODEX_HOME", Value: `C:\Users\me\.vortex\codex\cli`},
			{Key: "DISABLE_AUTOUPDATER", Value: "1"},
		},
		UnsetEnv: []string{"CODEX_THREAD_ID"},
	}
	wslCmd := buildAgentCommandWithShellSpec("codex", "", "hi", wslSh, wslSpec)
	wslScript := wslCmd[len(wslCmd)-1]
	if strings.Contains(wslScript, `C:\`) || !strings.Contains(wslScript, `DISABLE_AUTOUPDATER='1'`) || !strings.Contains(wslScript, `unset CODEX_THREAD_ID;`) {
		t.Fatalf("unexpected WSL sanitized script:\n%s", wslScript)
	}
}

func TestDAGLaunchNodeDelegatesToTabSpawner(t *testing.T) {
	m := NewManager(t.TempDir())
	var got SpawnParams
	m.SetTabSpawner(func(_ context.Context, p SpawnParams) (AgentTab, error) {
		got = p
		return AgentTab{BlockID: "vpty-9", Title: p.Name, AgentKind: p.AgentKind}, nil
	})
	body := `{"title":"Code Review","kind":"agent","runner":"agy","sandbox":"readonly","prompt":"inspect diff"}`
	req := httptest.NewRequest(http.MethodPost, "/api/dag/launch-node?token="+m.portalToken, strings.NewReader(body))
	rec := httptest.NewRecorder()
	m.handleDAGLaunchNode(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", rec.Code, rec.Body.String())
	}
	if got.AgentKind != "agy" || !strings.Contains(got.Name, "Code Review") || !strings.Contains(got.InitialPrompt, "inspect diff") {
		t.Fatalf("expected DAG launch to delegate to SetTabSpawner, got %+v", got)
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
