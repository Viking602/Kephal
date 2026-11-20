package app

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"regexp"
	goruntime "runtime"
	"slices"
	"strings"
	"sync"
	"time"

	"akivli/internal/domain"
	"akivli/internal/platform"
	agent "akivli/internal/runtime"
)

type InstallState string

const (
	InstallIdle      InstallState = "idle"
	InstallRunning   InstallState = "running"
	InstallSucceeded InstallState = "succeeded"
	InstallFailed    InstallState = "failed"
	InstallCancelled InstallState = "cancelled"
)

type InstallParams struct {
	Runtime string `json:"Runtime"`
	Method  string `json:"Method,omitempty"`
}

type InstallOption struct {
	ID          string `json:"id"`
	Label       string `json:"label"`
	Available   bool   `json:"available"`
	Recommended bool   `json:"recommended"`
}

type InstallJob struct {
	Runtime    string       `json:"runtime"`
	Method     string       `json:"method"`
	State      InstallState `json:"state"`
	Message    string       `json:"message,omitempty"`
	Output     string       `json:"output,omitempty"`
	BinaryPath string       `json:"binary_path,omitempty"`
	Version    string       `json:"version,omitempty"`
	StartedAt  time.Time    `json:"started_at,omitempty"`
	FinishedAt time.Time    `json:"finished_at,omitempty"`
}

type InstallStatusResponse struct {
	Jobs    map[string]InstallJob      `json:"jobs"`
	Options map[string][]InstallOption `json:"options"`
}

type installerState struct {
	mu      sync.Mutex
	jobs    map[string]InstallJob
	cancels map[string]context.CancelFunc
	// buildCmd allows tests to substitute a fast local fixture command.
	buildCmd func(ctx context.Context, runtimeID, method string) (*exec.Cmd, string, error)
}

func newInstallerState() installerState {
	return installerState{
		jobs:    make(map[string]InstallJob),
		cancels: make(map[string]context.CancelFunc),
	}
}

func (a *App) cancelInstalls() {
	a.installer.mu.Lock()
	cancels := make([]context.CancelFunc, 0, len(a.installer.cancels))
	for _, fn := range a.installer.cancels {
		cancels = append(cancels, fn)
	}
	a.installer.mu.Unlock()
	for _, fn := range cancels {
		fn()
	}
}

func (a *App) installStatus() InstallStatusResponse {
	a.installer.mu.Lock()
	jobs := make(map[string]InstallJob, len(a.installer.jobs))
	for k, v := range a.installer.jobs {
		jobs[k] = v
	}
	a.installer.mu.Unlock()

	opts := make(map[string][]InstallOption, len(domain.KnownRuntimes))
	for _, rt := range domain.KnownRuntimes {
		opts[rt] = InstallOptionsFor(rt)
	}
	return InstallStatusResponse{Jobs: jobs, Options: opts}
}

// InstallOptionsFor returns the supported in-app installation methods for a runtime on the current OS.
func InstallOptionsFor(runtimeID string) []InstallOption {
	hasCmd := func(name string) bool {
		_, err := exec.LookPath(name)
		return err == nil
	}
	isWin := goruntime.GOOS == "windows"
	isMac := goruntime.GOOS == "darwin"

	hasOfficial := func() bool {
		if isWin {
			return hasCmd("powershell.exe") || hasCmd("powershell") || hasCmd("pwsh")
		}
		return hasCmd("curl") && (hasCmd("bash") || hasCmd("sh"))
	}()

	switch strings.ToLower(strings.TrimSpace(runtimeID)) {
	case "codex":
		if isWin {
			return []InstallOption{
				{ID: "official", Label: "Official installer", Available: hasOfficial, Recommended: true},
				{ID: "winget", Label: "WinGet", Available: hasCmd("winget")},
				{ID: "npm", Label: "npm", Available: hasCmd("npm")},
			}
		}
		opts := []InstallOption{
			{ID: "official", Label: "Official installer", Available: hasOfficial, Recommended: true},
		}
		if isMac {
			opts = append(opts, InstallOption{ID: "brew", Label: "Homebrew", Available: hasCmd("brew")})
		}
		opts = append(opts, InstallOption{ID: "npm", Label: "npm", Available: hasCmd("npm")})
		return opts

	case "claude":
		if isWin {
			return []InstallOption{
				{ID: "official", Label: "Official installer", Available: hasOfficial, Recommended: true},
				{ID: "winget", Label: "WinGet", Available: hasCmd("winget")},
				{ID: "npm", Label: "npm", Available: hasCmd("npm")},
			}
		}
		opts := []InstallOption{
			{ID: "official", Label: "Official installer", Available: hasOfficial, Recommended: true},
		}
		if isMac {
			opts = append(opts, InstallOption{ID: "brew", Label: "Homebrew", Available: hasCmd("brew")})
		}
		opts = append(opts, InstallOption{ID: "npm", Label: "npm", Available: hasCmd("npm")})
		return opts

	case "agy":
		return []InstallOption{
			{ID: "official", Label: "Official installer", Available: hasOfficial, Recommended: true},
		}
	default:
		return nil
	}
}

