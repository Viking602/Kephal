package tern

import (
	"bytes"
	"context"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

func TestManagerIsolatedFirstScreenAndInput(t *testing.T) {
	if _, err := exec.LookPath("tern"); err != nil {
		t.Skip("tern binary not installed")
	}

	tmp := t.TempDir()
	cfgDir := filepath.Join(tmp, "tern-cfg")
	sock := filepath.Join(tmp, "d.sock")
	personal := []string{"sh", "-c", "cat"}
	worker := []string{"sh", "-c", "printf 'FIRST_SCREEN_READY\\n'; cat"}
	if runtime.GOOS == "windows" {
		sock = `\\.\pipe\kephal-tern-test-` + randomHex(8)
		personal = []string{"cmd.exe", "/D", "/Q"}
		worker = []string{"powershell.exe", "-NoProfile", "-Command", `[Console]::WriteLine('FIRST_SCREEN_READY'); while ($null -ne ($line = [Console]::ReadLine())) { [Console]::WriteLine($line) }`}
	}
	if runtime.GOOS == "darwin" && len(sock) >= 96 {
		// macOS sockaddr_un.sun_path is limited to 104 bytes; use a short /tmp dir for the socket.
		if shortDir, serr := os.MkdirTemp("/tmp", "vtern-*"); serr == nil {
			sock = filepath.Join(shortDir, "d.sock")
			t.Cleanup(func() { _ = os.RemoveAll(shortDir) })
		}
	}
	m := NewManager(filepath.Join(tmp, "kephal-data"))
	m.SetIsolatedEnv(cfgDir, sock)
	t.Cleanup(func() {
		m.Close()
		_, _ = m.runTern(context.Background(), "daemon", "stop", "--socket", sock)
	})

	ctx := context.Background()
	if err := m.EnsureStarted(ctx); err != nil {
		t.Fatalf("EnsureStarted: %v", err)
	}

	// Create an unrelated personal 'Default' session in Tern and ensure Kephal Status ignores it.
	_, err := m.runTern(ctx, append([]string{"new", "session", "Default", "--cwd", tmp, "--keep-open", "--json", "--"}, personal...)...)
	if err != nil {
		t.Fatalf("create personal session: %v", err)
	}
	stEmpty, err := m.Status(ctx)
	if err != nil {
		t.Fatalf("Status before Kephal spawn: %v", err)
	}
	if len(stEmpty.Tabs) != 0 {
		t.Fatalf("expected personal Default session tabs to be excluded, got %+v", stEmpty.Tabs)
	}

	tab, err := m.SpawnAgentTab(ctx, SpawnParams{
		Name:        "Claude · Issue #42",
		SessionName: "claude-worker",
		AgentKind:   "claude",
		Cwd:         tmp,
		Command:     worker,
	})
	if err != nil {
		t.Fatalf("SpawnAgentTab: %v", err)
	}
	if tab.BlockID == "" || tab.PortalURL == "" {
		t.Fatalf("expected non-empty block and portal URL, got %+v", tab)
	}

	// Verify unauthorized portal access is rejected.
	resp, err := http.Get(strings.Split(tab.PortalURL, "?")[0])
	if err != nil {
		t.Fatalf("GET unauthorized portal: %v", err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 without token, got %d", resp.StatusCode)
	}

	// Wait for first screen output in Tern block.
	var frameHTML string
	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		html, cerr := m.CaptureHTML(ctx, tab.BlockID, true)
		if cerr == nil && strings.Contains(html, "FIRST_SCREEN_READY") {
			frameHTML = html
			break
		}
		time.Sleep(80 * time.Millisecond)
	}
	if !strings.Contains(frameHTML, "FIRST_SCREEN_READY") {
		t.Fatalf("expected FIRST_SCREEN_READY in captured HTML, got %q", frameHTML)
	}

	// Verify /api/frame HTTP endpoint + ETag 304 behavior.
	frameURL := strings.Replace(tab.PortalURL, "/?", "/api/frame?", 1)
	fResp, err := http.Get(frameURL)
	if err != nil {
		t.Fatalf("GET /api/frame: %v", err)
	}
	body, _ := io.ReadAll(fResp.Body)
	_ = fResp.Body.Close()
	etag := fResp.Header.Get("ETag")
	if fResp.StatusCode != http.StatusOK || etag == "" || !bytes.Contains(body, []byte("FIRST_SCREEN_READY")) {
		t.Fatalf("unexpected /api/frame response status=%d etag=%q body=%s", fResp.StatusCode, etag, string(body))
	}

	req304, _ := http.NewRequest(http.MethodGet, frameURL, nil)
	req304.Header.Set("If-None-Match", etag)
	resp304, err := http.DefaultClient.Do(req304)
	if err != nil {
		t.Fatalf("GET /api/frame with ETag: %v", err)
	}
	_ = resp304.Body.Close()
	if resp304.StatusCode != http.StatusNotModified {
		t.Fatalf("expected 304 Not Modified on unchanged frame, got %d", resp304.StatusCode)
	}

	// Send human confirmation input through /api/input and verify echo in `cat`.
	inputURL := strings.Split(tab.PortalURL, "/?")[0] + "/api/input?token=" + m.portalToken
	payload, _ := json.Marshal(SendParams{BlockID: tab.BlockID, Kind: "text", Value: "HUMAN_CONFIRMED_OK\n"})
	inResp, err := http.Post(inputURL, "application/json", bytes.NewReader(payload))
	if err != nil {
		t.Fatalf("POST /api/input: %v", err)
	}
	_ = inResp.Body.Close()
	if inResp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 from /api/input, got %d", inResp.StatusCode)
	}

	confirmed := false
	deadline = time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		txt, terr := m.CaptureText(ctx, tab.BlockID)
		if terr == nil && strings.Contains(txt, "HUMAN_CONFIRMED_OK") {
			confirmed = true
			break
		}
		time.Sleep(80 * time.Millisecond)
	}
	if !confirmed {
		t.Fatal("expected HUMAN_CONFIRMED_OK to appear in Tern pane after input")
	}

	// Verify /dag canvas page and /api/nodes plugin studio endpoint serve cleanly.
	dagResp, err := http.Get(m.DAGURL())
	if err != nil {
		t.Fatalf("GET /dag: %v", err)
	}
	dagBody, _ := io.ReadAll(dagResp.Body)
	_ = dagResp.Body.Close()
	if dagResp.StatusCode != http.StatusOK || !bytes.Contains(dagBody, []byte("模板编辑器")) || !bytes.Contains(dagBody, []byte("节点编辑器")) {
		t.Fatalf("unexpected /dag response: status=%d len=%d", dagResp.StatusCode, len(dagBody))
	}

	nodesURL := strings.Split(tab.PortalURL, "/?")[0] + "/api/nodes?token=" + m.portalToken
	savedNode := NodePlugin{
		ID:         "ryn-fps-probe",
		Name:       "Ryn 切页帧率黑盒探针",
		Category:   "verification",
		Outputs:    []string{"passed", "fps_drop"},
		Properties: []NodeProperty{{Name: "min_fps", Type: "number", Label: "最低帧率", Default: "58"}},
		Sandbox:    NodeSandbox{Mode: "container", Mounts: []NodeMount{{Path: "src", Access: "deny"}, {Path: "tests", Access: "rw"}}},
		Runner:     NodeRunner{Kind: "exec", Runtime: "shell", Command: []string{"sh", "entrypoint.sh"}},
		ScriptName: "entrypoint.sh",
		ScriptBody: "#!/usr/bin/env sh\necho ok\n",
	}
	nb, _ := json.Marshal(savedNode)
	nResp, err := http.Post(nodesURL, "application/json", bytes.NewReader(nb))
	if err != nil {
		t.Fatalf("POST /api/nodes: %v", err)
	}
	nBody, _ := io.ReadAll(nResp.Body)
	_ = nResp.Body.Close()
	if nResp.StatusCode != http.StatusOK || !bytes.Contains(nBody, []byte("ryn-fps-probe")) {
		t.Fatalf("expected saved node plugin in /api/nodes response, status=%d body=%s", nResp.StatusCode, string(nBody))
	}
}

