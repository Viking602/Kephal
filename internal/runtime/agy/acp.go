package agy

import (
	"context"
	"errors"
	"fmt"
	"os"
	"sort"
	"strings"
	"sync/atomic"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
	"kephal/internal/runtime/streamjson"
)

// TransportEnv selects how Kephal talks to AGY. The default is the ACP server
// (`agy acp`); "stream-json" restores the legacy print-mode adapter, which cannot show
// reasoning text.
const TransportEnv = "KEPHAL_AGY_TRANSPORT"

const agyRestriction = "Supports supervised, auto-accept edits, auto, and full-access modes."

// Runtime is what the AGY adapter provides to the app.
type Runtime interface {
	agent.Adapter
	agent.Configurable
	agent.SessionManager
}

// Adapter returns the AGY runtime adapter for exe (empty means `agy` on PATH).
func Adapter(exe string) Runtime {
	if strings.EqualFold(strings.TrimSpace(os.Getenv(TransportEnv)), "stream-json") {
		return StreamAdapter(exe)
	}
	return NewACPAdapter(exe)
}

// StreamAdapter is the legacy print-mode adapter (`agy --output-format stream-json`).
// It is also used for probing (version, `agy models`, account and quota status).
func StreamAdapter(exe string) streamjson.Adapter {
	return streamjson.Adapter{
		Codec:       Codec{},
		Command:     "agy",
		Executable:  exe,
		Restriction: agyRestriction,
		Pool:        streamjson.NewPool(),
	}
}

// ACPAdapter drives AGY through its Agent Client Protocol server.
type ACPAdapter struct {
	Executable string
	probe      streamjson.Adapter
	pool       *acpPool
}

// NewACPAdapter returns an ACP adapter with its own warm-process pool.
func NewACPAdapter(exe string) *ACPAdapter {
	probe := StreamAdapter(exe)
	probe.Pool = nil
	return &ACPAdapter{Executable: exe, probe: probe, pool: newACPPool()}
}

func (a *ACPAdapter) EvictThread(threadID string) { a.pool.EvictThread(threadID) }

func (a *ACPAdapter) Close() error {
	a.pool.Close()
	return nil
}

func (a *ACPAdapter) commandName(cfg domain.RuntimeConfig) string {
	if exe := strings.TrimSpace(cfg.Executable); exe != "" {
		return exe
	}
	if exe := strings.TrimSpace(a.Executable); exe != "" {
		return exe
	}
	return "agy"
}

// acpArgs builds the `agy acp` command line. Model, thinking level and mode are not CLI
// flags in ACP mode; they are applied per session with session/set_config_option.
func acpArgs(t domain.Thread, cfg domain.RuntimeConfig) ([]string, error) {
	args := []string{"acp"}
	if t.Role == "title" {
		return append(args, "--include-default-customizations=false"), nil
	}
	if !domain.IsReadOnlyAgentRole(t.Role) && domain.EffectiveMode(t.PermissionMode, cfg.Mode) == domain.ModeFullAccess {
		args = append(args, "--dangerously-skip-permissions")
	}
	extra, err := agent.SplitArgs(cfg.ExtraArgs)
	if err != nil {
		return nil, err
	}
	return append(args, extra...), nil
}

// acpDesired is the session configuration a turn asks for.
type acpDesired struct {
	Model        string
	Effort       domain.EffortLevel
	Mode         string
	Orchestrator bool
}

func desiredACPConfig(t domain.Thread, cfg domain.RuntimeConfig) acpDesired {
	var d acpDesired
	d.Model = strings.TrimSpace(t.Model)
	if d.Model == "" {
		d.Model = strings.TrimSpace(cfg.Model)
	}
	if t.Role == "title" {
		d.Effort = domain.EffortLow
		d.Mode = "default"
		return d
	}
	d.Orchestrator = domain.IsOrchestratorModel(d.Model)
	if !d.Orchestrator {
		d.Effort = domain.EffectiveEffort(t.Effort, cfg.Effort)
	}
	if domain.IsReadOnlyAgentRole(t.Role) {
		d.Mode = "plan"
		return d
	}
	switch domain.EffectiveMode(t.PermissionMode, cfg.Mode) {
	case domain.ModeAuto:
		d.Mode = "auto"
	case domain.ModeAutoAcceptEdits:
		d.Mode = "accept-edits"
	case domain.ModeApprovalRequired:
		d.Mode = "default"
	}
	return d
}

