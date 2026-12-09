package app

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"regexp"
	"strings"
	"sync"
	"time"

	"kephal/internal/domain"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
	"kephal/internal/runtime/agy"
	"kephal/internal/runtime/dim"
)

type AuthJobState string

const (
	AuthIdle      AuthJobState = "idle"
	AuthRunning   AuthJobState = "running"
	AuthSucceeded AuthJobState = "succeeded"
	AuthFailed    AuthJobState = "failed"
	AuthCancelled AuthJobState = "cancelled"
)

type AuthLoginParams struct {
	Runtime    string `json:"Runtime"`
	ProviderID string `json:"ProviderID,omitempty"`
}

type AuthInputParams struct {
	Runtime string `json:"Runtime"`
	Text    string `json:"Text"`
}

type AuthJob struct {
	Runtime    string             `json:"runtime"`
	Action     string             `json:"action,omitempty"` // "login" or "logout"
	State      AuthJobState       `json:"state"`
	Message    string             `json:"message,omitempty"`
	Output     string             `json:"output,omitempty"`
	AuthURL    string             `json:"auth_url,omitempty"`
	UserCode   string             `json:"user_code,omitempty"`
	Account    *agent.AccountInfo `json:"account,omitempty"`
	StartedAt  time.Time          `json:"started_at,omitempty"`
	FinishedAt time.Time          `json:"finished_at,omitempty"`
}

type AuthStatusResponse struct {
	Jobs map[string]AuthJob `json:"jobs"`
}

type runtimeAuthState struct {
	mu      sync.Mutex
	jobs    map[string]AuthJob
	cancels map[string]context.CancelFunc
	stdins  map[string]io.WriteCloser
	// buildCmd allows unit tests to substitute deterministic fixture commands.
	buildCmd func(ctx context.Context, runtimeID, action, providerID string, cfg domain.RuntimeConfig) (*exec.Cmd, error)
}

func newRuntimeAuthState() runtimeAuthState {
	return runtimeAuthState{
		jobs:    make(map[string]AuthJob),
		cancels: make(map[string]context.CancelFunc),
		stdins:  make(map[string]io.WriteCloser),
	}
}

// RuntimeSupportsNativeOAuth reports whether runtimeID provides a first-party
// native CLI OAuth sign-in flow.
func RuntimeSupportsNativeOAuth(runtimeID string) bool {
	switch strings.ToLower(strings.TrimSpace(runtimeID)) {
	case "codex", "claude", "agy", "dim":
		return true
	default:
		return false
	}
}

// RuntimeSupportsNativeLogout reports whether runtimeID exposes a standalone
// native CLI logout subcommand.
func RuntimeSupportsNativeLogout(runtimeID string) bool {
	switch strings.ToLower(strings.TrimSpace(runtimeID)) {
	case "codex", "claude", "dim":
		return true
	default:
		return false
	}
}

func (a *App) cancelAuthJobs() {
	a.auth.mu.Lock()
	cancels := make([]context.CancelFunc, 0, len(a.auth.cancels))
	for _, fn := range a.auth.cancels {
		cancels = append(cancels, fn)
	}
	stdins := make([]io.WriteCloser, 0, len(a.auth.stdins))
	for _, w := range a.auth.stdins {
		stdins = append(stdins, w)
	}
	a.auth.mu.Unlock()
	for _, w := range stdins {
		_ = w.Close()
	}
	for _, fn := range cancels {
		fn()
	}
}

func (a *App) authStatus() AuthStatusResponse {
	a.auth.mu.Lock()
	jobs := make(map[string]AuthJob, len(a.auth.jobs))
	for k, v := range a.auth.jobs {
		jobs[k] = v
	}
	a.auth.mu.Unlock()
	return AuthStatusResponse{Jobs: jobs}
}