func TestMergeProcessEnvOverrides(t *testing.T) {
	base := []string{"PATH=/usr/bin", "HOME=/Users/dev", "HTTPS_PROXY=http://old:8080"}
	extra := []string{"HTTPS_PROXY=http://new:7890", "OPENAI_API_KEY=sk-test"}
	merged := mergeProcessEnvOverrides(base, extra)

	got := map[string]int{}
	vals := map[string]string{}
	for _, kv := range merged {
		k, v, ok := strings.Cut(kv, "=")
		if !ok {
			t.Fatalf("malformed env entry %q", kv)
		}
		got[k]++
		vals[k] = v
	}
	if vals["PATH"] != "/usr/bin" || vals["HOME"] != "/Users/dev" {
		t.Fatalf("parent env lost: %+v", vals)
	}
	if vals["HTTPS_PROXY"] != "http://new:7890" || got["HTTPS_PROXY"] != 1 {
		t.Fatalf("expected HTTPS_PROXY overridden without duplicate, got val=%q count=%d", vals["HTTPS_PROXY"], got["HTTPS_PROXY"])
	}
	if vals["OPENAI_API_KEY"] != "sk-test" {
		t.Fatalf("expected custom runtime env OPENAI_API_KEY, got %+v", vals)
	}
}

func TestWriteEphemeralTernEnvFileExecutesAndSelfDeletes(t *testing.T) {
	tmp := t.TempDir()
	posixSh := ResolvedShell{ID: domain.CLIShellZsh, Label: "Zsh", Path: "/bin/zsh", Dialect: "posix"}
	secret := "sk-secret'quote $HOME value"
	envPath, keys, err := writeEphemeralTernEnvFile(tmp, posixSh, []string{
		"OPENAI_API_KEY=" + secret,
		"HTTPS_PROXY=http://127.0.0.1:7890",
	})
	if err != nil || envPath == "" {
		t.Fatalf("writeEphemeralTernEnvFile failed: path=%q err=%v", envPath, err)
	}
	if len(keys) != 2 || keys[0] != "OPENAI_API_KEY" || keys[1] != "HTTPS_PROXY" {
		t.Fatalf("unexpected keys: %v", keys)
	}
	if runtime.GOOS != "windows" {
		st, serr := os.Stat(envPath)
		if serr != nil {
			t.Fatalf("stat env file: %v", serr)
		}
		if perm := st.Mode().Perm(); perm != 0o600 {
			t.Fatalf("expected 0600 permissions on secret env file, got %o", perm)
		}
		// Verify POSIX Tern launch command sources the env file, delivers secret to agent, and deletes the file.
		cmd := BuildTernLaunchCommandWithSpec("codex", "", "", posixSh, &AgentLaunchSpec{
			Executable:  "/bin/sh",
			ExtraArgs:   []string{"-c", `printf '%s|%s' "$OPENAI_API_KEY" "$HTTPS_PROXY"`},
			EnvFile:     envPath,
			EnvFileKeys: keys,
		})
		if len(cmd) != 1 || strings.Contains(cmd[0], "sk-secret") {
			t.Fatalf("Tern launch command must not leak secret value in argv, got %v", cmd)
		}
		out, rerr := exec.Command("/bin/sh", "-c", cmd[0]).Output()
		if rerr != nil {
			t.Fatalf("execute generated Tern POSIX launch script: %v (script=%s)", rerr, cmd[0])
		}
		want := secret + "|http://127.0.0.1:7890"
		if !strings.Contains(string(out), want) {
			t.Fatalf("expected agent process to receive %q, got %q", want, string(out))
		}
		if _, statErr := os.Stat(envPath); !os.IsNotExist(statErr) {
			t.Fatalf("expected ephemeral env file %q to be deleted after sourcing", envPath)
		}

		// Also verify missing-binary fallback branch deletes the ephemeral secret env file immediately.
		missingPath, missingKeys, merr := writeEphemeralTernEnvFile(tmp, posixSh, []string{"OPENAI_API_KEY=sk-missing-bin"})
		if merr != nil || missingPath == "" {
			t.Fatalf("writeEphemeralTernEnvFile (missing bin): %v", merr)
		}
		missingCmd := BuildTernLaunchCommandWithSpec("codex", "", "", ResolvedShell{ID: domain.CLIShellSh, Label: "sh", Path: "/usr/bin/true", Dialect: "posix"}, &AgentLaunchSpec{
			Executable:  "/nonexistent/kephal-missing-cli-bin",
			EnvFile:     missingPath,
			EnvFileKeys: missingKeys,
		})
		_ = exec.Command("/bin/sh", "-c", missingCmd[0]).Run()
		if _, statErr := os.Stat(missingPath); !os.IsNotExist(statErr) {
			t.Fatalf("expected ephemeral env file %q to be deleted even when CLI binary is missing", missingPath)
		}
	}

	// Verify PowerShell, Fish, CMD, and Nushell dialects also emit valid env-file loading commands without leaking values.
	for _, tc := range []struct {
		sh   ResolvedShell
		want string
	}{
		{ResolvedShell{ID: domain.CLIShellPowerShell, Path: `C:\pwsh.exe`, Dialect: "pwsh"}, "Remove-Item -LiteralPath"},
		{ResolvedShell{ID: domain.CLIShellCMD, Path: `C:\cmd.exe`, Dialect: "cmd"}, "del /f /q"},
		{ResolvedShell{ID: domain.CLIShellNushell, Path: `/usr/local/bin/nu`, Dialect: "nu"}, "from json"},
		{ResolvedShell{ID: domain.CLIShellFish, Path: `/opt/homebrew/bin/fish`, Dialect: "posix"}, "source "},
	} {
		ep, ek, eerr := writeEphemeralTernEnvFile(tmp, tc.sh, []string{"OPENAI_API_KEY=sk-top-secret"})
		if eerr != nil || ep == "" {
			t.Fatalf("%s writeEphemeralTernEnvFile failed: %v", tc.sh.ID, eerr)
		}
		toks := BuildTernLaunchCommandWithSpec("claude", "", "", tc.sh, &AgentLaunchSpec{EnvFile: ep, EnvFileKeys: ek})
		joined := strings.Join(toks, " ")
		if strings.Contains(joined, "sk-top-secret") {
			t.Fatalf("%s launch command leaked secret in argv: %s", tc.sh.ID, joined)
		}
		checkStr := joined
		if tc.sh.Dialect == "pwsh" {
			idx := strings.Index(joined, "-EncodedCommand ")
			if idx >= 0 {
				checkStr = decodeUTF16LEBase64(t, strings.TrimSpace(joined[idx+len("-EncodedCommand "):]))
			}
		}
		if !strings.Contains(checkStr, tc.want) {
			t.Fatalf("%s launch command missing %q: %s", tc.sh.ID, tc.want, checkStr)
		}
		_ = os.Remove(ep)
	}
}
