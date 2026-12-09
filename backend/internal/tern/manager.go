package tern

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/platform"
	"kephal/internal/terminal"
)

// AgentTab describes one persistent CLI terminal pane/tab mapped to an agent or shell
// (hosted by built-in terminal PTY, Tern daemon, or an external terminal program).
type AgentTab struct {
	SessionID     int64                   `json:"session_id"`
	SessionName   string                  `json:"session_name"`
	TabID         int64                   `json:"tab_id"`
	TabNumber     int                     `json:"tab_number"`
	TabName       string                  `json:"tab_name"`
	BlockID       string                  `json:"block_id"`
	Title         string                  `json:"title"`
	AgentKind     string                  `json:"agent_kind"`            // "claude", "codex", "agy", "shell"
	HostKind      string                  `json:"host_kind,omitempty"`   // "builtin", "tern", "external"
	HostID        string                  `json:"host_id,omitempty"`     // "builtin", "tern", "wt", "wezterm", "custom", ...
	HostLabel     string                  `json:"host_label,omitempty"`  // Human-readable terminal host name
	ShellLabel    string                  `json:"shell_label,omitempty"` // Human-readable shell label
	Sandbox       string                  `json:"sandbox,omitempty"`     // OS sandbox backend jailing the agent ("" = host)
	PID           int                     `json:"pid,omitempty"`
	Cwd           string                  `json:"cwd"`
	Program       string                  `json:"program"`
	Command       string                  `json:"command"`
	Cols          int                     `json:"cols"`
	Rows          int                     `json:"rows"`
	Live             bool                    `json:"live"`
	Shown            bool                    `json:"shown"`
	Focused          bool                    `json:"focused"`
	Exited           *int                    `json:"exited,omitempty"`
	LiveTitle        string                  `json:"live_title,omitempty"`
	LiveCwd          string                  `json:"live_cwd,omitempty"`
	LiveLocation     string                  `json:"live_location,omitempty"`
	LiveRemoteTarget string                  `json:"live_remote_target,omitempty"`
	ProgramStatus    *terminal.ProgramStatus `json:"program_status,omitempty"`
	PortalURL        string                  `json:"portal_url"`
	WebGPUURL        string                  `json:"webgpu_url"`
}

// IsPlainShellKind reports whether kind represents an ordinary interactive shell
// terminal rather than an AI agent CLI session.
func IsPlainShellKind(kind string) bool {
	k := strings.ToLower(strings.TrimSpace(kind))
	return k == "" || k == "shell"
}

// IsGenericPlainShellTitle reports whether title is a default/legacy placeholder
// plain-shell name (such as "SHELL CLI" or "SHELL #1") that should yield to the
// terminal's live accessed address or directory name.
func IsGenericPlainShellTitle(title string) bool {
	s := strings.TrimSpace(title)
	if s == "" {
		return true
	}
	lower := strings.ToLower(s)
	switch lower {
	case "shell", "shell cli", "local shell", "terminal", "终端", "本地终端", "本地 shell", "本地终端 (shell)":
		return true
	}
	if rest, ok := strings.CutPrefix(lower, "shell #"); ok && rest != "" {
		for i := 0; i < len(rest); i++ {
			if rest[i] < '0' || rest[i] > '9' {
				return false
			}
		}
		return true
	}
	return false
}

