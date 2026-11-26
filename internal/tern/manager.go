package tern

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

// AgentTab describes one persistent Tern terminal pane/tab mapped to an agent or shell.
type AgentTab struct {
	SessionID   int64  `json:"session_id"`
	SessionName string `json:"session_name"`
	TabID       int64  `json:"tab_id"`
	TabNumber   int    `json:"tab_number"`
	TabName     string `json:"tab_name"`
	BlockID     string `json:"block_id"`
	Title       string `json:"title"`
	AgentKind   string `json:"agent_kind"` // "claude", "codex", "agy", "shell"
	Cwd         string `json:"cwd"`
	Program     string `json:"program"`
	Command     string `json:"command"`
	Cols        int    `json:"cols"`
	Rows        int    `json:"rows"`
	Live        bool   `json:"live"`
	Shown       bool   `json:"shown"`
	Focused     bool   `json:"focused"`
	Exited      *int   `json:"exited,omitempty"`
	PortalURL   string `json:"portal_url"`
	WebGPUURL   string `json:"webgpu_url"`
}

// DefaultVortexSession is Vortex's dedicated persistent Tern session name so random
// personal host shell panes never clutter Vortex's Agent CLI tab list.
const DefaultVortexSession = "vortex-agents"

// WorkflowMeta summarizes a built-in or human-saved custom DAG workflow definition.
type WorkflowMeta struct {
	ID      string `json:"id"`
	Name    string `json:"name"`
	Builtin bool   `json:"builtin"`
}

// Status reports the live state of the host Tern daemon, web server, portal, and tabs.
type Status struct {
	Available          bool           `json:"available"`
	Version            string         `json:"version"`
	BinaryPath         string         `json:"binary_path"`
	WebServing         bool           `json:"web_serving"`
	WebGPUURL          string         `json:"webgpu_url"`
	PortalURL          string         `json:"portal_url"`
	DAGURL             string         `json:"dag_url"`
	Diagnostic         string         `json:"diagnostic,omitempty"`
	LastSpawnedBlockID string         `json:"last_spawned_block_id,omitempty"`
	Workflows          []WorkflowMeta `json:"workflows,omitempty"`
	Tabs               []AgentTab     `json:"tabs"`
}

// SpawnParams configures a new persistent agent tab inside Tern.
type SpawnParams struct {
	Name          string   `json:"name"`
	AgentKind     string   `json:"agent_kind"`
	Cwd           string   `json:"cwd"`
	InitialPrompt string   `json:"initial_prompt,omitempty"`
	TaskFile      string   `json:"task_file,omitempty"`
	SessionName   string   `json:"session_name,omitempty"`
	Command       []string `json:"command,omitempty"`
}

// SendParams delivers keyboard text, key chords, or bracketed paste to a Tern block.
type SendParams struct {
	BlockID string `json:"block_id"`
	Kind    string `json:"kind"` // "text", "keys", "paste"
	Value   string `json:"value"`
}

// Manager supervises Vortex's connection to the persistent host Tern daemon,
// `tern web serve`, and the local 127.0.0.1 WebView portal.
type Manager struct {
	dataDir string

	mu               sync.Mutex
	configDir        string
	daemonSocket     string
	portalToken      string
	portalAddr       string
	portalSrv        *http.Server
	webCmd           *exec.Cmd
	webGPUURL        string
	webDiag          string
	versionCache     string
	managedSessions  map[string]bool
	lastSpawnedBlock string
	defaultCwd       string
	closed           bool

	dagMu    sync.RWMutex
	dagState json.RawMessage
}

func NewManager(dataDir string) *Manager {
	tok := randomHex(24)
	return &Manager{
		dataDir:     dataDir,
		portalToken: tok,
		managedSessions: map[string]bool{
			DefaultVortexSession: true,
		},
	}
}