func mergeAGYProfileArgs(base, profileArgs []string) []string {
	if len(profileArgs) == 0 {
		return base
	}
	hasInc := false
	hasGemDir := false
	for _, a := range profileArgs {
		if strings.HasPrefix(a, "--include-default-customizations") {
			hasInc = true
		} else if a == "--gemini-dir" || strings.HasPrefix(a, "--gemini-dir=") {
			hasGemDir = true
		}
	}
	out := make([]string, 0, len(base)+len(profileArgs))
	for i := 0; i < len(base); i++ {
		if hasInc && strings.HasPrefix(base[i], "--include-default-customizations") {
			continue
		}
		if hasGemDir && base[i] == "--gemini-dir" {
			i++
			continue
		}
		if hasGemDir && strings.HasPrefix(base[i], "--gemini-dir=") {
			continue
		}
		out = append(out, base[i])
	}
	return append(out, profileArgs...)
}

func acpEnv(extra []domain.EnvVar) []string {
	env := agent.BuildEnv(os.Environ(), []string{"CLAUDECODE", "CODEX_THREAD_ID"}, extra)
	return agent.WithDefaultEnv(env,
		domain.EnvVar{Key: "AGY_CLI_DISABLE_AUTO_UPDATE", Value: "true"},
		domain.EnvVar{Key: "DISABLE_AUTOUPDATER", Value: "1"},
		domain.EnvVar{Key: "PYTHONUTF8", Value: "1"},
		domain.EnvVar{Key: "PYTHONIOENCODING", Value: "utf-8"},
	)
}

func acpLaunchSig(resolved platform.ResolvedExecutable, cwd string, args, env []string) string {
	sorted := append([]string(nil), env...)
	sort.Strings(sorted)
	b, _ := json.Marshal(struct {
		Path   string   `json:"p"`
		Prefix []string `json:"x"`
		Cwd    string   `json:"c"`
		Args   []string `json:"a"`
		Env    []string `json:"e"`
	}{resolved.Path, resolved.PrefixArgs, cwd, args, sorted})
	return domain.Digest(b)
}

// Preview shows the exact `agy acp` launch plus the session configuration it applies.
func (a *ACPAdapter) Preview(t domain.Thread, cfg domain.RuntimeConfig) agent.LaunchPreview {
	cmd := a.commandName(cfg)
	preview := agent.LaunchPreview{
		Executable: cmd,
		Mode:       domain.EffectiveMode(t.PermissionMode, cfg.Mode),
		EnvKeys:    agent.EnvKeys(cfg.Env),
	}
	args, err := acpArgs(t, cfg)
	if err != nil {
		preview.Error = err.Error()
		preview.CommandLine = agent.FormatCommand(cmd, []string{"acp"})
		return preview
	}
	preview.Args = args
	if resolved, rerr := platform.ResolveExecutable(cmd); rerr == nil {
		preview.ResolvedPath = resolved.DisplayPath
	}
	preview.CommandLine = agent.FormatCommand(cmd, args)
	d := desiredACPConfig(t, cfg)
	params := map[string]any{"protocol": "acp"}
	if d.Model != "" {
		params["model"] = d.Model
	}
	if d.Effort != "" {
		params["thought_level"] = string(d.Effort)
	}
	if d.Mode != "" {
		params["mode"] = d.Mode
	}
	preview.RPCParams = params
	return preview
}

func (a *ACPAdapter) Probe(ctx context.Context) agent.Info {
	return a.ProbeWith(ctx, domain.RuntimeConfig{})
}

// ProbeWith reuses the CLI probes (version, `agy models`, commands, account/quota) and
// reports ACP launch details and capabilities.
func (a *ACPAdapter) ProbeWith(ctx context.Context, cfg domain.RuntimeConfig) agent.Info {
	info := a.probe.ProbeWith(ctx, cfg)
	preview := a.Preview(domain.Thread{Runtime: "agy"}, cfg)
	if info.Path != "" {
		preview.ResolvedPath = info.Path
	}
	info.Launch = &preview
	info.Capabilities = map[string]agent.Capability{
		"approval":  {State: "supported"},
		"bypass":    {State: "supported"},
		"resume":    {State: "supported"},
		"stream":    {State: "supported"},
		"reasoning": {State: "supported"},
		"interrupt": {State: "supported", Reason: "Sends ACP session/cancel and waits for the turn to stop."},
		"steer":     {State: "supported", Reason: "Injects mid-turn guidance via concurrent ACP session/prompt without cancelling the active turn."},
		"queue":     {State: "host_managed"},
	}
	return info
}

