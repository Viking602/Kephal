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
	"strings"
	"sync"
	"time"

	"kephal/internal/domain"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
)

type InstallState string

const (
	InstallIdle      InstallState = "idle"
	InstallRunning   InstallState = "running"
	InstallSucceeded InstallState = "succeeded"
	InstallFailed    InstallState = "failed"
	InstallCancelled InstallState = "cancelled"
)

const dimInstallPackage = "dimcode-alpha@alpha"

type InstallParams struct {
	Runtime string `json:"Runtime"`
	Method  string `json:"Method,omitempty"`
	Update  bool   `json:"Update,omitempty"`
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
	Action     string       `json:"action,omitempty"` // "install" or "update"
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

	rts := domain.RegisteredRuntimes()
	opts := make(map[string][]InstallOption, len(rts))
	for _, desc := range rts {
		opts[desc.ID] = InstallOptionsFor(desc.ID)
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

	case "pi":
		return []InstallOption{
			{ID: "official", Label: "Official installer", Available: hasOfficial, Recommended: true},
			{ID: "npm", Label: "npm", Available: hasCmd("npm")},
		}
	case "dim":
		return []InstallOption{
			{ID: "npm", Label: "npm (" + dimInstallPackage + ")", Available: hasCmd("npm"), Recommended: true},
		}
	default:
		return nil
	}
}

func defaultInstallCommand(ctx context.Context, runtimeID, method string) (*exec.Cmd, string, error) {
	return resolveInstallCommand(ctx, runtimeID, method, false, domain.RuntimeConfig{})
}