// FormatTerminalPathName returns a concise human-readable location label for a
// local directory path (e.g. "/Users/alice/work/Akivili" -> "Akivili", home -> "~").
func FormatTerminalPathName(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	if s == "~" || s == "~/" || s == `~\` {
		return "~"
	}
	norm := strings.ReplaceAll(s, `\`, `/`)
	if norm == "/" {
		return "/"
	}
	norm = strings.TrimRight(norm, "/")
	if norm == "" {
		return "/"
	}
	if len(norm) == 2 && ((norm[0] >= 'A' && norm[0] <= 'Z') || (norm[0] >= 'a' && norm[0] <= 'z')) && norm[1] == ':' {
		return norm + "/"
	}
	if home, err := os.UserHomeDir(); err == nil && strings.TrimSpace(home) != "" {
		homeNorm := strings.TrimRight(strings.ReplaceAll(strings.TrimSpace(home), `\`, `/`), "/")
		if homeNorm != "" && strings.EqualFold(norm, homeNorm) {
			return "~"
		}
	}
	if idx := strings.LastIndexByte(norm, '/'); idx >= 0 && idx+1 < len(norm) {
		return norm[idx+1:]
	}
	return norm
}

// DefaultCLITabTitle builds the fallback display title for a new CLI tab.
// Plain shell tabs derive their name from their working directory instead of "SHELL #N".
func DefaultCLITabTitle(agentKind, cwd string, seq int) string {
	if IsPlainShellKind(agentKind) {
		if loc := FormatTerminalPathName(cwd); loc != "" {
			return loc
		}
		return "Terminal"
	}
	return fmt.Sprintf("%s #%d", strings.ToUpper(strings.TrimSpace(agentKind)), seq)
}

// DefaultKephalSession is Kephal's dedicated persistent Tern session name so random
// personal host shell panes never clutter Kephal's Agent CLI tab list.
const DefaultKephalSession = "kephal-agents"

// WorkflowMeta summarizes a built-in or human-saved custom DAG workflow definition.
type WorkflowMeta struct {
	ID      string `json:"id"`
	Name    string `json:"name"`
	Builtin bool   `json:"builtin"`
}

// Status reports the live state of CLI Mode terminals (built-in terminal, Tern, external),
// web server, portal, DAG URL, capabilities, and active tabs.
type Status struct {
	Available          bool                            `json:"available"`
	Version            string                          `json:"version"`
	BinaryPath         string                          `json:"binary_path"`
	WebServing         bool                            `json:"web_serving"`
	WebGPUURL          string                          `json:"webgpu_url"`
	PortalURL          string                          `json:"portal_url"`
	DAGURL             string                          `json:"dag_url"`
	Diagnostic         string                          `json:"diagnostic,omitempty"`
	LastSpawnedBlockID string                          `json:"last_spawned_block_id,omitempty"`
	Workflows          []WorkflowMeta                  `json:"workflows,omitempty"`
	Tabs               []AgentTab                      `json:"tabs"`
	Capabilities       *domain.CLITerminalCapabilities `json:"capabilities,omitempty"`
}

// SpawnParams configures a new persistent agent tab inside CLI Mode.
type SpawnParams struct {
	Colors        terminal.DefaultColors `json:"-"` // built-in emulator only
	Name          string                 `json:"name"`
	AgentKind     string                 `json:"agent_kind"`
	Model         string                 `json:"model,omitempty"`
	Cwd           string                 `json:"cwd"`
	InitialPrompt string                 `json:"initial_prompt,omitempty"`
	TaskFile      string                 `json:"task_file,omitempty"`
	SessionName   string                 `json:"session_name,omitempty"`
	Command       []string               `json:"command,omitempty"`
	HostOverride  string                 `json:"host_override,omitempty"`
	ShellOverride string                 `json:"shell_override,omitempty"`
	Launch        *AgentLaunchSpec       `json:"-"` // internal isolation/runtime overrides
	ExtraEnv      []string               `json:"-"` // internal process-level runtime env overrides (KEY=VAL)
}

// SendParams delivers keyboard text, key chords, or bracketed paste to a Tern block.
type SendParams struct {
	BlockID string `json:"block_id"`
	Kind    string `json:"kind"` // "text", "keys", "paste"
	Value   string `json:"value"`
}

// Manager supervises Kephal's connection to the persistent host Tern daemon,
// `tern web serve`, and the local 127.0.0.1 WebView portal.
type Manager struct {
	dataDir string

	mu               sync.Mutex
	configDir        string
	daemonSocket     string
	portalToken      string
	portalAddr       string
	portalSrv        *http.Server
	webProcess       *platform.Process
	starting         *ternStart
	webGPUURL        string
	webDiag          string
	versionCache     string
	daemonReady      bool
	managedSessions  map[string]bool
	lastSpawnedBlock string
	defaultCwd       string
	cliConfig        domain.CLITerminalConfig
	spawnHook        func(context.Context, SpawnParams) (AgentTab, error)
	closed           bool

	dagMu    sync.RWMutex
	dagState json.RawMessage
}

type ternStart struct {
	done   chan struct{}
	cancel context.CancelFunc
	err    error
}

func NewManager(dataDir string) *Manager {
	tok := randomHex(24)
	return &Manager{
		dataDir:     dataDir,
		portalToken: tok,
		cliConfig:   domain.DefaultCLITerminalConfig(),
		managedSessions: map[string]bool{
			DefaultKephalSession: true,
		},
	}
}

// SetConfig updates the active CLI terminal & shell preferences used when resolving Tern & shell commands.
func (m *Manager) SetConfig(cfg domain.CLITerminalConfig) {
	m.mu.Lock()
	next := domain.NormalizeCLITerminalConfig(cfg)
	if m.cliConfig.TernPath != next.TernPath {
		m.daemonReady = false
		m.versionCache = ""
	}
	m.cliConfig = next
	m.mu.Unlock()
}

// Config returns a copy of the active CLI terminal & shell preferences.
func (m *Manager) Config() domain.CLITerminalConfig {
	m.mu.Lock()
	defer m.mu.Unlock()
	return domain.NormalizeCLITerminalConfig(m.cliConfig)
}

// SetTabSpawner registers a host-level spawner (e.g. App.spawnCLITab) used when
// portal/DAG endpoints launch an agent tab, ensuring configured terminal hosts and
// zero-intrusive Agent CLI isolation apply uniformly.
func (m *Manager) SetTabSpawner(fn func(context.Context, SpawnParams) (AgentTab, error)) {
	m.mu.Lock()
	m.spawnHook = fn
	m.mu.Unlock()
}

func (m *Manager) isManagedSession(name string) bool {
	trimmed := strings.TrimSpace(name)
	if trimmed == "" {
		return false
	}
	lower := strings.ToLower(trimmed)
	if trimmed == DefaultKephalSession || strings.HasPrefix(lower, "kephal-") {
		return true
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.managedSessions[trimmed]
}

// DAGStateJSON returns the latest saved DAG canvas state JSON if modified by the user.
func (m *Manager) DAGStateJSON() json.RawMessage {
	m.dagMu.RLock()
	defer m.dagMu.RUnlock()
	if len(m.dagState) == 0 {
		return nil
	}
	cp := make([]byte, len(m.dagState))
	copy(cp, m.dagState)
	return cp
}

// SetIsolatedEnv configures an isolated TERN_CONFIG_DIR and TERN_DAEMON_SOCKET (used in tests).
func (m *Manager) SetIsolatedEnv(configDir, daemonSocket string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.configDir = configDir
	m.daemonSocket = daemonSocket
	m.daemonReady = false
}

func randomHex(nBytes int) string {
	b := make([]byte, nBytes)
	if _, err := rand.Read(b); err != nil {
		return fmt.Sprintf("%d", time.Now().UnixNano())
	}
	return hex.EncodeToString(b)
}

func (m *Manager) resolveBinary() (string, error) {
	m.mu.Lock()
	custom := m.cliConfig.TernPath
	m.mu.Unlock()
	if p := ResolveTernBinary(custom); p != "" {
		return p, nil
	}
	return exec.LookPath("tern")
}

func (m *Manager) commandEnv() []string {
	return m.commandEnvWithConfigDir("")
}

func (m *Manager) commandEnvWithConfigDir(overrideConfigDir string) []string {
	m.mu.Lock()
	cfgDir := m.configDir
	sock := m.daemonSocket
	m.mu.Unlock()
	if cfgDir == "" && strings.TrimSpace(overrideConfigDir) != "" {
		cfgDir = strings.TrimSpace(overrideConfigDir)
	}

	base := os.Environ()
	out := make([]string, 0, len(base)+2)
	for _, kv := range base {
		// Strip pane/window scoping env vars and OSC7577_TOKEN so external tern
		// processes never inherit a caller pane's resume token (Design 8.4 Role 2).
		key, _, _ := strings.Cut(kv, "=")
		if strings.EqualFold(key, "OSC7577_TOKEN") || strings.HasPrefix(kv, "TERN_PANE=") || strings.HasPrefix(kv, "TERN_WINDOW_KEY=") {
			continue
		}
		if cfgDir != "" && strings.HasPrefix(kv, "TERN_CONFIG_DIR=") {
			continue
		}
		if sock != "" && strings.HasPrefix(kv, "TERN_DAEMON_SOCKET=") {
			continue
		}
		out = append(out, kv)
	}
	if cfgDir != "" {
		out = append(out, "TERN_CONFIG_DIR="+cfgDir)
	}
	if sock != "" {
		out = append(out, "TERN_DAEMON_SOCKET="+sock)
	}
	return out
}

func userTernSettingsPath() string {
	if runtime.GOOS == "windows" {
		if appData := strings.TrimSpace(os.Getenv("APPDATA")); appData != "" {
			return filepath.Join(appData, "Tern", "settings.json")
		}
		return ""
	}
	if xdg := strings.TrimSpace(os.Getenv("XDG_CONFIG_HOME")); xdg != "" {
		return filepath.Join(xdg, "tern", "settings.json")
	}
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		return filepath.Join(home, ".config", "tern", "settings.json")
	}
	return ""
}

// prepareTernShellConfigDir writes a Kephal-managed Tern settings.json overriding only
// `"shell"` to `sh.Path` (preserving the user's other Tern preferences). Passing it via
// `TERN_CONFIG_DIR` on `tern new session/tab` instructs Tern to spawn the exact chosen shell
// natively as the block's program while talking to the user's existing persistent Tern daemon.
func (m *Manager) prepareTernShellConfigDir(sh ResolvedShell) (string, error) {
	shellPath := strings.TrimSpace(sh.Path)
	if shellPath == "" || strings.TrimSpace(m.dataDir) == "" {
		return "", nil
	}
	cfgDir := filepath.Join(m.dataDir, "tern", "shell-cfg")
	if err := os.MkdirAll(cfgDir, 0o700); err != nil {
		return "", err
	}
	settings := make(map[string]any)
	if userPath := userTernSettingsPath(); userPath != "" {
		if raw, err := os.ReadFile(userPath); err == nil {
			// Strip optional UTF-8 BOM before decoding user's settings.json.
			raw = bytes.TrimPrefix(raw, []byte{0xEF, 0xBB, 0xBF})
			_ = json.Unmarshal(raw, &settings)
		}
	}
	settings["shell"] = shellPath
	data, err := json.MarshalIndent(settings, "", "  ")
	if err != nil {
		return "", err
	}
	data = append(data, '\n')
	dst := filepath.Join(cfgDir, "settings.json")
	if cur, err := os.ReadFile(dst); err == nil && bytes.Equal(cur, data) {
		return cfgDir, nil
	}
	tmp := dst + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return "", err
	}
	if err := os.Rename(tmp, dst); err != nil {
		_ = os.Remove(tmp)
		if err2 := os.WriteFile(dst, data, 0o600); err2 != nil {
			return "", err2
		}
	}
	return cfgDir, nil
}

func mergeProcessEnvOverrides(base, extra []string) []string {
	if len(extra) == 0 {
		return base
	}
	out := append([]string(nil), base...)
	for _, raw := range extra {
		k, _, ok := strings.Cut(raw, "=")
		k = strings.TrimSpace(k)
		if !ok || k == "" {
			continue
		}
		replaced := false
		for i, existing := range out {
			ek, _, hasEq := strings.Cut(existing, "=")
			if !hasEq {
				continue
			}
			same := ek == k
			if runtime.GOOS == "windows" {
				same = strings.EqualFold(ek, k)
			}
			if same {
				out[i] = raw
				replaced = true
				break
			}
		}
		if !replaced {
			out = append(out, raw)
		}
	}
	return out
}

func (m *Manager) runTern(ctx context.Context, args ...string) ([]byte, error) {
	return m.runTernWithConfigDirAndEnv(ctx, "", nil, args...)
}

func (m *Manager) runTernWithConfigDir(ctx context.Context, overrideConfigDir string, args ...string) ([]byte, error) {
	return m.runTernWithConfigDirAndEnv(ctx, overrideConfigDir, nil, args...)
}

func (m *Manager) runTernWithConfigDirAndEnv(ctx context.Context, overrideConfigDir string, extraEnv []string, args ...string) ([]byte, error) {
	bin, err := m.resolveBinary()
	if err != nil {
		return nil, fmt.Errorf("tern CLI not found in PATH: %w", err)
	}
	cmdCtx, cancel := context.WithTimeout(ctx, 6*time.Second)
	defer cancel()
	cmd := exec.CommandContext(cmdCtx, bin, args...)
	platform.Hide(cmd)
	cmd.WaitDelay = 2 * time.Second
	cmd.Env = mergeProcessEnvOverrides(m.commandEnvWithConfigDir(overrideConfigDir), extraEnv)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		errMsg := strings.TrimSpace(stderr.String())
		if errMsg == "" {
			errMsg = strings.TrimSpace(stdout.String())
		}
		if errMsg != "" {
			return nil, fmt.Errorf("%s", errMsg)
		}
		return nil, err
	}
	return stdout.Bytes(), nil
}

// EnsureStarted brings up the portal and ensures the persistent Tern daemon is reachable.
func (m *Manager) EnsureStarted(ctx context.Context) error {
	if err := m.EnsurePortal(); err != nil {
		return err
	}
	m.mu.Lock()
	if m.closed {
		m.mu.Unlock()
		return errors.New("tern manager is closed")
	}
	if pending := m.starting; pending != nil {
		m.mu.Unlock()
		select {
		case <-pending.done:
			return pending.err
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	if m.daemonReady && m.webProcess != nil && m.versionCache != "" {
		m.mu.Unlock()
		return nil
	}
	startCtx, cancel := context.WithCancel(ctx)
	pending := &ternStart{done: make(chan struct{}), cancel: cancel}
	m.starting = pending
	m.mu.Unlock()
	defer cancel()

	err := m.startTern(startCtx)
	m.mu.Lock()
	pending.err = err
	m.starting = nil
	close(pending.done)
	m.mu.Unlock()
	return err
}

func (m *Manager) startTern(ctx context.Context) error {
	bin, err := m.resolveBinary()
	if err != nil {
		return nil // The DAG portal also works without Tern.
	}
	m.mu.Lock()
	needDaemon := !m.daemonReady
	socket := m.daemonSocket
	needVersion := m.versionCache == ""
	needWeb := m.webProcess == nil
	m.mu.Unlock()
	if needDaemon {
		// The launcher can detach a daemon, so use the null device for its
		// streams. Wait only for the short-lived login command.
		bootCtx, cancel := context.WithTimeout(ctx, 6*time.Second)
		args := []string{"daemon", "--login"}
		if socket != "" {
			args = append(args, "--socket", socket)
		}
		cmd := exec.CommandContext(bootCtx, bin, args...)
		cmd.Env = m.commandEnv()
		platform.Hide(cmd)
		err := cmd.Run()
		cancel()
		if err != nil {
			return fmt.Errorf("start tern daemon: %w", err)
		}
		m.mu.Lock()
		m.daemonReady = true
		m.mu.Unlock()
	}
	if needVersion {
		if out, err := m.runTern(ctx, "--version"); err == nil {
			m.mu.Lock()
			m.versionCache = strings.TrimSpace(string(out))
			m.mu.Unlock()
		}
	}
	if needWeb && ctx.Err() == nil {
		m.startWebServe(ctx, bin)
	}
	return ctx.Err()
}

func (m *Manager) startWebServe(ctx context.Context, bin string) {
	ternDir := filepath.Join(m.dataDir, "tern")
	if err := os.MkdirAll(ternDir, 0o700); err != nil {
		return
	}
	tokFile := filepath.Join(ternDir, "web-token")
	webTok := randomHex(24)
	if err := os.WriteFile(tokFile, []byte(webTok+"\n"), 0o600); err != nil {
		return
	}
	_ = os.Chmod(tokFile, 0o600)

	cmd := exec.Command(bin, "web", "serve", "--listen", "127.0.0.1:0", "--token", tokFile)
	cmd.Env = m.commandEnv()
	stdout, childOut, err := platform.OpenChildOutputPipe()
	if err != nil {
		return
	}
	cmd.Stdout = childOut
	errFile := filepath.Join(ternDir, "web-serve.err")
	ef, _ := os.OpenFile(errFile, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if ef != nil {
		cmd.Stderr = ef
	}
	proc, err := platform.Start(cmd)
	_ = childOut.Close()
	if ef != nil {
		_ = ef.Close()
	}
	if err != nil {
		_ = stdout.Close()
		m.mu.Lock()
		m.webDiag = err.Error()
		m.mu.Unlock()
		return
	}

	exited := make(chan struct{})
	go func() {
		_ = proc.Wait()
		close(exited)
		_ = stdout.Close()
		m.mu.Lock()
		if m.webProcess == proc {
			m.webProcess = nil
			m.webGPUURL = ""
		}
		m.mu.Unlock()
	}()

	lineCh := make(chan string, 1)
	go func() {
		sc := bufio.NewScanner(stdout)
		if sc.Scan() {
			lineCh <- strings.TrimSpace(sc.Text())
		} else {
			lineCh <- ""
		}
		_, _ = io.Copy(io.Discard, stdout)
	}()

	ready, stop := context.WithTimeout(ctx, 1500*time.Millisecond)
	defer stop()
	var line string
	select {
	case line = <-lineCh:
	case <-exited:
	case <-ready.Done():
	}
	var announced struct {
		URL string `json:"url"`
	}
	if line != "" && json.Unmarshal([]byte(line), &announced) == nil && announced.URL != "" {
		m.mu.Lock()
		select {
		case <-exited:
			m.mu.Unlock()
			return
		default:
		}
		if !m.closed && ctx.Err() == nil {
			m.webProcess = proc
			m.webGPUURL = rewriteLocalhostURL(announced.URL)
			m.webDiag = ""
			m.mu.Unlock()
			return
		}
		m.mu.Unlock()
	}
	proc.Stop()
	diag := "tern web serve did not announce a listening URL"
	if f, err := os.Open(errFile); err == nil {
		raw, _ := io.ReadAll(io.LimitReader(f, 64<<10))
		_ = f.Close()
		if detail := strings.TrimSpace(string(raw)); detail != "" {
			diag = detail
		}
	}
	m.mu.Lock()
	m.webDiag = diag
	m.mu.Unlock()
}

func rewriteLocalhostURL(raw string) string {
	u, err := url.Parse(raw)
	if err != nil {
		return raw
	}
	if u.Hostname() == "127.0.0.1" {
		if port := u.Port(); port != "" {
			u.Host = "localhost:" + port
		} else {
			u.Host = "localhost"
		}
	}
	return u.String()
}

type ternLSOutput struct {
	Sessions []struct {
		ID    int64  `json:"id"`
		Name  string `json:"name"`
		Shown bool   `json:"shown"`
		Tabs  []struct {
			ID     int64   `json:"id"`
			Number int     `json:"number"`
			Name   *string `json:"name"`
			Shown  bool    `json:"shown"`
			Blocks []struct {
				ID      int64    `json:"id"`
				Title   string   `json:"title"`
				Cwd     string   `json:"cwd"`
				Program string   `json:"program"`
				Args    []string `json:"args"`
				Command *string  `json:"command"`
				File    string   `json:"file"`
				Cols    int      `json:"cols"`
				Rows    int      `json:"rows"`
				Exited  *int     `json:"exited"`
				Focused bool     `json:"focused"`
				Live    bool     `json:"live"`
			} `json:"blocks"`
		} `json:"tabs"`
	} `json:"sessions"`
}

func classifyAgentKind(sessionName, tabName, title, program string, args []string, cmdPtr *string) string {
	joined := strings.ToLower(strings.Join([]string{
		sessionName, tabName, title, program, strings.Join(args, " "),
		func() string {
			if cmdPtr != nil {
				return *cmdPtr
			}
			return ""
		}(),
	}, " "))
	switch {
	case strings.Contains(joined, "claude"):
		return "claude"
	case strings.Contains(joined, "codex"):
		return "codex"
	case strings.Contains(joined, "agy") || strings.Contains(joined, "antigravity"):
		return "agy"
	case joined == "pi" || strings.HasPrefix(joined, "pi ") || strings.Contains(joined, "/pi ") || strings.Contains(joined, `\pi `) || strings.HasSuffix(joined, "/pi") || strings.HasSuffix(joined, `\pi`):
		return "pi"
	case strings.Contains(joined, "dimcode") || strings.Contains(joined, "dima") || joined == "dim" || strings.HasPrefix(joined, "dim ") || strings.Contains(joined, "/dim ") || strings.Contains(joined, `\dim `) || strings.HasSuffix(joined, "/dim") || strings.HasSuffix(joined, `\dim`):
		return "dim"
	default:
		return "shell"
	}
}

func shellLabelFromBinary(raw string) (string, bool) {
	cleaned := strings.TrimSpace(raw)
	cleaned = strings.TrimLeft(cleaned, "^&'\"")
	cleaned = strings.TrimRight(cleaned, "'\"")
	if cleaned == "" {
		return "", false
	}
	base := strings.ToLower(strings.TrimSpace(filepath.Base(strings.ReplaceAll(cleaned, "\\", "/"))))
	switch base {
	case "nu.exe", "nu":
		return "Nushell", true
	case "pwsh.exe", "pwsh":
		return "PowerShell 7", true
	case "powershell.exe", "powershell":
		return "Windows PowerShell", true
	case "bash.exe":
		return "Git Bash", true
	case "bash":
		return "Bash", true
	case "cmd.exe", "cmd":
		return "CMD", true
	case "wsl.exe", "wsl":
		return "WSL", true
	case "zsh":
		return "Zsh", true
	case "fish":
		return "Fish", true
	case "sh":
		return "sh", true
	default:
		return "", false
	}
}

func firstShellTokenFromCommand(command string) string {
	s := strings.TrimSpace(command)
	if s == "" {
		return ""
	}
	s = strings.TrimLeft(s, "^& ")
	if len(s) == 0 {
		return ""
	}
	if s[0] == '\'' || s[0] == '"' {
		q := s[0]
		if end := strings.IndexByte(s[1:], q); end >= 0 {
			return s[1 : 1+end]
		}
	}
	if idx := strings.IndexAny(s, " \t"); idx >= 0 {
		return s[:idx]
	}
	return s
}

func detectTernBlockShellLabel(program, command string, fallbackCfg domain.CLITerminalConfig) string {
	// If the command explicitly invokes a shell (e.g. legacy wrapped block or `& 'powershell.exe' ...`),
	// prefer that concrete inner shell label over any outer wrapper.
	if tok := firstShellTokenFromCommand(command); tok != "" {
		if lbl, ok := shellLabelFromBinary(tok); ok {
			return lbl
		}
	}
	if lbl, ok := shellLabelFromBinary(program); ok {
		return lbl
	}
	if trimmed := strings.TrimSpace(program); trimmed != "" {
		return strings.TrimSuffix(filepath.Base(strings.ReplaceAll(trimmed, "\\", "/")), ".exe")
	}
	return ResolveShell(fallbackCfg).Label
}

func (m *Manager) PortalBlockURL(blockID string) string {
	m.mu.Lock()
	addr := m.portalAddr
	tok := m.portalToken
	m.mu.Unlock()
	if addr == "" {
		return ""
	}
	q := url.Values{}
	q.Set("token", tok)
	if blockID != "" {
		q.Set("block", blockID)
	}
	return fmt.Sprintf("http://%s/?%s", addr, q.Encode())
}

func (m *Manager) DAGURL() string {
	m.mu.Lock()
	addr := m.portalAddr
	tok := m.portalToken
	m.mu.Unlock()
	if addr == "" {
		return ""
	}
	q := url.Values{}
	q.Set("token", tok)
	return fmt.Sprintf("http://%s/dag?%s", addr, q.Encode())
}

// Status queries `tern ls --json` and returns all active terminal blocks as multi-tabs.
func (m *Manager) Status(ctx context.Context) (Status, error) {
	_ = m.EnsureStarted(ctx)

	portalBase := m.PortalBlockURL("")
	dagURL := m.DAGURL()
	workflows := m.ListSavedWorkflows()
	m.mu.Lock()
	webURL := m.webGPUURL
	webDiag := m.webDiag
	ver := m.versionCache
	lastBlk := m.lastSpawnedBlock
	m.mu.Unlock()

	bin, err := m.resolveBinary()
	if err != nil {
		return Status{
			Available:  false,
			PortalURL:  portalBase,
			DAGURL:     dagURL,
			Workflows:  workflows,
			Diagnostic: "未在 PATH 中检测到 tern 可执行文件（可通过 KEPHAL_TERN 指定路径）。",
		}, nil
	}

	raw, err := m.runTern(ctx, "ls", "--json")
	if err != nil {
		m.mu.Lock()
		m.daemonReady = false
		m.mu.Unlock()
		return Status{
			Available:          true,
			Version:            ver,
			BinaryPath:         bin,
			WebServing:         webURL != "",
			WebGPUURL:          webURL,
			PortalURL:          portalBase,
			DAGURL:             dagURL,
			Workflows:          workflows,
			Diagnostic:         err.Error(),
			LastSpawnedBlockID: lastBlk,
		}, nil
	}

	var ls ternLSOutput
	if err := json.Unmarshal(raw, &ls); err != nil {
		return Status{}, fmt.Errorf("parse tern ls: %w", err)
	}

	var tabs []AgentTab
	for _, sess := range ls.Sessions {
		if !m.isManagedSession(sess.Name) {
			continue
		}
		for _, tab := range sess.Tabs {
			tName := ""
			if tab.Name != nil {
				tName = strings.TrimSpace(*tab.Name)
			}
			for _, blk := range tab.Blocks {
				// Skip non-terminal file viewer blocks (`cols == 0 && program == "" && file != ""`).
				if blk.Program == "" && blk.File != "" && blk.Cols == 0 {
					continue
				}
				bid := strconv.FormatInt(blk.ID, 10)
				cmdStr := ""
				if blk.Command != nil {
					cmdStr = *blk.Command
				}
				kind := classifyAgentKind(sess.Name, tName, blk.Title, blk.Program, blk.Args, blk.Command)
				displayTitle := strings.TrimSpace(tName)
				if displayTitle == "" {
					displayTitle = strings.TrimSpace(blk.Title)
				}
				if displayTitle == "" {
					if sess.Name != "" && sess.Name != "Default" && sess.Name != DefaultKephalSession {
						displayTitle = sess.Name
					} else {
						displayTitle = fmt.Sprintf("%s #%d", strings.ToUpper(kind), tab.Number)
					}
				}
				tabs = append(tabs, AgentTab{
					SessionID:   sess.ID,
					SessionName: sess.Name,
					TabID:       tab.ID,
					TabNumber:   tab.Number,
					TabName:     tName,
					BlockID:     bid,
					Title:       displayTitle,
					AgentKind:   kind,
					HostKind:    domain.CLITermHostTern,
					HostID:      domain.CLITermHostTern,
					HostLabel:   "Tern",
					ShellLabel:  detectTernBlockShellLabel(blk.Program, cmdStr, m.Config()),
					Cwd:         blk.Cwd,
					Program:     blk.Program,
					Command:     cmdStr,
					Cols:        blk.Cols,
					Rows:        blk.Rows,
					Live:        blk.Live,
					Shown:       sess.Shown && tab.Shown,
					Focused:     blk.Focused,
					Exited:      blk.Exited,
					PortalURL:   m.PortalBlockURL(bid),
					WebGPUURL:   webURL,
				})
			}
		}
	}

	return Status{
		Available:          true,
		Version:            ver,
		BinaryPath:         bin,
		WebServing:         webURL != "",
		WebGPUURL:          webURL,
		PortalURL:          portalBase,
		DAGURL:             dagURL,
		Workflows:          workflows,
		Diagnostic:         webDiag,
		LastSpawnedBlockID: lastBlk,
		Tabs:               tabs,
	}, nil
}

// writeEphemeralTernEnvFile writes user-configured runtime env vars (such as API keys
// or proxies) to a 0600 owner-only one-shot file formatted for the target shell dialect.
// The Tern pane shell sources and immediately deletes this file before exec'ing the agent,
// so secrets reach daemon-hosted Tern tabs without appearing in command-line arguments.
func writeEphemeralTernEnvFile(dataDir string, sh ResolvedShell, extraEnv []string) (string, []string, error) {
	if sh.Dialect == "wsl" && runtime.GOOS == "windows" {
		return "", nil, nil
	}
	type envPair struct{ key, val string }
	var pairs []envPair
	seen := make(map[string]int, len(extraEnv))
	for _, raw := range extraEnv {
		k, v, ok := strings.Cut(raw, "=")
		k = strings.TrimSpace(k)
		if !ok || !isValidEnvKey(k) {
			continue
		}
		norm := k
		if sh.Dialect == "pwsh" || sh.Dialect == "cmd" {
			norm = strings.ToUpper(k)
		}
		if idx, exists := seen[norm]; exists {
			pairs[idx] = envPair{key: k, val: v}
		} else {
			seen[norm] = len(pairs)
			pairs = append(pairs, envPair{key: k, val: v})
		}
	}
	if len(pairs) == 0 {
		return "", nil, nil
	}

	envDir := os.TempDir()
	if strings.TrimSpace(dataDir) != "" {
		cand := filepath.Join(dataDir, "tern", "env")
		if err := os.MkdirAll(cand, 0o700); err == nil {
			envDir = cand
			sweepStaleTernEnvFiles(envDir, 5*time.Minute)
		}
	}

	isFish := sh.Dialect != "pwsh" && sh.Dialect != "cmd" && sh.Dialect != "nu" && sh.Dialect != "wsl" &&
		strings.Contains(strings.ToLower(filepath.Base(sh.Path)), "fish")

	var ext string
	var content []byte
	keys := make([]string, 0, len(pairs))
	for _, kv := range pairs {
		keys = append(keys, kv.key)
	}

	switch {
	case sh.Dialect == "pwsh":
		ext = ".ps1"
		var b strings.Builder
		for _, kv := range pairs {
			fmt.Fprintf(&b, "$env:%s = %s\n", kv.key, psSingleQuote(kv.val))
		}
		content = []byte(b.String())
	case sh.Dialect == "cmd":
		ext = ".cmd"
		var b strings.Builder
		b.WriteString("@echo off\r\n")
		for _, kv := range pairs {
			clean := strings.NewReplacer("\r", "", "\n", "", `"`, "", "%", "%%").Replace(kv.val)
			fmt.Fprintf(&b, "set \"%s=%s\"\r\n", kv.key, clean)
		}
		content = []byte(b.String())
	case sh.Dialect == "nu":
		ext = ".json"
		m := make(map[string]string, len(pairs))
		for _, kv := range pairs {
			m[kv.key] = kv.val
		}
		var err error
		content, err = json.Marshal(m)
		if err != nil {
			return "", nil, err
		}
	case isFish:
		ext = ".fish"
		var b strings.Builder
		for _, kv := range pairs {
			fmt.Fprintf(&b, "set -gx %s %s\n", kv.key, fishQuote(kv.val))
		}
		content = []byte(b.String())
	default:
		ext = ".sh"
		var b strings.Builder
		for _, kv := range pairs {
			fmt.Fprintf(&b, "export %s=%s\n", kv.key, shellQuote(kv.val))
		}
		content = []byte(b.String())
	}

	f, err := os.CreateTemp(envDir, "kephal-env-*"+ext)
	if err != nil {
		return "", nil, err
	}
	path := f.Name()
	_ = f.Chmod(0o600)
	if _, err := f.Write(content); err != nil {
		_ = f.Close()
		_ = os.Remove(path)
		return "", nil, err
	}
	if err := f.Close(); err != nil {
		_ = os.Remove(path)
		return "", nil, err
	}
	return path, keys, nil
}