func defaultInstallCommand(ctx context.Context, runtimeID, method string) (*exec.Cmd, string, error) {
	isWin := goruntime.GOOS == "windows"
	psExe := func() string {
		if p, err := exec.LookPath("powershell.exe"); err == nil {
			return p
		}
		if p, err := exec.LookPath("pwsh"); err == nil {
			return p
		}
		return "powershell"
	}

	if method == "" {
		opts := InstallOptionsFor(runtimeID)
		for _, o := range opts {
			if o.Recommended && o.Available {
				method = o.ID
				break
			}
		}
		if method == "" {
			for _, o := range opts {
				if o.Available {
					method = o.ID
					break
				}
			}
		}
		if method == "" {
			method = "official"
		}
	}

	switch runtimeID {
	case "codex":
		switch method {
		case "official":
			if isWin {
				return exec.CommandContext(ctx, psExe(), "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command",
					"$ProgressPreference='SilentlyContinue'; irm https://chatgpt.com/codex/install.ps1 | iex"), method, nil
			}
			return exec.CommandContext(ctx, "sh", "-c", "curl -fsSL https://chatgpt.com/codex/install.sh | sh"), method, nil
		case "winget":
			if !isWin {
				return nil, method, fmt.Errorf("%w: winget is only available on Windows", domain.ErrInvalid)
			}
			return exec.CommandContext(ctx, "winget", "install", "--id", "OpenAI.Codex", "--exact",
				"--accept-package-agreements", "--accept-source-agreements", "--disable-interactivity"), method, nil
		case "brew":
			return exec.CommandContext(ctx, "brew", "install", "--cask", "codex"), method, nil
		case "npm":
			return exec.CommandContext(ctx, "npm", "install", "-g", "@openai/codex"), method, nil
		}

	case "claude":
		switch method {
		case "official":
			if isWin {
				return exec.CommandContext(ctx, psExe(), "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command",
					"$ProgressPreference='SilentlyContinue'; irm https://claude.ai/install.ps1 | iex"), method, nil
			}
			return exec.CommandContext(ctx, "bash", "-c", "curl -fsSL https://claude.ai/install.sh | bash"), method, nil
		case "winget":
			if !isWin {
				return nil, method, fmt.Errorf("%w: winget is only available on Windows", domain.ErrInvalid)
			}
			return exec.CommandContext(ctx, "winget", "install", "--id", "Anthropic.ClaudeCode", "--exact",
				"--accept-package-agreements", "--accept-source-agreements", "--disable-interactivity"), method, nil
		case "brew":
			return exec.CommandContext(ctx, "brew", "install", "--cask", "claude-code"), method, nil
		case "npm":
			return exec.CommandContext(ctx, "npm", "install", "-g", "@anthropic-ai/claude-code"), method, nil
		}

	case "agy":
		switch method {
		case "official":
			if isWin {
				return exec.CommandContext(ctx, psExe(), "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command",
					"$ProgressPreference='SilentlyContinue'; irm https://antigravity.google/cli/install.ps1 | iex"), method, nil
			}
			return exec.CommandContext(ctx, "bash", "-c", "curl -fsSL https://antigravity.google/cli/install.sh | bash"), method, nil
		}
	}

	return nil, method, fmt.Errorf("%w: unsupported install method %q for %s", domain.ErrInvalid, method, runtimeID)
}

func (a *App) startInstall(parent context.Context, p InstallParams) (InstallJob, error) {
	rt := strings.ToLower(strings.TrimSpace(p.Runtime))
	if !slices.Contains(domain.KnownRuntimes, rt) {
		return InstallJob{}, fmt.Errorf("%w: unknown runtime %q", domain.ErrInvalid, p.Runtime)
	}
	method := strings.ToLower(strings.TrimSpace(p.Method))

	a.installer.mu.Lock()
	if cur, ok := a.installer.jobs[rt]; ok && cur.State == InstallRunning {
		a.installer.mu.Unlock()
		return cur, fmt.Errorf("%w: %s is already installing", domain.ErrConflict, rt)
	}
	build := a.installer.buildCmd
	if build == nil {
		build = defaultInstallCommand
	}
	jobCtx, cancel := context.WithTimeout(parent, 10*time.Minute)
	cmd, resolvedMethod, err := build(jobCtx, rt, method)
	if err != nil {
		cancel()
		a.installer.mu.Unlock()
		return InstallJob{}, err
	}
	job := InstallJob{
		Runtime:   rt,
		Method:    resolvedMethod,
		State:     InstallRunning,
		Message:   "Installing…",
		StartedAt: time.Now().UTC(),
	}
	a.installer.jobs[rt] = job
	a.installer.cancels[rt] = cancel
	a.installer.mu.Unlock()

	cfg := a.settings.ConfigFor(rt)
	a.workers.Go(func() {
		a.runInstall(jobCtx, cancel, rt, resolvedMethod, cmd, cfg)
	})
	return job, nil
}