// Execute runs one turn over ACP.
func (a *ACPAdapter) Execute(ctx context.Context, spec agent.Spec, sink agent.Sink, controls <-chan agent.Control) agent.Outcome {
	resolved, err := platform.ResolveExecutable(a.commandName(spec.Config))
	if err != nil {
		return agent.Result(domain.Failed, err.Error())
	}
	args, err := acpArgs(spec.Thread, spec.Config)
	if err != nil {
		return agent.Result(domain.Failed, err.Error())
	}
	envOverrides := append([]domain.EnvVar(nil), spec.Config.Env...)
	applyProfile := spec.Profile != nil && (len(spec.Profile.ExtraArgs) > 0 || len(spec.Profile.Env) > 0)
	if applyProfile {
		if len(spec.Profile.ExtraArgs) > 0 {
			args = mergeAGYProfileArgs(args, spec.Profile.ExtraArgs)
		}
		if len(spec.Profile.Env) > 0 {
			envOverrides = append(envOverrides, spec.Profile.Env...)
		}
	}
	if spec.Tools != nil {
		if spec.Tools.Token != "" {
			envOverrides = append(envOverrides, domain.EnvVar{Key: agent.ToolTokenEnv, Value: spec.Tools.Token})
		}
		if spec.Tools.ThreadID != "" {
			envOverrides = append(envOverrides, domain.EnvVar{Key: agent.ThreadIDEnv, Value: spec.Tools.ThreadID})
		}
	}
	env := acpEnv(envOverrides)
	cwd := spec.Thread.Worktree
	usePool := spec.Thread.ID != "" && spec.Thread.Role != "reviewer"
	// When clean-startup profile isolation is active, `--gemini-dir <staged>` already loads
	// config/mcp_config.json with the built-in servers. Only pass
	// ACP session mcpServers when clean-startup is off or profile materialization fell back,
	// so built-in MCPs are never lost and never spawned twice.
	var sessionMCPServers []any
	if (spec.Profile == nil || !spec.Profile.CleanStartup) && spec.Thread.Role != "title" && spec.Thread.Role != "reviewer" {
		sessionMCPServers = buildACPFallbackMCPServers(spec)
	}
	sig := acpLaunchSig(resolved, cwd, args, env)
	if applyProfile && spec.Profile.Hash != "" {
		sig = domain.Digest([]byte(sig + "\x00" + spec.Profile.Hash))
	} else if len(sessionMCPServers) > 0 {
		if b, merr := json.Marshal(sessionMCPServers); merr == nil {
			sig = domain.Digest([]byte(sig + "\x00mcp:" + string(b)))
		}
	}

	for attempt := 0; attempt < 2; attempt++ {
		outcome, retry := a.executeAttempt(ctx, spec, sink, controls, resolved, cwd, args, env, sig, sessionMCPServers, usePool, attempt == 0)
		if !retry {
			return outcome
		}
	}
	return agent.Result(domain.Failed, "AGY ACP server exited without a result.")
}