func (a *App) startRuntimeAuth(ctx context.Context, action string, p AuthLoginParams) (AuthJob, error) {
	rt := strings.ToLower(strings.TrimSpace(p.Runtime))
	if !RuntimeSupportsNativeOAuth(rt) {
		return AuthJob{}, fmt.Errorf("%w: runtime %q does not support native OAuth login", domain.ErrInvalid, p.Runtime)
	}
	if action == "logout" && !RuntimeSupportsNativeLogout(rt) {
		return AuthJob{}, fmt.Errorf("%w: runtime %q does not support standalone logout; use sign-in to switch accounts", domain.ErrInvalid, p.Runtime)
	}

	a.auth.mu.Lock()
	if cur, ok := a.auth.jobs[rt]; ok && cur.State == AuthRunning {
		a.auth.mu.Unlock()
		return cur, nil
	}
	builder := a.auth.buildCmd
	a.auth.mu.Unlock()

	cfg := a.runtimeConfig(rt)
	timeout := 5 * time.Minute
	if action == "logout" {
		timeout = 30 * time.Second
	}
	baseCtx := a.appCtx
	if baseCtx == nil {
		baseCtx = context.Background()
	}
	jobCtx, cancel := context.WithTimeout(baseCtx, timeout)

	var (
		cmd *exec.Cmd
		err error
	)
	if builder != nil {
		cmd, err = builder(jobCtx, rt, action, strings.TrimSpace(p.ProviderID), cfg)
	} else {
		cmd, err = a.resolveNativeAuthCommand(jobCtx, rt, action, strings.TrimSpace(p.ProviderID), cfg)
	}
	if err != nil {
		cancel()
		return AuthJob{}, err
	}

	msg := fmt.Sprintf("Waiting for %s OAuth login in browser…", runtimeDisplayNameForAuth(rt))
	if action == "logout" {
		msg = fmt.Sprintf("Signing out of %s…", runtimeDisplayNameForAuth(rt))
	}
	job := AuthJob{
		Runtime:   rt,
		Action:    action,
		State:     AuthRunning,
		Message:   msg,
		StartedAt: time.Now().UTC(),
	}

	a.auth.mu.Lock()
	if cur, ok := a.auth.jobs[rt]; ok && cur.State == AuthRunning {
		a.auth.mu.Unlock()
		cancel()
		return cur, nil
	}
	a.auth.jobs[rt] = job
	a.auth.cancels[rt] = cancel
	a.auth.mu.Unlock()

	if !a.startBackgroundWork(func() {
		a.runRuntimeAuth(jobCtx, cancel, rt, action, cmd, cfg)
	}) {
		cancel()
		a.finishRuntimeAuth(rt, AuthCancelled, "Authentication cancelled during shutdown.", nil)
		return AuthJob{}, domain.ErrConflict
	}
	return job, nil
}

func (a *App) cancelRuntimeAuth(p AuthLoginParams) (AuthJob, error) {
	rt := strings.ToLower(strings.TrimSpace(p.Runtime))
	if !RuntimeSupportsNativeOAuth(rt) {
		return AuthJob{}, fmt.Errorf("%w: unknown OAuth runtime %q", domain.ErrInvalid, p.Runtime)
	}
	a.auth.mu.Lock()
	cancel := a.auth.cancels[rt]
	stdin := a.auth.stdins[rt]
	job := a.auth.jobs[rt]
	a.auth.mu.Unlock()
	if stdin != nil {
		_ = stdin.Close()
	}
	if cancel != nil {
		cancel()
	}
	return job, nil
}

func (a *App) sendRuntimeAuthInput(ctx context.Context, p AuthInputParams) (AuthJob, error) {
	rt := strings.ToLower(strings.TrimSpace(p.Runtime))
	if !RuntimeSupportsNativeOAuth(rt) {
		return AuthJob{}, fmt.Errorf("%w: unknown OAuth runtime %q", domain.ErrInvalid, p.Runtime)
	}
	ctx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	unlock, err := a.lockEntity(ctx, "auth-input:"+rt)
	if err != nil {
		return AuthJob{}, err
	}
	defer unlock()
	a.auth.mu.Lock()
	stdin := a.auth.stdins[rt]
	job := a.auth.jobs[rt]
	a.auth.mu.Unlock()
	if job.State != AuthRunning || stdin == nil {
		return job, fmt.Errorf("%w: no active login prompt for %s", domain.ErrInvalid, rt)
	}
	deadline, _ := ctx.Deadline()
	if p, ok := stdin.(interface{ SetWriteDeadline(time.Time) error }); ok {
		if err := p.SetWriteDeadline(deadline); err != nil {
			return job, err
		}
		defer p.SetWriteDeadline(time.Time{})
	}
	line := strings.TrimRight(p.Text, "\r\n") + "\n"
	if _, err := io.WriteString(stdin, line); err != nil {
		return job, err
	}
	return job, nil
}

func runtimeDisplayNameForAuth(rt string) string {
	if desc, ok := domain.RuntimeByID(rt); ok && desc.Name != "" {
		return desc.Name
	}
	return rt
}

