package pi

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
)

// Adapter drives Pi (`pi --mode rpc`) through its native headless JSONL RPC protocol.
type Adapter struct {
	Executable string
	pool       *rpcPool
}

// NewAdapter returns a Pi RPC runtime adapter with its own warm-process pool.
func NewAdapter(exe string) *Adapter {
	return &Adapter{
		Executable: exe,
		pool:       newRPCPool(),
	}
}

func (a *Adapter) EvictThread(threadID string) { a.pool.EvictThread(threadID) }

// EvictAll closes idle warm Pi RPC processes so plugin installs/updates/removals take effect
// immediately and never collide with open file handles on Windows.
func (a *Adapter) EvictAll() { a.pool.EvictAll() }

func (a *Adapter) Close() error {
	a.pool.Close()
	return nil
}

func (a *Adapter) commandName(cfg domain.RuntimeConfig) string {
	if exe := strings.TrimSpace(cfg.Executable); exe != "" {
		return exe
	}
	if exe := strings.TrimSpace(a.Executable); exe != "" {
		return exe
	}
	return "pi"
}

type desiredConfig struct {
	Model        string
	Effort       domain.EffortLevel
	ServiceTier  domain.ServiceTier
	Mode         domain.PermissionMode
	RequireModel bool
}

func desiredPiConfig(t domain.Thread, cfg domain.RuntimeConfig) desiredConfig {
	d := desiredConfig{
		Model: firstNonEmpty(t.Model, cfg.Model),
		Mode:  domain.EffectiveMode(t.PermissionMode, cfg.Mode),
	}
	if t.Role == "title" {
		d.Effort = domain.EffortLow
		d.ServiceTier = domain.TierStandard
		return d
	}
	d.Effort = domain.EffectiveEffort(t.Effort, cfg.Effort)
	d.ServiceTier = domain.EffectiveServiceTier(t.ServiceTier, cfg.ServiceTier)
	return d
}

// resolvePiTurnServiceTier resolves the concrete service tier to apply for a Pi turn.
// Only ChatGPT/Codex (`openai-codex/*`), OpenAI (`openai/*`), and custom providers whose
// model entry advertises speed tiers (e.g. Magpie Codex/routing models) receive fast/ultrafast.
func resolvePiTurnServiceTier(modelID string, providers []domain.CustomModelProvider, requested domain.ServiceTier) domain.ServiceTier {
	tier := domain.EffectiveServiceTier(requested, domain.TierStandard)
	if tier != domain.TierFast && tier != domain.TierUltrafast {
		return domain.TierStandard
	}
	if prov, entry, ok := domain.ResolveCustomModel(providers, "pi", modelID); ok {
		if len(entry.ServiceTiers) > 0 && entry.SupportsServiceTier(tier) {
			return tier
		}
		if domain.NormalizeProviderAPI(prov.API) == domain.ProviderAPIMagpie {
			lowEntry := strings.ToLower(strings.TrimSpace(entry.ID))
			if strings.HasPrefix(lowEntry, "codex/") || strings.HasPrefix(lowEntry, "openai/") {
				return tier
			}
		}
		return domain.TierStandard
	}
	provKey, _ := splitProviderModel(modelID)
	if strings.EqualFold(provKey, "openai-codex") || strings.EqualFold(provKey, "openai") {
		return tier
	}
	return domain.TierStandard
}

func piServiceTierStatePath(workDir, threadID string) string {
	dir := strings.TrimSpace(workDir)
	tid := strings.TrimSpace(threadID)
	if dir == "" || tid == "" {
		return ""
	}
	h := domain.Digest([]byte(tid))
	if len(h) > 16 {
		h = h[:16]
	}
	return filepath.Join(dir, "turn-tier-"+h+".txt")
}

func writePiServiceTierState(path string, tier domain.ServiceTier) {
	if strings.TrimSpace(path) == "" {
		return
	}
	wire := domain.CodexWireServiceTier(tier)
	if wire == "" {
		wire = "default"
	}
	_ = os.MkdirAll(filepath.Dir(path), 0o700)
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, []byte(wire+"\n"), 0o600); err == nil {
		if err := os.Rename(tmp, path); err == nil {
			return
		}
		_ = os.Remove(tmp)
	}
	_ = os.WriteFile(path, []byte(wire+"\n"), 0o600)
}