func (a *ACPAdapter) executeAttempt(
	ctx context.Context, spec agent.Spec, sink agent.Sink, controls <-chan agent.Control,
	resolved platform.ResolvedExecutable, cwd string, args, env []string, sig string, sessionMCPServers []any, usePool, allowReuse bool,
) (agent.Outcome, bool) {
	ctx, stopAttempt := context.WithCancel(ctx)
	defer stopAttempt()
	var (
		conn   *acpConn
		reused bool
		keep   bool
	)
	if usePool && allowReuse {
		if warm := a.pool.acquire(spec.Thread.ID, sig, spec.Thread.ProviderID); warm != nil {
			conn, reused = warm, true
		}
	}
	// Monitor `controls` during connection startup, session open/resume, and option
	// configuration so clicking Stop cancels setup RPCs immediately without dropping
	// non-cancel controls (such as early steers).
	setupCtx, cancelSetup := context.WithCancel(ctx)
	setupDone := make(chan struct{})
	var buffered []agent.Control
	var cancelledPreTurn atomic.Bool
	var ctrlWatchDone chan struct{}
	if controls != nil {
		ctrlWatchDone = make(chan struct{})
		go func() {
			defer close(ctrlWatchDone)
			for {
				select {
				case <-setupDone:
					return
				case <-ctx.Done():
					cancelSetup()
					return
				case ctrl, ok := <-controls:
					if !ok {
						return
					}
					if ctrl.Kind == "cancel" {
						cancelledPreTurn.Store(true)
						cancelSetup()
						return
					}
					buffered = append(buffered, ctrl)
				}
			}
		}()
	}
	stopSetupWatch := func() <-chan agent.Control {
		close(setupDone)
		if ctrlWatchDone != nil {
			<-ctrlWatchDone
		}
		cancelSetup()
		if len(buffered) == 0 {
			return controls
		}
		merged := make(chan agent.Control, len(buffered)+16)
		for _, item := range buffered {
			merged <- item
		}
		go func() {
			defer close(merged)
			for {
				select {
				case <-ctx.Done():
					return
				case ctrl, ok := <-controls:
					if !ok {
						return
					}
					select {
					case merged <- ctrl:
					case <-ctx.Done():
						return
					}
				}
			}
		}()
		return merged
	}

	if conn == nil {
		threadKey := ""
		if usePool {
			threadKey = spec.Thread.ID
		}
		c, err := openACPConn(setupCtx, threadKey, sig, spec.Sandbox, resolved, cwd, args, env)
		if err != nil {
			_ = stopSetupWatch()
			if cancelledPreTurn.Load() {
				return agent.Result(domain.Cancelled, "Cancelled before sending the message."), false
			}
			if ctx.Err() != nil {
				return agent.Result(domain.Interrupted, "Stopped when the application closed."), false
			}
			out := agent.Result(domain.Failed, err.Error())
			out.Retryable = agent.IsTransientRetryableError(out.Detail)
			if !out.Retryable && agent.IsBareVerificationError(out.Detail) {
				out.Detail = agyVerificationRequiredMsg
				out.SilentRetry = true
			}
			return out, false
		}
		conn = c
		if usePool {
			a.pool.register(conn)
		}
	}
	defer func() {
		if usePool {
			a.pool.release(conn, keep)
		} else {
			conn.close()
		}
	}()

	if cancelledPreTurn.Load() {
		_ = stopSetupWatch()
		return agent.Result(domain.Cancelled, "Cancelled before sending the message."), false
	}
	if ctx.Err() != nil {
		_ = stopSetupWatch()
		return agent.Result(domain.Interrupted, "Stopped when the application closed."), false
	}

	if !reused {
		if err := a.openSession(setupCtx, conn, spec.Thread.ProviderID, cwd, sessionMCPServers); err != nil {
			_ = stopSetupWatch()
			if cancelledPreTurn.Load() {
				return agent.Result(domain.Cancelled, "Cancelled before sending the message."), false
			}
			if ctx.Err() != nil {
				return agent.Result(domain.Interrupted, "Stopped when the application closed."), false
			}
			out := agent.Result(domain.Failed, err.Error())
			var notFound sessionNotFoundError
			if errors.As(err, &notFound) {
				out.SessionNotFound = true
			} else if agent.IsTransientRetryableError(out.Detail) {
				out.Retryable = true
			} else if agent.IsBareVerificationError(out.Detail) {
				out.Detail = agyVerificationRequiredMsg
				out.SilentRetry = true
			}
			return out, false
		}
	}

	t := newACPTurn(conn, spec, sink)
	if err := t.configure(setupCtx, desiredACPConfig(spec.Thread, spec.Config)); err != nil {
		_ = stopSetupWatch()
		if cancelledPreTurn.Load() {
			return agent.Result(domain.Cancelled, "Cancelled before sending the message."), false
		}
		var catalogErr modelCatalogUnavailableError
		isCatalogErr := errors.As(err, &catalogErr)
		if (!conn.alive() || isCatalogErr) && reused && allowReuse {
			return agent.Outcome{}, true
		}
		if ctx.Err() != nil {
			return agent.Result(domain.Interrupted, "Stopped when the application closed."), false
		}
		out := agent.Result(domain.Failed, err.Error())
		out.Retryable = isCatalogErr || agent.IsTransientRetryableError(out.Detail)
		if !out.Retryable && agent.IsBareVerificationError(out.Detail) {
			out.Detail = agyVerificationRequiredMsg
			out.SilentRetry = true
		}
		return out, false
	}
	turnControls := stopSetupWatch()
	if cancelledPreTurn.Load() {
		return agent.Result(domain.Cancelled, "Cancelled before sending the message."), false
	}
	outcome, clean := t.run(ctx, turnControls)
	if outcome.State == "" && reused && allowReuse && !t.sawUpdate {
		return agent.Outcome{}, true
	}
	keep = clean && ctx.Err() == nil && conn.alive()
	return outcome, false
}