// resolveNativeAuthCommand builds each Agent's official native OAuth login/logout command
// without reimplementing or bypassing vendor OAuth flows.
func (a *App) resolveNativeAuthCommand(ctx context.Context, rt, action, providerID string, cfg domain.RuntimeConfig) (*exec.Cmd, error) {
	switch rt {
	case "codex":
		exe := strings.TrimSpace(cfg.Executable)
		if exe == "" {
			exe = "codex"
		}
		resolved, err := platform.ResolveExecutable(exe)
		if err != nil {
			return nil, fmt.Errorf("Codex CLI not found: %w", err)
		}
		sub := "login"
		if action == "logout" {
			sub = "logout"
		}
		args := append(append([]string(nil), resolved.PrefixArgs...), sub)
		cmd := exec.CommandContext(ctx, resolved.Path, args...)
		cmd.Env = agent.BuildEnv(os.Environ(), []string{"CODEX_THREAD_ID"}, cfg.Env)
		return cmd, nil

	case "claude":
		exe := strings.TrimSpace(cfg.Executable)
		if exe == "" {
			exe = "claude"
		}
		resolved, err := platform.ResolveExecutable(exe)
		if err != nil {
			return nil, fmt.Errorf("Claude Code CLI not found: %w", err)
		}
		sub := "login"
		if action == "logout" {
			sub = "logout"
		}
		args := append(append([]string(nil), resolved.PrefixArgs...), "auth", sub)
		cmd := exec.CommandContext(ctx, resolved.Path, args...)
		cmd.Env = agent.BuildEnv(os.Environ(), []string{"CLAUDECODE"}, cfg.Env)
		return cmd, nil

	case "agy":
		if action == "logout" {
			return nil, fmt.Errorf("%w: AGY does not support standalone logout", domain.ErrInvalid)
		}
		exe := strings.TrimSpace(cfg.Executable)
		if exe == "" {
			exe = "agy"
		}
		resolved, err := platform.ResolveExecutable(exe)
		if err != nil {
			return nil, fmt.Errorf("AGY CLI not found: %w", err)
		}
		// Official one-shot interactive Google OAuth login provided by AGY ACP.
		args := append(append([]string(nil), resolved.PrefixArgs...), "acp", "--login")
		cmd := exec.CommandContext(ctx, resolved.Path, args...)
		cmd.Env = agent.BuildEnv(os.Environ(), []string{"CLAUDECODE", "CODEX_THREAD_ID"}, cfg.Env)
		return cmd, nil

	case "dim":
		prov := strings.TrimSpace(providerID)
		if prov == "" {
			var dimAd *dim.Adapter
			if ad, ok := a.adapters["dim"].(*dim.Adapter); ok {
				dimAd = ad
			}
			prov = dim.ResolveDefaultOAuthProvider(ctx, dimAd, cfg)
		}
		if action == "logout" {
			return dim.BuildLogoutCommand(ctx, cfg, a.dataDir, prov)
		}
		return dim.BuildLoginCommand(ctx, cfg, a.dataDir, prov)

	default:
		return nil, fmt.Errorf("%w: unsupported OAuth runtime %q", domain.ErrInvalid, rt)
	}
}

var (
	authURLRegex   = regexp.MustCompile(`https?://[^\s"'<>()]+`)
	authCodeRegex  = regexp.MustCompile(`(?i)(?:code|enter)\s*[:：]?\s*([A-Z0-9]{4,5}-[A-Z0-9]{4,5})`)
	authEmailRegex = regexp.MustCompile(`(?i)(?:logged in|signed in|authenticated|welcome)\s+(?:as\s+)?([a-zA-Z0-9._%+\-]+@[a-zA-Z0-9.\-]+\.[a-zA-Z]{2,})`)
)

func extractAuthHints(output string) (authURL, userCode, email string) {
	if matches := authURLRegex.FindAllString(output, -1); len(matches) > 0 {
		var fallbackLoopback string
		for _, raw := range matches {
			u := strings.TrimRight(raw, ".,;:!?)]}\"'")
			low := strings.ToLower(u)
			if strings.Contains(low, "://localhost") || strings.Contains(low, "://127.0.0.1") {
				fallbackLoopback = u
				continue
			}
			if strings.Contains(low, "oauth") || strings.Contains(low, "auth") ||
				strings.Contains(low, "login") || strings.Contains(low, "authorize") ||
				strings.Contains(low, "device") || strings.Contains(low, "accounts.google") ||
				strings.Contains(low, "claude.ai") || strings.Contains(low, "anthropic") ||
				strings.Contains(low, "openai") || strings.Contains(low, "chatgpt") {
				authURL = u
			} else if authURL == "" {
				authURL = u
			}
		}
		if authURL == "" {
			authURL = fallbackLoopback
		}
	}
	if m := authCodeRegex.FindStringSubmatch(output); len(m) >= 2 {
		userCode = strings.ToUpper(strings.TrimSpace(m[1]))
	}
	if m := authEmailRegex.FindStringSubmatch(output); len(m) >= 2 {
		email = strings.TrimSpace(m[1])
	}
	return authURL, userCode, email
}