// baseRPCArgs builds the Pi RPC command line. Session file, model, and thinking level
// can be supplied on startup and also updated dynamically on pooled connections via RPC.
func baseRPCArgs(t domain.Thread, cfg domain.RuntimeConfig, sessionRef string) ([]string, error) {
	args := []string{"--mode", "rpc"}
	if t.Role == "title" {
		args = append(args,
			"--no-session",
			"--no-tools",
			"--no-mcp",
			"--no-extensions",
			"--no-skills",
			"--no-prompt-templates",
			"--no-themes",
			"--no-context-files",
		)
		if m := firstNonEmpty(t.Model, cfg.Model); m != "" {
			args = append(args, "--model", m)
		}
		return args, nil
	}
	if strings.TrimSpace(sessionRef) != "" {
		args = append(args, "--session", strings.TrimSpace(sessionRef))
	}
	if m := firstNonEmpty(t.Model, cfg.Model); m != "" {
		args = append(args, "--model", m)
	}
	if lv := mapEffortToPiThinking(domain.EffectiveEffort(t.Effort, cfg.Effort)); lv != "" {
		args = append(args, "--thinking", lv)
	}
	extra, err := agent.SplitArgs(cfg.ExtraArgs)
	if err != nil {
		return nil, err
	}
	args = append(args, extra...)
	if t.Role == "subagent-readonly" {
		args = enforcePiReadOnlyArgs(args)
	} else if t.Role == domain.RoleDAGNodeReadOnly {
		args = enforcePiReadOnlyArgsWithMCP(args, false)
	}
	return args, nil
}

func mergePiProfileArgs(base, profileArgs []string) []string {
	if len(profileArgs) == 0 {
		return base
	}
	overrideValFlags := map[string]bool{}
	overrideBoolFlags := map[string]bool{}
	for i := 0; i < len(profileArgs); i++ {
		a := profileArgs[i]
		switch a {
		case "--agent-dir", "--session-dir":
			overrideValFlags[a] = true
			i++
		case "--no-skills", "--no-extensions", "--no-mcp", "--no-session":
			overrideBoolFlags[a] = true
		default:
			if strings.HasPrefix(a, "--agent-dir=") {
				overrideValFlags["--agent-dir"] = true
			} else if strings.HasPrefix(a, "--session-dir=") {
				overrideValFlags["--session-dir"] = true
			}
		}
	}
	out := make([]string, 0, len(base)+len(profileArgs))
	for i := 0; i < len(base); i++ {
		a := base[i]
		if overrideValFlags[a] {
			i++
			continue
		}
		if overrideBoolFlags[a] {
			continue
		}
		if overrideValFlags["--agent-dir"] && strings.HasPrefix(a, "--agent-dir=") {
			continue
		}
		if overrideValFlags["--session-dir"] && strings.HasPrefix(a, "--session-dir=") {
			continue
		}
		out = append(out, a)
	}
	return append(out, profileArgs...)
}

func piEnv(extra []domain.EnvVar) []string {
	env := agent.BuildEnv(os.Environ(), []string{"CLAUDECODE", "CODEX_THREAD_ID"}, extra)
	return agent.WithDefaultEnv(env,
		domain.EnvVar{Key: "PI_SKIP_VERSION_CHECK", Value: "1"},
		domain.EnvVar{Key: "PYTHONUTF8", Value: "1"},
		domain.EnvVar{Key: "PYTHONIOENCODING", Value: "utf-8"},
	)
}