func resolveInstallCommand(ctx context.Context, runtimeID, method string, isUpdate bool, cfg domain.RuntimeConfig) (*exec.Cmd, string, error) {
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
	// Older Kephal clients sent "official" for DimAgent even though it ships through npm.
	if runtimeID == "dim" && method == "official" {
		method = "npm"
	}

	// For already-installed CLIs using the default ("official") method, invoke the
	// CLI's own built-in `update` subcommand directly. Official bootstrap scripts
	// (notably AGY's install.ps1/install.sh) explicitly no-op with exit code 0 when
	// the binary already exists on disk!
	if method == "official" {
		exeName := strings.TrimSpace(cfg.Executable)
		if exeName == "" {
			exeName = runtimeID
		}
		if resolved, err := platform.ResolveExecutable(exeName); err == nil && resolved.Path != "" {
			if isUpdate || runtimeID == "agy" || runtimeID == "pi" {
				args := make([]string, 0, len(resolved.PrefixArgs)+1)
				args = append(args, resolved.PrefixArgs...)
				args = append(args, "update")
				return exec.CommandContext(ctx, resolved.Path, args...), method, nil
			}
		}
	}

	switch runtimeID {
	case "codex":
		switch method {
		case "official":
			if isWin {
				return exec.CommandContext(ctx, psExe(), "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command",
					"$ProgressPreference='SilentlyContinue'; $env:CODEX_NON_INTERACTIVE='1'; irm https://chatgpt.com/codex/install.ps1 | iex"), method, nil
			}
			return exec.CommandContext(ctx, "sh", "-c", "CODEX_NON_INTERACTIVE=1 curl -fsSL https://chatgpt.com/codex/install.sh | sh"), method, nil
		case "winget":
			if !isWin {
				return nil, method, fmt.Errorf("%w: winget is only available on Windows", domain.ErrInvalid)
			}
			subcmd := "install"
			if isUpdate {
				subcmd = "upgrade"
			}
			return exec.CommandContext(ctx, "winget", subcmd, "--id", "OpenAI.Codex", "--exact",
				"--accept-package-agreements", "--accept-source-agreements", "--disable-interactivity"), method, nil
		case "brew":
			subcmd := "install"
			if isUpdate {
				subcmd = "upgrade"
			}
			return exec.CommandContext(ctx, "brew", subcmd, "--cask", "codex"), method, nil
		case "npm":
			return exec.CommandContext(ctx, "npm", "install", "-g", "@openai/codex@latest"), method, nil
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
			subcmd := "install"
			if isUpdate {
				subcmd = "upgrade"
			}
			return exec.CommandContext(ctx, "winget", subcmd, "--id", "Anthropic.ClaudeCode", "--exact",
				"--accept-package-agreements", "--accept-source-agreements", "--disable-interactivity"), method, nil
		case "brew":
			subcmd := "install"
			if isUpdate {
				subcmd = "upgrade"
			}
			return exec.CommandContext(ctx, "brew", subcmd, "--cask", "claude-code"), method, nil
		case "npm":
			return exec.CommandContext(ctx, "npm", "install", "-g", "@anthropic-ai/claude-code@latest"), method, nil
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

	case "pi":
		switch method {
		case "official":
			if isWin {
				return exec.CommandContext(ctx, psExe(), "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command",
					"$ProgressPreference='SilentlyContinue'; irm https://pi.dev/install.ps1 | iex"), method, nil
			}
			return exec.CommandContext(ctx, "sh", "-c", "curl -fsSL https://pi.dev/install.sh | sh"), method, nil
		case "npm":
			return exec.CommandContext(ctx, "npm", "install", "-g", "--ignore-scripts", "@earendil-works/pi-coding-agent@latest"), method, nil
		}
	case "dim":
		switch method {
		case "npm":
			cmd := exec.CommandContext(ctx, "npm", "install", "-g", "--ignore-scripts", "--include=optional", dimInstallPackage)
			if cmd.Err != nil {
				return nil, method, fmt.Errorf("DimAgent installation requires npm from a supported Node.js installation: %w", cmd.Err)
			}
			return cmd, method, nil
		}
	}

	return nil, method, fmt.Errorf("%w: unsupported install method %q for %s", domain.ErrInvalid, method, runtimeID)
}

func (a *App) startInstall(parent context.Context, p InstallParams) (InstallJob, error) {
	rt := strings.ToLower(strings.TrimSpace(p.Runtime))
	if !domain.IsKnownRuntime(rt) {
		return InstallJob{}, fmt.Errorf("%w: unknown runtime %q", domain.ErrInvalid, p.Runtime)
	}
	method := strings.ToLower(strings.TrimSpace(p.Method))
	cfg := a.runtimeConfig(rt)

	// Capture previously known version (and auto-detect update mode if already installed).
	var prevVer string
	isUpdate := p.Update
	a.probeMu.Lock()
	if cached, ok := a.probeCache[rt]; ok && cached.info.Available {
		prevVer = cached.info.Version
		if cached.info.UpdateAvailable {
			isUpdate = true
		}
	}
	a.probeMu.Unlock()

	a.installer.mu.Lock()
	if cur, ok := a.installer.jobs[rt]; ok && cur.State == InstallRunning {
		a.installer.mu.Unlock()
		return cur, fmt.Errorf("%w: %s is already installing", domain.ErrConflict, rt)
	}
	build := a.installer.buildCmd
	a.installer.mu.Unlock()
	baseCtx := a.appCtx
	if baseCtx == nil {
		if parent != nil {
			baseCtx = context.WithoutCancel(parent)
		} else {
			baseCtx = context.Background()
		}
	}
	jobCtx, cancel := context.WithTimeout(baseCtx, 10*time.Minute)
	var (
		cmd            *exec.Cmd
		resolvedMethod string
		err            error
	)
	if build != nil {
		cmd, resolvedMethod, err = build(jobCtx, rt, method)
	} else {
		cmd, resolvedMethod, err = resolveInstallCommand(jobCtx, rt, method, isUpdate, cfg)
	}
	if err != nil {
		cancel()
		return InstallJob{}, err
	}
	actionName := "install"
	msg := "Installing…"
	if isUpdate {
		actionName = "update"
		msg = "Updating…"
	}
	job := InstallJob{
		Runtime:   rt,
		Method:    resolvedMethod,
		Action:    actionName,
		State:     InstallRunning,
		Message:   msg,
		StartedAt: time.Now().UTC(),
	}
	a.installer.mu.Lock()
	if cur, ok := a.installer.jobs[rt]; ok && cur.State == InstallRunning {
		a.installer.mu.Unlock()
		cancel()
		return cur, fmt.Errorf("%w: %s is already installing", domain.ErrConflict, rt)
	}
	a.installer.jobs[rt] = job
	a.installer.cancels[rt] = cancel
	a.installer.mu.Unlock()

	if !a.startBackgroundWork(func() {
		a.runInstall(jobCtx, cancel, rt, resolvedMethod, isUpdate, prevVer, cmd, cfg)
	}) {
		cancel()
		a.finishInstall(rt, InstallCancelled, "Installation cancelled during shutdown.", "", "")
		return InstallJob{}, domain.ErrConflict
	}
	return job, nil
}

func (a *App) cancelInstall(p InstallParams) (InstallJob, error) {
	rt := strings.ToLower(strings.TrimSpace(p.Runtime))
	if !domain.IsKnownRuntime(rt) {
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

func (a *App) runInstall(ctx context.Context, cancel context.CancelFunc, rt, method string, isUpdate bool, prevVer string, cmd *exec.Cmd, cfg domain.RuntimeConfig) {
	defer cancel()

	// Inherit system env + any runtime custom env (such as HTTP_PROXY / HTTPS_PROXY),
	// stripping auto-updater disable flags so explicit user-triggered updates always execute.
	cmd.Env = agent.BuildEnv(os.Environ(), []string{"AGY_CLI_DISABLE_AUTO_UPDATE", "DISABLE_AUTOUPDATER", "PI_OFFLINE", "PI_SKIP_VERSION_CHECK"}, cfg.Env)
	pr, pw, err := platform.OpenChildOutputPipe()
	if err != nil {
		a.finishInstall(rt, InstallFailed, err.Error(), "", "")
		return
	}
	cmd.Stdout = pw
	cmd.Stderr = pw
	platform.Hide(cmd)

	proc, err := platform.Start(cmd)
	_ = pw.Close()
	if err != nil {
		_ = pr.Close()
		a.finishInstall(rt, InstallFailed, "Failed to launch installer: "+err.Error(), "", "")
		return
	}
	stopWatch := context.AfterFunc(ctx, proc.Stop)
	defer stopWatch()

	readDone := make(chan struct{})
	go func() {
		defer close(readDone)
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
				if !errors.Is(rerr, io.EOF) && !errors.Is(rerr, os.ErrClosed) && ctx.Err() == nil {
					a.installer.mu.Lock()
					j := a.installer.jobs[rt]
					j.Output = appendCappedLog(j.Output, "\n"+rerr.Error())
					a.installer.jobs[rt] = j
					a.installer.mu.Unlock()
				}
				return
			}
		}
	}()

	waitErr := proc.Wait()
	select {
	case <-readDone:
		_ = pr.Close()
	case <-time.After(500 * time.Millisecond):
		_ = pr.Close()
		<-readDone
	}
	if ctx.Err() != nil {
		state := InstallCancelled
		msg := "Installation cancelled."
		if isUpdate {
			msg = "Update cancelled."
		}
		if errors.Is(ctx.Err(), context.DeadlineExceeded) {
			state = InstallFailed
			msg = "Installation timed out."
			if isUpdate {
				msg = "Update timed out."
			}
		}
		a.finishInstall(rt, state, msg, "", "")
		return
	}
	if waitErr != nil {
		prefix := "Installer exited with error: "
		if isUpdate {
			prefix = "Updater exited with error: "
		}
		a.finishInstall(rt, InstallFailed, prefix+waitErr.Error(), "", "")
		return
	}

	// Invalidate cached version & probe results before re-probing so the UI immediately
	// sees the newly installed/updated CLI version instead of stale cached metadata.
	agent.InvalidateVersionCache(rt)
	a.invalidateProbeCache(rt)

	var (
		foundPath string
		foundVer  string
		freshInfo agent.Info
	)
	probeCtx, probeCancel := context.WithTimeout(ctx, 20*time.Second)
	defer probeCancel()
	if adapter, ok := a.adapters[rt]; ok {
		freshInfo = a.probeOne(probeCtx, rt, adapter, a.runtimeConfig(rt), true)
		foundPath, foundVer = freshInfo.Path, freshInfo.Version
	}

	// Guard against no-op updaters that exit 0 without actually upgrading the binary.
	if isUpdate && freshInfo.Available && freshInfo.UpdateAvailable && freshInfo.LatestVersion != "" &&
		prevVer != "" && !agent.IsNewerVersion(prevVer, foundVer) {
		msg := fmt.Sprintf("Updater finished without changing version (still %s; latest is v%s). Check the output log below.", foundVer, freshInfo.LatestVersion)
		a.finishInstall(rt, InstallFailed, msg, foundPath, foundVer)
		return
	}

	msg := "Installation completed."
	if isUpdate {
		msg = "Update completed."
	} else if foundPath != "" {
		msg = "Installed and detected."
	}
	a.finishInstall(rt, InstallSucceeded, msg, foundPath, foundVer)
}

func (a *App) finishInstall(rt string, state InstallState, message, binPath, version string) {
	a.installer.mu.Lock()
	delete(a.installer.cancels, rt)
	j := a.installer.jobs[rt]
	j.State = state
	j.Message = message
	j.BinaryPath = binPath
	j.Version = version
	j.FinishedAt = time.Now().UTC()
	a.installer.jobs[rt] = j
	a.installer.mu.Unlock()
}