func sweepStaleTernEnvFiles(dir string, maxAge time.Duration) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	cutoff := time.Now().Add(-maxAge)
	for _, ent := range entries {
		if ent.IsDir() || !strings.HasPrefix(ent.Name(), "kephal-env-") {
			continue
		}
		info, err := ent.Info()
		if err != nil {
			continue
		}
		if info.ModTime().Before(cutoff) {
			_ = os.Remove(filepath.Join(dir, ent.Name()))
		}
	}
}

// SpawnAgentTab creates a new persistent tab (or session if none exists yet) inside Tern.
func (m *Manager) SpawnAgentTab(ctx context.Context, p SpawnParams) (AgentTab, error) {
	if err := m.EnsureStarted(ctx); err != nil {
		return AgentTab{}, err
	}
	kind := strings.ToLower(strings.TrimSpace(p.AgentKind))
	if kind == "" {
		kind = "shell"
	}
	cwd := strings.TrimSpace(p.Cwd)
	if cwd == "" {
		m.mu.Lock()
		cwd = m.defaultCwd
		m.mu.Unlock()
	}
	if cwd == "" {
		cwd, _ = os.Getwd()
	}
	m.mu.Lock()
	if cwd != "" {
		m.defaultCwd = cwd
	}
	m.mu.Unlock()

	usedCustomCommand := len(p.Command) > 0
	launchCmd := p.Command
	effCfg := m.Config()
	if strings.TrimSpace(p.ShellOverride) != "" {
		effCfg.Shell = p.ShellOverride
		effCfg = domain.NormalizeCLITerminalConfig(effCfg)
	}
	resolvedSh := ResolveShell(effCfg)
	m.mu.Lock()
	hasIsolatedCfg := m.configDir != ""
	m.mu.Unlock()

	launchSpec := p.Launch
	var ephemeralEnvFile string
	spawnOK := false
	defer func() {
		if !spawnOK && ephemeralEnvFile != "" {
			_ = os.Remove(ephemeralEnvFile)
		}
	}()
	if !usedCustomCommand && len(p.ExtraEnv) > 0 {
		if envPath, envKeys, eerr := writeEphemeralTernEnvFile(m.dataDir, resolvedSh, p.ExtraEnv); eerr == nil && envPath != "" {
			ephemeralEnvFile = envPath
			cloned := AgentLaunchSpec{}
			if launchSpec != nil {
				cloned = *launchSpec
			}
			cloned.EnvFile = envPath
			cloned.EnvFileKeys = envKeys
			launchSpec = &cloned
		}
	}

	shellCfgDir := ""
	if !usedCustomCommand {
		if !hasIsolatedCfg && resolvedSh.Path != "" {
			if dir, cerr := m.prepareTernShellConfigDir(resolvedSh); cerr == nil && dir != "" {
				shellCfgDir = dir
				launchCmd = BuildTernLaunchCommandWithSpec(kind, p.TaskFile, p.InitialPrompt, resolvedSh, launchSpec)
			}
		}
		if shellCfgDir == "" {
			launchCmd = BuildAgentCommandWithSpec(kind, p.TaskFile, p.InitialPrompt, effCfg, launchSpec)
		}
	}

	sessName := strings.TrimSpace(p.SessionName)
	if sessName == "" {
		sessName = DefaultKephalSession
	}
	m.mu.Lock()
	if m.managedSessions == nil {
		m.managedSessions = make(map[string]bool)
	}
	m.managedSessions[sessName] = true
	m.mu.Unlock()

	sessionExists := false
	if rawLS, lerr := m.runTern(ctx, "ls", "--json"); lerr == nil {
		var ls ternLSOutput
		if json.Unmarshal(rawLS, &ls) == nil {
			for _, s := range ls.Sessions {
				if s.Name == sessName {
					sessionExists = true
					break
				}
			}
		}
	}

	buildNewArgs := func(cmd []string) []string {
		var a []string
		if sessionExists {
			a = []string{"new", "tab", sessName, "--cwd", cwd, "--keep-open", "--json"}
		} else {
			a = []string{"new", "session", sessName, "--cwd", cwd, "--keep-open", "--json"}
		}
		if len(cmd) > 0 {
			a = append(a, "--")
			a = append(a, cmd...)
		}
		return a
	}

	out, err := m.runTernWithConfigDirAndEnv(ctx, shellCfgDir, p.ExtraEnv, buildNewArgs(launchCmd)...)
	if err != nil && shellCfgDir != "" && strings.Contains(strings.ToLower(err.Error()), "no tern is running") {
		// Safety fallback if a platform's Tern daemon socket resolution depends on default TERN_CONFIG_DIR.
		fallbackCmd := BuildAgentCommandWithSpec(kind, p.TaskFile, p.InitialPrompt, effCfg, launchSpec)
		out, err = m.runTernWithConfigDirAndEnv(ctx, "", p.ExtraEnv, buildNewArgs(fallbackCmd)...)
	}
	if err != nil {
		return AgentTab{}, err
	}
	spawnOK = true
	if ephemeralEnvFile != "" {
		// Belt-and-suspenders sweep in case the Tern pane terminates before running the launcher script.
		envToSweep := ephemeralEnvFile
		time.AfterFunc(2*time.Minute, func() { _ = os.Remove(envToSweep) })
	}
	var created struct {
		Session int64 `json:"session"`
		Tab     int64 `json:"tab"`
		Block   int64 `json:"block"`
	}
	if err := json.Unmarshal(bytes.TrimSpace(out), &created); err != nil {
		return AgentTab{}, fmt.Errorf("parse tern new output: %w", err)
	}
	bid := strconv.FormatInt(created.Block, 10)
	m.mu.Lock()
	m.lastSpawnedBlock = bid
	m.mu.Unlock()

	if label := strings.TrimSpace(p.Name); label != "" {
		_, _ = m.runTern(ctx, "rename", "tab", strconv.FormatInt(created.Tab, 10), label)
	}
	if usedCustomCommand {
		if prompt := strings.TrimSpace(p.InitialPrompt); prompt != "" {
			go func() {
				time.Sleep(350 * time.Millisecond)
				_ = m.SendInput(context.Background(), SendParams{
					BlockID: bid,
					Kind:    "text",
					Value:   prompt + "\n",
				})
			}()
		}
	}

	updated, err := m.Status(ctx)
	if err == nil {
		for _, t := range updated.Tabs {
			if t.BlockID == bid {
				return t, nil
			}
		}
	}
	return AgentTab{
		SessionID: created.Session,
		TabID:     created.Tab,
		BlockID:   bid,
		Title:     p.Name,
		AgentKind: kind,
		Cwd:       cwd,
		Live:      true,
		PortalURL: m.PortalBlockURL(bid),
	}, nil
}

func shellQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

func defaultAgentCommand(kind, taskFile, initialPrompt string) []string {
	return BuildAgentCommand(kind, taskFile, initialPrompt, domain.DefaultCLITerminalConfig())
}

func cwdHint(taskFile string) string {
	if taskFile != "" {
		return "bound to task contract"
	}
	return "interactive session"
}

func isSafeBlockRef(ref string) bool {
	ref = strings.TrimSpace(ref)
	if ref == "" || len(ref) > 96 || strings.HasPrefix(ref, "-") {
		return false
	}
	for _, r := range ref {
		if (r >= '0' && r <= '9') || (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || r == '-' || r == '_' || r == '/' || r == '@' {
			continue
		}
		return false
	}
	return true
}

// CaptureHTML captures the styled HTML screen of a Tern block (`tern capture <block> --html`).
func (m *Manager) CaptureHTML(ctx context.Context, blockID string, scrollback bool) (string, error) {
	if !isSafeBlockRef(blockID) {
		return "", errors.New("invalid block ID")
	}
	args := []string{"capture", blockID, "--html"}
	if scrollback {
		args = append(args, "--scrollback")
	}
	out, err := m.runTern(ctx, args...)
	if err != nil {
		return "", err
	}
	return string(out), nil
}

// CaptureText captures plain text from a Tern block (`tern capture <block>`).
func (m *Manager) CaptureText(ctx context.Context, blockID string) (string, error) {
	if !isSafeBlockRef(blockID) {
		return "", errors.New("invalid block ID")
	}
	out, err := m.runTern(ctx, "capture", blockID)
	if err != nil {
		return "", err
	}
	return string(out), nil
}

// FocusTab instructs Tern to focus the specified block/tab.
func (m *Manager) FocusTab(ctx context.Context, blockID string) error {
	if !isSafeBlockRef(blockID) {
		return errors.New("invalid block ID")
	}
	_, err := m.runTern(ctx, "focus", blockID)
	return err
}

// SendInput sends text, key chords, or bracketed paste to a Tern block.
func (m *Manager) SendInput(ctx context.Context, p SendParams) error {
	if !isSafeBlockRef(p.BlockID) {
		return errors.New("invalid block ID")
	}
	kind := strings.ToLower(strings.TrimSpace(p.Kind))
	switch kind {
	case "text", "paste":
		if p.Value == "" {
			return nil
		}
		_, err := m.runTern(ctx, "send", p.BlockID, kind, p.Value)
		return err
	case "keys":
		chords := strings.Fields(p.Value)
		if len(chords) == 0 {
			return nil
		}
		args := append([]string{"send", p.BlockID, "keys"}, chords...)
		_, err := m.runTern(ctx, args...)
		return err
	default:
		return fmt.Errorf("unsupported send kind %q", p.Kind)
	}
}

// CloseTab closes a Tern block/tab (`tern close <block>`).
func (m *Manager) CloseTab(ctx context.Context, blockID string) error {
	if !isSafeBlockRef(blockID) {
		return errors.New("invalid block ID")
	}
	_, err := m.runTern(ctx, "close", blockID)
	return err
}

// Close stops Kephal's auxiliary HTTP portal and `tern web serve` helper while leaving
// the persistent host `tern daemon` and all running agent tabs untouched.
func (m *Manager) Close() {
	m.mu.Lock()
	if m.closed {
		m.mu.Unlock()
		return
	}
	m.closed = true
	srv := m.portalSrv
	m.portalSrv = nil
	m.portalAddr = ""
	webProcess := m.webProcess
	m.webProcess = nil
	starting := m.starting
	m.mu.Unlock()

	if starting != nil {
		starting.cancel()
	}
	if webProcess != nil {
		webProcess.Stop()
	}
	if srv != nil {
		ctx, cancel := context.WithTimeout(context.Background(), time.Second)
		if err := srv.Shutdown(ctx); err != nil {
			_ = srv.Close()
		}
		cancel()
	}
}