func (a *App) cancelInstall(p InstallParams) (InstallJob, error) {
	rt := strings.ToLower(strings.TrimSpace(p.Runtime))
	if !slices.Contains(domain.KnownRuntimes, rt) {
		return InstallJob{}, fmt.Errorf("%w: unknown runtime %q", domain.ErrInvalid, p.Runtime)
	}
	a.installer.mu.Lock()
	cancel := a.installer.cancels[rt]
	job := a.installer.jobs[rt]
	a.installer.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	return job, nil
}

const maxInstallLogBytes = 16 << 10

var ansiEscapePattern = regexp.MustCompile(`\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)`)

func sanitizeInstallChunk(raw string) string {
	clean := ansiEscapePattern.ReplaceAllString(raw, "")
	clean = strings.ReplaceAll(clean, "\r\n", "\n")
	clean = strings.ReplaceAll(clean, "\r", "\n")
	return agent.SafeText(clean, len(clean))
}

func appendCappedLog(existing, chunk string) string {
	combined := existing + chunk
	if len(combined) <= maxInstallLogBytes {
		return combined
	}
	trimmed := combined[len(combined)-maxInstallLogBytes:]
	return strings.ToValidUTF8(trimmed, "")
}

func (a *App) runInstall(ctx context.Context, cancel context.CancelFunc, rt, method string, cmd *exec.Cmd, cfg domain.RuntimeConfig) {
	defer cancel()
	defer func() {
		a.installer.mu.Lock()
		delete(a.installer.cancels, rt)
		a.installer.mu.Unlock()
	}()

	// Inherit system env + any runtime custom env (such as HTTP_PROXY / HTTPS_PROXY).
	cmd.Env = agent.BuildEnv(os.Environ(), nil, cfg.Env)
	pr, pw, err := os.Pipe()
	if err != nil {
		a.finishInstall(rt, InstallFailed, err.Error(), "", "")
		return
	}
	cmd.Stdout = pw
	cmd.Stderr = pw

	proc, err := platform.Start(cmd)
	_ = pw.Close()
	if err != nil {
		_ = pr.Close()
		a.finishInstall(rt, InstallFailed, "Failed to launch installer: "+err.Error(), "", "")
		return
	}
	stopWatch := context.AfterFunc(ctx, proc.Stop)
	defer stopWatch()

	buf := make([]byte, 2048)
	for {
		n, rerr := pr.Read(buf)
		if n > 0 {
			chunk := sanitizeInstallChunk(string(buf[:n]))
			if chunk != "" {
				a.installer.mu.Lock()
				j := a.installer.jobs[rt]
				j.Output = appendCappedLog(j.Output, chunk)
				a.installer.jobs[rt] = j
				a.installer.mu.Unlock()
			}
		}
		if rerr != nil {
			if !errors.Is(rerr, io.EOF) && ctx.Err() == nil {
				a.installer.mu.Lock()
				j := a.installer.jobs[rt]
				j.Output = appendCappedLog(j.Output, "\n"+rerr.Error())
				a.installer.jobs[rt] = j
				a.installer.mu.Unlock()
			}
			break
		}
	}
	_ = pr.Close()

	waitErr := proc.Wait()
	if ctx.Err() != nil {
		state := InstallCancelled
		msg := "Installation cancelled."
		if errors.Is(ctx.Err(), context.DeadlineExceeded) {
			state = InstallFailed
			msg = "Installation timed out."
		}
		a.finishInstall(rt, state, msg, "", "")
		return
	}
	if waitErr != nil {
		a.finishInstall(rt, InstallFailed, "Installer exited with error: "+waitErr.Error(), "", "")
		return
	}

	// Automatically probe the runtime immediately after install (using fresh PATH / registry discovery).
	var foundPath, foundVer string
	probeCtx, probeCancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer probeCancel()
	if adapter, ok := a.adapters[rt]; ok {
		var info agent.Info
		if c, ok := adapter.(agent.Configurable); ok {
			info = c.ProbeWith(probeCtx, a.runtimeConfig(rt))
		} else {
			info = adapter.Probe(probeCtx)
		}
		foundPath, foundVer = info.Path, info.Version
	}
	msg := "Installation completed."
	if foundPath != "" {
		msg = "Installed and detected."
	}
	a.finishInstall(rt, InstallSucceeded, msg, foundPath, foundVer)
}

func (a *App) finishInstall(rt string, state InstallState, message, binPath, version string) {
	a.installer.mu.Lock()
	j := a.installer.jobs[rt]
	j.State = state
	j.Message = message
	j.BinaryPath = binPath
	j.Version = version
	j.FinishedAt = time.Now().UTC()
	a.installer.jobs[rt] = j
	a.installer.mu.Unlock()
	if state == InstallSucceeded {
		a.invalidateProbeCache(rt)
	}
}