func piLaunchSig(resolved platform.ResolvedExecutable, cwd string, args, env []string) string {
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

// Preview shows the exact `pi --mode rpc` launch command and session RPC parameters.
func (a *Adapter) Preview(t domain.Thread, cfg domain.RuntimeConfig) agent.LaunchPreview {
	cmd := a.commandName(cfg)
	mode := domain.EffectiveMode(t.PermissionMode, cfg.Mode)
	preview := agent.LaunchPreview{
		Executable: cmd,
		Mode:       mode,
		EnvKeys:    agent.EnvKeys(cfg.Env),
	}
	args, err := baseRPCArgs(t, cfg, "")
	if err != nil {
		preview.Error = err.Error()
		preview.CommandLine = agent.FormatCommand(cmd, []string{"--mode", "rpc"})
		return preview
	}
	if resolved, rerr := platform.ResolveExecutable(cmd); rerr == nil {
		preview.ResolvedPath = resolved.DisplayPath
		if IsRustPiExecutable(resolved) {
			args = AdaptArgsForRustPi(args)
		}
	}
	preview.Args = args
	preview.CommandLine = agent.FormatCommand(cmd, args)
	d := desiredPiConfig(t, cfg)
	params := map[string]any{"protocol": "pi-rpc"}
	if d.Model != "" {
		params["model"] = d.Model
	}
	if lv := mapEffortToPiThinking(d.Effort); lv != "" {
		params["thinkingLevel"] = lv
	}
	if d.ServiceTier == domain.TierFast || d.ServiceTier == domain.TierUltrafast {
		params["serviceTier"] = string(d.ServiceTier)
	}
	if mode != "" {
		params["permissionMode"] = string(mode)
	}
	preview.RPCParams = params
	return preview
}

// Execute runs one turn through Pi's JSONL RPC server, pooling the warm process
// across turns in the same thread for low-latency follow-ups and native mid-turn steering.
func (a *Adapter) Execute(ctx context.Context, spec agent.Spec, sink agent.Sink, controls <-chan agent.Control) agent.Outcome {
	ctx, stopAttempt := context.WithCancel(ctx)
	defer stopAttempt()
	cmdName := a.commandName(spec.Config)
	resolved, err := platform.ResolveExecutable(cmdName)
	if err != nil {
		return agent.Result(domain.Failed, err.Error())
	}

	origSessionRef := strings.TrimSpace(spec.Thread.ProviderID)
	sessionRef := origSessionRef
	// If resuming a stored session file path that no longer exists on disk, signal
	// SessionNotFound cleanly so Kephal retries with a fresh Pi session.
	if sessionRef != "" && looksLikeFilePath(sessionRef) {
		if _, statErr := os.Stat(sessionRef); os.IsNotExist(statErr) {
			return agent.Outcome{
				State:           domain.Failed,
				Detail:          fmt.Sprintf("Pi session file no longer exists: %s", sessionRef),
				SessionNotFound: true,
			}
		}
	}
	launchSessionRef := resolvePiSessionFileArg(sessionRef, spec.Profile)

	provider, model, custom := domain.ResolveCustomModel(spec.ModelProviders, "pi", firstNonEmpty(spec.Thread.Model, spec.Config.Model))
	if custom {
		spec.Thread.Model = domain.CustomModelQualifiedID(provider.ID, model.ID)
	}
	args, err := baseRPCArgs(spec.Thread, spec.Config, launchSessionRef)
	if err != nil {
		return agent.Result(domain.Failed, err.Error())
	}
	extraEnv := append([]domain.EnvVar(nil), spec.Config.Env...)
	if spec.Profile != nil {
		args = mergePiProfileArgs(args, spec.Profile.ExtraArgs)
		extraEnv = append(extraEnv, spec.Profile.Env...)
	}
	if spec.Thread.Role == "subagent-readonly" {
		args = enforcePiReadOnlyArgs(args)
	} else if spec.Thread.Role == domain.RoleDAGNodeReadOnly {
		args = enforcePiReadOnlyArgsWithMCP(args, spec.Tools == nil)
	}
	if IsRustPiExecutable(resolved) {
		args = AdaptArgsForRustPi(args)
	}
	if spec.Tools != nil {
		extraEnv = append(extraEnv,
			domain.EnvVar{Key: agent.ToolTokenEnv, Value: spec.Tools.Token},
			domain.EnvVar{Key: agent.ThreadIDEnv, Value: spec.Tools.ThreadID},
		)
	}
	want := desiredPiConfig(spec.Thread, spec.Config)
	want.RequireModel = custom
	tierFile := ""
	if spec.Profile != nil && spec.Thread.Role != "title" {
		tierFile = piServiceTierStatePath(spec.Profile.WorkDir, spec.Thread.ID)
	}
	initTier := resolvePiTurnServiceTier(want.Model, spec.ModelProviders, want.ServiceTier)
	if tierFile != "" {
		writePiServiceTierState(tierFile, initTier)
		extraEnv = append(extraEnv, domain.EnvVar{Key: "KEPHAL_PI_SERVICE_TIER_FILE", Value: tierFile})
	} else if spec.Thread.Role != "title" {
		if wire := domain.CodexWireServiceTier(initTier); wire != "" {
			extraEnv = append(extraEnv, domain.EnvVar{Key: "KEPHAL_PI_SERVICE_TIER", Value: wire})
		} else {
			extraEnv = append(extraEnv, domain.EnvVar{Key: "KEPHAL_PI_SERVICE_TIER", Value: "default"})
		}
	}
	if domain.IsReadOnlyAgentRole(spec.Thread.Role) {
		extraEnv = append(extraEnv, domain.EnvVar{Key: "KEPHAL_PI_PERMISSION_MODE", Value: "subagent-readonly"})
	} else if spec.Thread.Role != "title" {
		extraEnv = append(extraEnv, domain.EnvVar{Key: "KEPHAL_PI_PERMISSION_MODE", Value: string(want.Mode)})
	}
	env := piEnv(extraEnv)

	cwd := strings.TrimSpace(spec.Thread.Worktree)
	poolable := spec.Thread.ID != "" && spec.Thread.Role != "title"
	// Build a session-independent launch signature for warm pool reuse (strip --session / --model / --thinking
	// because those are updated cleanly in-place over RPC on the warm process).
	sigArgs := canonicalPoolSigArgs(args)
	sig := piLaunchSig(resolved, cwd, sigArgs, env)

	var conn *rpcConn
	reused := false
	if poolable {
		conn = a.pool.acquire(spec.Thread.ID, sig, sessionRef)
		reused = conn != nil
	}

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
					return
				case ctrl, ok := <-controls:
					if !ok {
						return
					}
					if ctrl.Kind == "cancel" {
						cancelledPreTurn.Store(true)
						cancelSetup()
						continue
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
		merged := make(chan agent.Control, len(buffered)+8)
		for _, c := range buffered {
			merged <- c
		}
		go func() {
			defer close(merged)
			for {
				select {
				case <-ctx.Done():
					return
				case c, ok := <-controls:
					if !ok {
						return
					}
					select {
					case merged <- c:
					case <-ctx.Done():
						return
					}
				}
			}
		}()
		return merged
	}

	if conn == nil {
		var openErr error
		conn, openErr = openRPCConn(setupCtx, spec.Thread.ID, sig, spec.Sandbox, resolved, cwd, args, env)
		if openErr != nil {
			_ = stopSetupWatch()
			if cancelledPreTurn.Load() {
				return agent.Result(domain.Cancelled, "Cancelled before sending the message.")
			}
			if ctx.Err() != nil {
				return agent.StoppedOutcome(ctx)
			}
			out := agent.Result(domain.Failed, openErr.Error())
			out.SessionNotFound = sessionRef != "" && isSessionNotFound(openErr)
			out.Retryable = agent.IsTransientRetryableError(out.Detail)
			return out
		}
		if poolable {
			a.pool.register(conn)
		}
	}

	keep := false
	defer func() {
		if poolable {
			a.pool.release(conn, keep)
		} else {
			conn.close()
		}
	}()

	// If we opened a fresh process with a sessionRef, verify or switch session if needed.
	st := conn.snapshot()
	if !reused && sessionRef != "" && st.SessionRef() == "" && looksLikeFilePath(sessionRef) {
		swCtx, cancel := context.WithTimeout(setupCtx, 15*time.Second)
		var swResp struct {
			Cancelled bool `json:"cancelled"`
		}
		swErr := conn.call(swCtx, "switch_session", map[string]any{"sessionPath": sessionRef}, &swResp)
		cancel()
		if swErr != nil {
			_ = stopSetupWatch()
			if cancelledPreTurn.Load() {
				return agent.Result(domain.Cancelled, "Cancelled before sending the message.")
			}
			out := agent.Result(domain.Failed, swErr.Error())
			out.SessionNotFound = isSessionNotFound(swErr)
			return out
		}
		stCtx, stCancel := context.WithTimeout(setupCtx, 10*time.Second)
		if refreshed, rerr := conn.getState(stCtx); rerr == nil {
			st = refreshed
		}
		stCancel()
	}

	turn := newRPCTurn(conn, spec, sink)
	cfgCtx, cfgCancel := context.WithTimeout(setupCtx, 20*time.Second)
	err = turn.configure(cfgCtx, want)
	cfgCancel()
	if err != nil {
		_ = stopSetupWatch()
		if cancelledPreTurn.Load() {
			return agent.Result(domain.Cancelled, "Cancelled before sending the message.")
		}
		return agent.Result(domain.Failed, err.Error())
	}
	turnControls := stopSetupWatch()
	if cancelledPreTurn.Load() {
		return agent.Result(domain.Cancelled, "Cancelled before sending the message.")
	}
	activeTier := resolvePiTurnServiceTier(turn.model, spec.ModelProviders, want.ServiceTier)
	if tierFile != "" {
		writePiServiceTierState(tierFile, activeTier)
	}
	if activeTier == domain.TierFast || activeTier == domain.TierUltrafast {
		turn.setServiceTier(activeTier)
	} else {
		turn.setServiceTier("")
	}

	snap := conn.snapshot()
	if origSessionRef != "" && (strings.EqualFold(strings.TrimSpace(snap.SessionID), origSessionRef) ||
		strings.TrimSpace(snap.SessionFile) == origSessionRef ||
		(strings.TrimSpace(snap.SessionFile) != "" && strings.Contains(snap.SessionFile, origSessionRef))) {
		// Preserve the thread's bound ProviderID when Pi lazily materializes
		// sessionFile from sessionId on turn 1, avoiding ErrConflict on turn 2.
		conn.sessionRef = origSessionRef
	} else if ref := snap.SessionRef(); ref != "" {
		conn.sessionRef = ref
	} else if origSessionRef != "" {
		conn.sessionRef = origSessionRef
	}

	if err := sink.Bound(conn.sessionRef, turn.model); err != nil {
		return agent.Result(domain.Failed, err.Error())
	}
	if err := sink.Started(turn.turnID); err != nil {
		return agent.Result(domain.Failed, err.Error())
	}

	outcome, clean := turn.run(ctx, turnControls)
	keep = poolable && clean
	return outcome
}

func looksLikeFilePath(s string) bool {
	if s == "" {
		return false
	}
	return strings.HasSuffix(strings.ToLower(s), ".jsonl") ||
		strings.ContainsAny(s, `/\`) ||
		filepath.IsAbs(s)
}

func resolvePiSessionFileArg(sessionRef string, profile *agent.RuntimeProfile) string {
	ref := strings.TrimSpace(sessionRef)
	if ref == "" || looksLikeFilePath(ref) || profile == nil || strings.TrimSpace(profile.WorkDir) == "" {
		return ref
	}
	matches, err := filepath.Glob(filepath.Join(profile.WorkDir, "sessions", "*"+ref+"*.jsonl"))
	if err == nil && len(matches) > 0 {
		return matches[0]
	}
	return ref
}

func canonicalPoolSigArgs(args []string) []string {
	out := make([]string, 0, len(args))
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch a {
		case "--session", "--model", "--thinking":
			i++
			continue
		}
		if strings.HasPrefix(a, "--session=") || strings.HasPrefix(a, "--model=") || strings.HasPrefix(a, "--thinking=") {
			continue
		}
		out = append(out, a)
	}
	return out
}

func enforcePiReadOnlyArgs(args []string) []string {
	return enforcePiReadOnlyArgsWithMCP(args, true)
}

func enforcePiReadOnlyArgsWithMCP(args []string, stripMCP bool) []string {
	out := make([]string, 0, len(args)+4)
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--tools" || a == "-t" {
			i++
			continue
		}
		if strings.HasPrefix(a, "--tools=") || strings.HasPrefix(a, "-t=") || (stripMCP && a == "--no-mcp") {
			continue
		}
		if stripMCP && (a == "-e" || a == "--extension") && i+1 < len(args) && args[i+1] == "builtin:mcp" {
			i++
			continue
		}
		out = append(out, a)
	}
	if stripMCP {
		return append(out, "--tools", "read,grep,find,ls", "--no-mcp")
	}
	return append(out, "--tools", "read,grep,find,ls")
}

var rustPiDetectCache sync.Map

// IsRustPiPath reports whether exePath resolves to the native Rust pi_agent_rust CLI.
func IsRustPiPath(exePath string) bool {
	trimmed := strings.TrimSpace(exePath)
	if trimmed == "" {
		trimmed = "pi"
	}
	resolved, err := platform.ResolveExecutable(trimmed)
	if err != nil {
		return false
	}
	return IsRustPiExecutable(resolved)
}

// IsRustPiExecutable reports whether resolved points to the native Rust pi_agent_rust CLI
// (cached by canonical path + file mtime + size).
func IsRustPiExecutable(resolved platform.ResolvedExecutable) bool {
	if len(resolved.PrefixArgs) > 0 || strings.TrimSpace(resolved.Path) == "" {
		return false
	}
	cacheKey := resolved.Path
	if st, err := os.Stat(resolved.Path); err == nil {
		cacheKey = fmt.Sprintf("%s|%d|%d", resolved.Path, st.ModTime().UnixNano(), st.Size())
	}
	if cached, ok := rustPiDetectCache.Load(cacheKey); ok {
		b, _ := cached.(bool)
		return b
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, resolved.Path, "--help")
	out, _ := cmd.CombinedOutput()
	isRust := bytes.Contains(out, []byte("Rust port of Pi Agent")) || bytes.Contains(out, []byte("--approval-mode"))
	rustPiDetectCache.Store(cacheKey, isRust)
	return isRust
}

// AdaptArgsForRustPi translates legacy TS Pi profile flags into native pi_agent_rust CLI flags:
//   - strips --agent-dir <dir> (PI_CODING_AGENT_DIR env var is used natively)
//   - replaces --no-approve with --yolo (when neither --yolo nor --approval-mode is already set)
//   - strips -e builtin:mcp / --extension builtin:mcp (MCP is natively built into pi_agent_rust)
//   - appends --extension-policy permissive when explicit -e/--extension flags remain
func AdaptArgsForRustPi(args []string) []string {
	hasApproval := false
	hasExtPolicy := false
	for _, a := range args {
		switch {
		case a == "--yolo", a == "--approval-mode", strings.HasPrefix(a, "--approval-mode="):
			hasApproval = true
		case a == "--extension-policy", strings.HasPrefix(a, "--extension-policy="):
			hasExtPolicy = true
		}
	}

	out := make([]string, 0, len(args)+2)
	hasExtension := false
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch {
		case a == "--agent-dir":
			if i+1 < len(args) {
				i++
			}
			continue
		case strings.HasPrefix(a, "--agent-dir="):
			continue
		case a == "--no-approve":
			if !hasApproval {
				out = append(out, "--yolo")
				hasApproval = true
			}
			continue
		case (a == "-e" || a == "--extension") && i+1 < len(args):
			if strings.EqualFold(strings.TrimSpace(args[i+1]), "builtin:mcp") {
				i++
				continue
			}
			hasExtension = true
			out = append(out, a, args[i+1])
			i++
			continue
		case strings.EqualFold(a, "-e=builtin:mcp") || strings.EqualFold(a, "--extension=builtin:mcp"):
			continue
		case strings.HasPrefix(a, "-e=") || strings.HasPrefix(a, "--extension="):
			hasExtension = true
			out = append(out, a)
			continue
		default:
			out = append(out, a)
		}
	}
	if hasExtension && !hasExtPolicy {
		out = append(out, "--extension-policy", "permissive")
	}
	return out
}