func (m *Manager) isManagedSession(name string) bool {
	trimmed := strings.TrimSpace(name)
	if trimmed == "" {
		return false
	}
	lower := strings.ToLower(trimmed)
	if trimmed == DefaultVortexSession || strings.HasPrefix(lower, "vortex-") {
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
}

func randomHex(nBytes int) string {
	b := make([]byte, nBytes)
	if _, err := rand.Read(b); err != nil {
		return fmt.Sprintf("%d", time.Now().UnixNano())
	}
	return hex.EncodeToString(b)
}

func (m *Manager) resolveBinary() (string, error) {
	if override := strings.TrimSpace(os.Getenv("VORTEX_TERN")); override != "" {
		return override, nil
	}
	return exec.LookPath("tern")
}

func (m *Manager) commandEnv() []string {
	m.mu.Lock()
	cfgDir := m.configDir
	sock := m.daemonSocket
	m.mu.Unlock()

	base := os.Environ()
	out := make([]string, 0, len(base)+2)
	for _, kv := range base {
		// Strip pane/window scoping env vars so Vortex always inspects and manages
		// top-level Tern sessions even when Vortex itself was launched inside a Tern pane.
		if strings.HasPrefix(kv, "TERN_PANE=") || strings.HasPrefix(kv, "TERN_WINDOW_KEY=") {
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

func (m *Manager) runTern(ctx context.Context, args ...string) ([]byte, error) {
	bin, err := m.resolveBinary()
	if err != nil {
		return nil, fmt.Errorf("tern CLI not found in PATH: %w", err)
	}
	cmdCtx, cancel := context.WithTimeout(ctx, 6*time.Second)
	defer cancel()
	cmd := exec.CommandContext(cmdCtx, bin, args...)
	cmd.Env = m.commandEnv()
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

// EnsureStarted starts the local HTTP portal, ensures `tern daemon --login` is running,
// and starts `tern web serve` on 127.0.0.1 if not already active.
func (m *Manager) EnsureStarted(ctx context.Context) error {
	m.mu.Lock()
	if m.closed {
		m.mu.Unlock()
		return errors.New("tern manager is closed")
	}
	if err := m.ensurePortalLocked(); err != nil {
		m.mu.Unlock()
		return err
	}
	m.mu.Unlock()

	bin, err := m.resolveBinary()
	if err != nil {
		return nil // Portal still runs for DAG view even if tern isn't installed
	}

	// Ensure persistent background session daemon is running.
	// IMPORTANT: Keep Stdin/Stdout/Stderr nil (/dev/null) so the backgrounded daemon
	// never holds open pipes belonging to Go's os/exec or `go test`.
	daemonCmd := exec.Command(bin, "daemon", "--login")
	daemonCmd.Env = m.commandEnv()
	_ = daemonCmd.Run()

	m.mu.Lock()
	if m.versionCache == "" {
		m.mu.Unlock()
		if out, verr := m.runTern(ctx, "--version"); verr == nil {
			m.mu.Lock()
			m.versionCache = strings.TrimSpace(string(out))
			m.mu.Unlock()
		}
	} else {
		m.mu.Unlock()
	}

	m.mu.Lock()
	needWeb := m.webCmd == nil || (m.webCmd.ProcessState != nil && m.webCmd.ProcessState.Exited())
	m.mu.Unlock()
	if needWeb {
		m.startWebServe(bin)
	}
	return nil
}

func (m *Manager) startWebServe(bin string) {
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
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return
	}
	errFile := filepath.Join(ternDir, "web-serve.err")
	ef, _ := os.OpenFile(errFile, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if ef != nil {
		cmd.Stderr = ef
	}
	if err := cmd.Start(); err != nil {
		if ef != nil {
			_ = ef.Close()
		}
		m.mu.Lock()
		m.webDiag = err.Error()
		m.mu.Unlock()
		return
	}
	if ef != nil {
		_ = ef.Close()
	}

	lineCh := make(chan string, 1)
	go func() {
		sc := bufio.NewScanner(stdout)
		if sc.Scan() {
			lineCh <- strings.TrimSpace(sc.Text())
		}
		_ = stdout.Close()
		close(lineCh)
	}()

	readErrDiag := func() string {
		b, _ := os.ReadFile(errFile)
		return strings.TrimSpace(string(b))
	}

	select {
	case line := <-lineCh:
		var started struct {
			Listening string `json:"listening"`
			URL       string `json:"url"`
		}
		if line != "" && json.Unmarshal([]byte(line), &started) == nil && started.URL != "" {
			u := rewriteLocalhostURL(started.URL)
			m.mu.Lock()
			if m.closed {
				m.mu.Unlock()
				_ = cmd.Process.Kill()
				return
			}
			m.webCmd = cmd
			m.webGPUURL = u
			m.webDiag = ""
			m.mu.Unlock()
			go func() {
				_ = cmd.Wait()
				m.mu.Lock()
				if m.webCmd == cmd {
					m.webCmd = nil
					m.webGPUURL = ""
				}
				m.mu.Unlock()
			}()
			return
		}
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
		m.mu.Lock()
		m.webDiag = readErrDiag()
		m.mu.Unlock()
	case <-time.After(1500 * time.Millisecond):
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
		m.mu.Lock()
		m.webDiag = readErrDiag()
		m.mu.Unlock()
	}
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
	default:
		return "shell"
	}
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
	workflows := m.ListWorkflows()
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
			Diagnostic: "未在 PATH 中检测到 tern 可执行文件（可通过 VORTEX_TERN 指定路径）。",
		}, nil
	}

	raw, err := m.runTern(ctx, "ls", "--json")
	if err != nil {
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
					if sess.Name != "" && sess.Name != "Default" && sess.Name != DefaultVortexSession {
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
	if !usedCustomCommand {
		launchCmd = defaultAgentCommand(kind, p.TaskFile, p.InitialPrompt)
	}

	sessName := strings.TrimSpace(p.SessionName)
	if sessName == "" {
		sessName = DefaultVortexSession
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

	var args []string
	if sessionExists {
		args = []string{"new", "tab", sessName, "--cwd", cwd, "--keep-open", "--json"}
	} else {
		args = []string{"new", "session", sessName, "--cwd", cwd, "--keep-open", "--json"}
	}
	if len(launchCmd) > 0 {
		args = append(args, "--")
		args = append(args, launchCmd...)
	}

	out, err := m.runTern(ctx, args...)
	if err != nil {
		return AgentTab{}, err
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
	effPrompt := strings.TrimSpace(initialPrompt)
	if effPrompt == "" && strings.TrimSpace(taskFile) != "" {
		effPrompt = fmt.Sprintf("请先阅读任务契约文件 %s ，确认目标、沙盒边界与验收标准后立即开始执行。", taskFile)
	}

	var binName, execExpr string
	switch kind {
	case "claude":
		binName = "claude"
		if effPrompt != "" {
			execExpr = "exec claude " + shellQuote(effPrompt)
		} else {
			execExpr = "exec claude"
		}
	case "codex":
		binName = "codex"
		if effPrompt != "" {
			execExpr = "exec codex " + shellQuote(effPrompt)
		} else {
			execExpr = "exec codex"
		}
	case "agy":
		binName = "agy"
		if effPrompt != "" {
			execExpr = "exec agy -i " + shellQuote(effPrompt)
		} else {
			execExpr = "exec agy"
		}
	default:
		if effPrompt == "" && strings.TrimSpace(taskFile) == "" {
			return nil // Tern launches user's default login shell
		}
		shell := strings.TrimSpace(os.Getenv("SHELL"))
		if shell == "" {
			shell = "sh"
		}
		var sb strings.Builder
		fmt.Fprintf(&sb, "printf '\\033[1;36m[Vortex · Shell]\\033[0m\\n'; ")
		if effPrompt != "" {
			fmt.Fprintf(&sb, "%s; ", effPrompt)
		}
		fmt.Fprintf(&sb, "exec %s -l", shellQuote(shell))
		return []string{shell, "-lc", sb.String()}
	}

	shell := strings.TrimSpace(os.Getenv("SHELL"))
	if shell == "" {
		shell = "sh"
	}
	var script strings.Builder
	fmt.Fprintf(&script, "printf '\\033[1;36m[Vortex · %s CLI]\\033[0m  cwd: %s\\n'; ", strings.ToUpper(kind), cwdHint(taskFile))
	if taskFile != "" {
		fmt.Fprintf(&script, "if [ -f %s ]; then printf '\\033[0;33mContract: %s\\033[0m\\n'; fi; ", shellQuote(taskFile), taskFile)
	}
	fmt.Fprintf(&script, "if command -v %s >/dev/null 2>&1; then %s; else printf '\\033[1;33m%s 未在 PATH 中找到，已降级进入本地 Shell。\\033[0m\\n'; exec %s -l; fi", binName, execExpr, binName, shellQuote(shell))
	return []string{shell, "-lc", script.String()}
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

// Close stops Vortex's auxiliary HTTP portal and `tern web serve` helper while leaving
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
	webCmd := m.webCmd
	m.webCmd = nil
	m.mu.Unlock()

	if srv != nil {
		ctx, cancel := context.WithTimeout(context.Background(), time.Second)
		_ = srv.Shutdown(ctx)
		cancel()
	}
	if webCmd != nil && webCmd.Process != nil {
		_ = webCmd.Process.Kill()
	}
}