// sessionNotFoundError marks an openSession failure caused by a missing local session so
// the app layer can transparently recover on a fresh session with conversation handoff.
type sessionNotFoundError struct{ err error }

func (e sessionNotFoundError) Error() string { return e.err.Error() }
func (e sessionNotFoundError) Unwrap() error { return e.err }

// openSession resumes the thread's AGY conversation (falling back to session/load, whose
// history replay is discarded because no turn is attached yet) or starts a new one.
func (a *ACPAdapter) openSession(ctx context.Context, conn *acpConn, sessionID, cwd string, mcpServers []any) error {
	callCtx, cancel := context.WithTimeout(ctx, 90*time.Second)
	defer cancel()
	if mcpServers == nil {
		mcpServers = []any{}
	}
	params := map[string]any{"cwd": cwd, "mcpServers": mcpServers}
	if sessionID != "" {
		params["sessionId"] = sessionID
		raw, err := conn.callRaw(callCtx, "session/resume", params)
		if err != nil {
			if !conn.alive() {
				return err
			}
			var loadErr error
			raw, loadErr = conn.callRaw(callCtx, "session/load", params)
			if loadErr != nil {
				baseErr := fmt.Errorf("AGY could not resume conversation %s: %v (load: %v)", sessionID, err, loadErr)
				if isSessionNotFound(err) || isSessionNotFound(loadErr) {
					return sessionNotFoundError{err: baseErr}
				}
				return baseErr
			}
		}
		conn.applySessionResult(raw)
		conn.sessionID = sessionID
		return nil
	}
	raw, err := conn.callRaw(callCtx, "session/new", params)
	if err != nil {
		return fmt.Errorf("AGY could not start a session: %w", err)
	}
	var r struct {
		SessionID string `json:"sessionId"`
	}
	if json.Unmarshal(raw, &r) != nil || strings.TrimSpace(r.SessionID) == "" {
		return fmt.Errorf("AGY session/new returned no session ID")
	}
	conn.applySessionResult(raw)
	conn.sessionID = strings.TrimSpace(r.SessionID)
	return nil
}

// buildACPFallbackMCPServers adds the workspace and computer MCP servers to ACP
// sessions when clean-startup profile isolation is disabled or unavailable.
func buildACPFallbackMCPServers(spec agent.Spec) []any {
	var cfgs []domain.MCPServerConfig
	if spec.Profile != nil && len(spec.Profile.MCPServers) > 0 {
		for _, srv := range spec.Profile.MCPServers {
			id := domain.CanonicalBuiltinMCPID(srv.ID)
			if id == domain.BuiltinWorkspaceMCPID || id == domain.BuiltinComputerMCPID {
				srv.ID = id
				cfgs = append(cfgs, srv)
			}
		}
	} else if spec.Tools != nil && strings.TrimSpace(spec.Tools.Executable) != "" {
		mcpArgs := []string{"mcp"}
		if strings.TrimSpace(spec.Tools.DataDir) != "" {
			mcpArgs = append(mcpArgs, "--data-dir", spec.Tools.DataDir)
		}
		cfgs = append(cfgs, domain.MCPServerConfig{
			ID:        domain.BuiltinWorkspaceMCPID,
			Transport: domain.MCPTransportStdio,
			Command:   spec.Tools.Executable,
			Args:      mcpArgs,
		})
	}
	if len(cfgs) == 0 {
		return nil
	}
	out := make([]any, 0, len(cfgs))
	for _, srv := range cfgs {
		if srv.Transport != "" && srv.Transport != domain.MCPTransportStdio {
			continue
		}
		if strings.TrimSpace(srv.Command) == "" {
			continue
		}
		args := srv.Args
		if args == nil {
			args = []string{}
		}
		envList := make([]map[string]string, 0, len(srv.Env))
		for k, v := range srv.Env {
			envList = append(envList, map[string]string{"name": k, "value": v})
		}
		out = append(out, map[string]any{
			"name":    srv.ID,
			"command": srv.Command,
			"args":    args,
			"env":     envList,
		})
	}
	return out
}