func (a *App) runRuntimeAuth(ctx context.Context, cancel context.CancelFunc, rt, action string, cmd *exec.Cmd, cfg domain.RuntimeConfig) {
	defer cancel()

	stdinPipe, childIn, err := platform.OpenChildInputPipe()
	if err != nil {
		a.finishRuntimeAuth(rt, AuthFailed, "Failed to open stdin pipe: "+err.Error(), nil)
		return
	}
	defer stdinPipe.Close()
	pr, pw, err := platform.OpenChildOutputPipe()
	if err != nil {
		_ = childIn.Close()
		a.finishRuntimeAuth(rt, AuthFailed, err.Error(), nil)
		return
	}
	cmd.Stdin = childIn
	cmd.Stdout = pw
	cmd.Stderr = pw
	platform.Hide(cmd)

	proc, err := platform.Start(cmd)
	_ = childIn.Close()
	_ = pw.Close()
	if err != nil {
		_ = pr.Close()
		_ = stdinPipe.Close()
		a.finishRuntimeAuth(rt, AuthFailed, "Failed to launch native CLI login: "+err.Error(), nil)
		return
	}

	a.auth.mu.Lock()
	a.auth.stdins[rt] = stdinPipe
	a.auth.mu.Unlock()

	stopWatch := context.AfterFunc(ctx, proc.Stop)
	defer stopWatch()

	var observedEmail string
	readDone := make(chan struct{})
	go func() {
		defer close(readDone)
		buf := make([]byte, 2048)
		for {
			n, rerr := pr.Read(buf)
			if n > 0 {
				chunk := sanitizeInstallChunk(string(buf[:n]))
				if chunk != "" {
					a.auth.mu.Lock()
					j := a.auth.jobs[rt]
					j.Output = appendCappedLog(j.Output, chunk)
					u, code, em := extractAuthHints(j.Output)
					if u != "" {
						j.AuthURL = u
					}
					if code != "" {
						j.UserCode = code
					}
					if em != "" {
						observedEmail = em
					}
					a.auth.jobs[rt] = j
					a.auth.mu.Unlock()
				}
			}
			if rerr != nil {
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

	email := observedEmail

	if ctx.Err() != nil {
		state := AuthCancelled
		msg := "Sign-in cancelled."
		if action == "logout" {
			msg = "Sign-out cancelled."
		}
		if errors.Is(ctx.Err(), context.DeadlineExceeded) {
			state = AuthFailed
			msg = "Sign-in timed out."
		}
		a.finishRuntimeAuth(rt, state, msg, nil)
		return
	}
	if waitErr != nil {
		prefix := "Native sign-in exited with error: "
		if action == "logout" {
			prefix = "Native sign-out exited with error: "
		}
		a.finishRuntimeAuth(rt, AuthFailed, prefix+waitErr.Error(), nil)
		return
	}

	if action == "login" && rt == "agy" && email != "" && a.dataDir != "" {
		agy.SaveDisplayAccountEmail(a.dataDir, email)
	}

	// Refresh live account, quota, and model catalog immediately after login/logout.
	a.invalidateProbeCache(rt)
	if rt == "codex" {
		for _, syncRT := range domain.CodexSyncRuntimeIDs() {
			a.invalidateProbeCache(syncRT)
		}
	}

	var freshAcc *agent.AccountInfo
	probeCtx, probeCancel := context.WithTimeout(ctx, 25*time.Second)
	defer probeCancel()
	if ad, ok := a.adapters[rt]; ok {
		fresh := a.probeOneWithOptions(probeCtx, rt, ad, a.runtimeConfig(rt), true, true, true)
		freshAcc = fresh.Account
	}
	if rt == "codex" {
		for _, syncRT := range domain.CodexSyncRuntimeIDs() {
			if ad, ok := a.adapters[syncRT]; ok {
				_ = a.probeOneWithOptions(probeCtx, syncRT, ad, a.runtimeConfig(syncRT), true, false, false)
			}
		}
	}

	if action == "logout" {
		a.finishRuntimeAuth(rt, AuthSucceeded, "Signed out.", freshAcc)
		return
	}
	if freshAcc != nil && freshAcc.LoggedIn {
		msg := "Signed in."
		if freshAcc.Email != "" {
			msg = fmt.Sprintf("Signed in as %s.", freshAcc.Email)
		}
		a.finishRuntimeAuth(rt, AuthSucceeded, msg, freshAcc)
		return
	}
	a.finishRuntimeAuth(rt, AuthSucceeded, "Sign-in finished. Click Re-detect if account status has not refreshed yet.", freshAcc)
}

func (a *App) finishRuntimeAuth(rt string, state AuthJobState, message string, acc *agent.AccountInfo) {
	a.auth.mu.Lock()
	stdin := a.auth.stdins[rt]
	delete(a.auth.stdins, rt)
	delete(a.auth.cancels, rt)
	j := a.auth.jobs[rt]
	j.State = state
	j.Message = message
	if acc != nil {
		cp := *acc
		j.Account = &cp
	}
	j.FinishedAt = time.Now().UTC()
	a.auth.jobs[rt] = j
	a.auth.mu.Unlock()
	if stdin != nil {
		_ = stdin.Close()
	}
}
