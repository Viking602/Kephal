package codex

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	goruntime "runtime"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
	"kephal/internal/runtime/stdio"
	"kephal/internal/sandbox"
)

type Adapter struct {
	Executable string
	pool       *serverPool
}

// NewAdapter creates a Codex adapter backed by a warm app-server process pool
// so repeated turns on a thread avoid cold-spawning Codex and its MCP servers.
func NewAdapter(exe string) Adapter {
	return newAdapterWithPool(exe, defaultCodexIdleTTL, defaultCodexMaxIdle)
}

func newAdapterWithPool(exe string, idleTTL time.Duration, maxIdle int) Adapter {
	return Adapter{
		Executable: exe,
		pool:       newServerPool(idleTTL, maxIdle),
	}
}

func (a Adapter) EvictThread(threadID string) {
	if a.pool != nil {
		a.pool.evictThread(threadID)
	}
}

func (a Adapter) Close() error {
	if a.pool != nil {
		a.pool.closeAll()
	}
	return nil
}

const (
	codexInitTimeout    = 45 * time.Second
	codexBootRPCTimeout = 30 * time.Second

	windowsUTF8DeveloperInstructions = "Running on Windows where Windows PowerShell 5.1 defaults to the system ANSI code page (such as CP936/GBK) instead of UTF-8. Whenever running PowerShell commands that read, write, or print text files (such as Get-Content, Set-Content, Out-File, or stdout containing non-ASCII characters), always prefix with `[Console]::OutputEncoding = [System.Text.Encoding]::UTF8; $OutputEncoding = [System.Text.Encoding]::UTF8` and pass `-Encoding UTF8` (or prefer `rg` / `git` / `python -X utf8`)."
	titleGenDeveloperInstructions    = "You are generating a concise session title. Reply with ONLY the plain title text on a single line. Do not use quotes, markdown, prefixes, or trailing punctuation. Do not run any commands, inspect files, or invoke tools."
)

func (a Adapter) commandName(cfg domain.RuntimeConfig) string {
	if exe := strings.TrimSpace(cfg.Executable); exe != "" {
		return exe
	}
	if exe := strings.TrimSpace(a.Executable); exe != "" {
		return exe
	}
	return "codex"
}

func (a Adapter) resolve(cfg domain.RuntimeConfig) (platform.ResolvedExecutable, error) {
	return platform.ResolveExecutable(a.commandName(cfg))
}

func hasExplicitReasoningSummary(extraArgs string) bool {
	return strings.Contains(strings.ToLower(extraArgs), "model_reasoning_summary")
}

// BuildArgs returns the structured CLI arguments and JSON-RPC thread params
// for launching Codex app-server under the given thread and runtime config.
func BuildArgs(t domain.Thread, cfg domain.RuntimeConfig, tool *agent.ToolAccess) ([]string, map[string]any, error) {
	return BuildArgsWithProviders(t, cfg, tool, nil)
}

// BuildArgsWithProviders extends BuildArgs with custom OpenAI-compatible model provider
// routing (`-c model_provider=kephal_<slug>` and upstream model ID resolution).
func BuildArgsWithProviders(t domain.Thread, cfg domain.RuntimeConfig, tool *agent.ToolAccess, providers []domain.CustomModelProvider) ([]string, map[string]any, error) {
	resolvedModel := strings.TrimSpace(t.Model)
	if resolvedModel == "" {
		resolvedModel = strings.TrimSpace(cfg.Model)
	}
	customProv, customEntry, isCustom := domain.ResolveCustomModel(providers, "codex", resolvedModel)

	if t.Role == "title" {
		args := []string{
			"app-server", "--listen", "stdio://",
			"-c", "approval_policy=never",
			"-c", "sandbox_mode=read-only",
			"-c", "model_reasoning_effort=low",
			"-c", "model_reasoning_summary=none",
			"-c", "features.apps=false",
			"-c", "features.plugins=false",
			"-c", "features.hooks=false",
		}
		params := map[string]any{
			"approvalPolicy":        "never",
			"sandbox":               "read-only",
			"developerInstructions": titleGenDeveloperInstructions,
		}
		if t.Worktree != "" {
			params["cwd"] = t.Worktree
		}
		if isCustom {
			cfgKey, _ := domain.CodexProviderConfigKey(customProv.ID)
			args = append(args, "-c", "model_provider="+cfgKey)
			params["model"] = customEntry.ID
		} else if resolvedModel != "" {
			params["model"] = resolvedModel
		}
		return args, params, nil
	}

	mode := domain.EffectiveMode(t.PermissionMode, cfg.Mode)
	effort := domain.EffectiveEffort(t.Effort, cfg.Effort)
	tier := domain.EffectiveServiceTier(t.ServiceTier, cfg.ServiceTier)
	args := []string{"app-server", "--listen", "stdio://"}
	if isCustom {
		cfgKey, _ := domain.CodexProviderConfigKey(customProv.ID)
		args = append(args, "-c", "model_provider="+cfgKey)
	}
	if !domain.IsReadOnlyAgentRole(t.Role) && mode == domain.ModeFullAccess {
		args = append(args, "-c", "approval_policy=never", "-c", "sandbox_mode=danger-full-access")
	}
	if effort != "" {
		args = append(args, "-c", "model_reasoning_effort="+string(effort))
	}
	if !hasExplicitReasoningSummary(cfg.ExtraArgs) {
		args = append(args, "-c", "model_reasoning_summary=detailed")
	}
	switch tier {
	case domain.TierFast:
		args = append(args, "-c", "features.fast_mode=true", "-c", "service_tier=fast")
	case domain.TierUltrafast:
		args = append(args, "-c", "features.ultrafast_mode=true", "-c", "service_tier=ultrafast")
	}
	if tool != nil {
		values := []string{"mcp", "--data-dir", tool.DataDir}
		quoted := make([]string, 0, len(values))
		for _, value := range values {
			quoted = append(quoted, strconv.Quote(value))
		}
		mcpKey := "mcp_servers." + domain.BuiltinWorkspaceMCPID
		args = append(args,
			"-c", mcpKey+".command="+strconv.Quote(tool.Executable),
			"-c", mcpKey+".args=["+strings.Join(quoted, ",")+"]",
			"-c", mcpKey+".env_vars=["+strconv.Quote(agent.ToolTokenEnv)+","+strconv.Quote(agent.ThreadIDEnv)+"]",
			"-c", mcpKey+".tool_timeout_sec=660")
	}
	extra, err := agent.SplitArgs(cfg.ExtraArgs)
	if err != nil {
		return nil, nil, err
	}
	args = append(args, extra...)
	if domain.IsReadOnlyAgentRole(t.Role) {
		// Enforce read-only policy after ExtraArgs so user overrides cannot escalate subagents;
		// on Windows an isolated CODEX_HOME without windows.sandbox enabled blocks even read-only shell commands.
		args = append(args, "-c", "approval_policy=never", "-c", "sandbox_mode=read-only")
		if goruntime.GOOS == "windows" {
			args = append(args, "-c", "windows.sandbox=unelevated")
		}
	}

	params := map[string]any{}
	if t.Worktree != "" {
		params["cwd"] = t.Worktree
	}
	if domain.IsReadOnlyAgentRole(t.Role) {
		params["approvalPolicy"] = "never"
		params["sandbox"] = "read-only"
	} else {
		approval, sandbox := PermissionPolicy(mode)
		params["approvalPolicy"] = approval
		params["sandbox"] = sandbox
		switch mode {
		case domain.ModeFullAccess:
		case domain.ModeAuto:
			params["approvalsReviewer"] = "auto_review"
		default:
			params["approvalsReviewer"] = "user"
		}
	}
	if t.ProviderID != "" {
		params["threadId"] = t.ProviderID
		params["excludeTurns"] = true
	}
	if isCustom {
		params["model"] = customEntry.ID
		ctxWin := t.ContextWindow
		if ctxWin <= 0 && customEntry.ContextWindow > 0 {
			ctxWin = customEntry.ContextWindow
		}
		if ctxWin > 0 {
			params["config"] = map[string]any{"model_context_window": ctxWin}
		}
	} else if resolvedModel != "" {
		params["model"] = resolvedModel
		if t.Runtime == "codex" && t.ContextWindow > 0 {
			params["config"] = map[string]any{"model_context_window": t.ContextWindow}
		}
	}
	if tier == domain.TierFast || tier == domain.TierUltrafast {
		params["serviceTier"] = string(tier)
	} else if domain.NormalizeServiceTier(t.ServiceTier) == domain.TierStandard || domain.NormalizeServiceTier(cfg.ServiceTier) == domain.TierStandard {
		// A present null clears the tier inherited from config or a resumed thread.
		params["serviceTier"] = nil
	}
	if goruntime.GOOS == "windows" {
		params["developerInstructions"] = windowsUTF8DeveloperInstructions
	}
	return args, params, nil
}

// Preview builds a deterministic launch preview without starting Codex.
func (a Adapter) Preview(t domain.Thread, cfg domain.RuntimeConfig) agent.LaunchPreview {
	mode := domain.EffectiveMode(t.PermissionMode, cfg.Mode)
	effort := domain.EffectiveEffort(t.Effort, cfg.Effort)
	cmdName := a.commandName(cfg)
	preview := agent.LaunchPreview{
		Executable: cmdName,
		Mode:       mode,
		EnvKeys:    agent.EnvKeys(cfg.Env),
	}
	args, rpcParams, err := BuildArgs(t, cfg, nil)
	if err != nil {
		preview.Error = err.Error()
		preview.CommandLine = agent.FormatCommand(cmdName, []string{"app-server", "--listen", "stdio://"})
		return preview
	}
	if effort != "" {
		rpcParams["effort"] = string(effort)
	}
	if !hasExplicitReasoningSummary(cfg.ExtraArgs) {
		rpcParams["summary"] = "detailed"
	}
	preview.Args = args
	preview.RPCParams = rpcParams
	if resolved, rerr := a.resolve(cfg); rerr == nil {
		preview.ResolvedPath = resolved.DisplayPath
	}
	preview.CommandLine = agent.FormatCommand(cmdName, args)
	return preview
}

func (a Adapter) Probe(parent context.Context) agent.Info {
	return a.ProbeWith(parent, domain.RuntimeConfig{})
}

func (a Adapter) ProbeWith(parent context.Context, cfg domain.RuntimeConfig) agent.Info {
	ctx, cancel := context.WithTimeout(parent, 20*time.Second)
	defer cancel()
	preview := a.Preview(domain.Thread{Runtime: "codex"}, cfg)
	info := agent.Info{
		Name: "Codex",
		Capabilities: map[string]agent.Capability{
			"approval": {State: "supported"}, "bypass": {State: "supported"},
			"resume": {State: "supported"}, "interrupt": {State: "supported"},
			"stream": {State: "supported"}, "queue": {State: "host_managed"},
			"steer": {State: "supported"},
		},
		Launch: &preview,
	}
	resolved, err := a.resolve(cfg)
	if err != nil {
		info.Diagnostic = "Codex CLI executable was not found: " + agent.SafeText(err.Error(), 240)
		return info
	}
	info.Path = resolved.DisplayPath
	preview.ResolvedPath = resolved.DisplayPath

	// Run --version and upstream latest-version check in parallel with starting codex app-server.
	var (
		ver       string
		verErr    error
		latestVer string
		verWg     sync.WaitGroup
	)
	verWg.Go(func() {
		ver, verErr = platform.VersionWith(ctx, resolved.Path, resolved.PrefixArgs)
	})
	verWg.Go(func() {
		latestVer, _ = agent.CheckLatestVersion(ctx, "codex", "")
	})

	probeArgs := append(append([]string(nil), resolved.PrefixArgs...), "app-server", "--listen", "stdio://")
	probeEnvOverrides, cleanupProbe := prepareCodexProbeHome(ctx, cfg.Env)
	defer cleanupProbe()
	env := codexEnv(append(append([]domain.EnvVar(nil), cfg.Env...), probeEnvOverrides...))
	p, err := stdio.Open(ctx, resolved.Path, "", probeArgs, env)
	if err != nil {
		verWg.Wait()
		info.Version = ver
		info.Diagnostic = agent.SafeText(err.Error(), 400)
		return info
	}
	defer p.Close()
	rpc := connect(ctx, p)
	if err := initialize(ctx, rpc); err != nil {
		verWg.Wait()
		info.Version = ver
		info.Diagnostic = "Codex app-server did not complete its stdio handshake: " + agent.SafeText(err.Error(), 400)
		return info
	}
	// Discover live models, skills, and user config defaults concurrently BEFORE account/read, because
	// account/read can stall 15s+ on workspace routing discovery and starve model/list.
	var (
		models      []domain.ModelInfo
		skills      []domain.AgentCommand
		windows     map[string]domain.ContextWindowInfo
		cfgDefaults ConfigDefaults
		hasDefaults bool
		metaWg      sync.WaitGroup
	)
	metaWg.Go(func() {
		models = listModels(ctx, rpc)
	})
	metaWg.Go(func() {
		skills = listSkills(ctx, rpc)
	})
	metaWg.Go(func() {
		cfgDefaults, hasDefaults = readConfigDefaults(ctx, rpc)
	})
	metaWg.Go(func() {
		windows = probeContextWindows(ctx, resolved, env, cfg.ExtraArgs)
	})
	metaWg.Wait()
	for i := range models {
		if window, ok := windows[strings.ToLower(models[i].ID)]; ok {
			models[i].ContextWindow = &window
		}
	}
	if !hasDefaults || cfgDefaults.Model == "" {
		if hostDef, ok := readHostCodexConfigDefaults(); ok {
			if cfgDefaults.Model == "" {
				cfgDefaults.Model = hostDef.Model
			}
			if cfgDefaults.Effort == domain.EffortDefault {
				cfgDefaults.Effort = hostDef.Effort
			}
			if cfgDefaults.ServiceTier == domain.TierDefault {
				cfgDefaults.ServiceTier = hostDef.ServiceTier
			}
			hasDefaults = true
		}
	}
	if hasDefaults {
		models = ApplyConfigDefaults(models, cfgDefaults)
	}
	info.Commands = agent.DiscoverRuntimeCommands("codex", "", skills)

	info.Account, info.Quota, info.Diagnostic = probeCodexAccountAndQuota(ctx, rpc, env)
	if (info.Account != nil && !info.Account.LoggedIn) ||
		(info.Account == nil && strings.Contains(info.Diagnostic, "Sign in")) {
		models = nil
	}
	info.Models = models

	verWg.Wait()
	if verErr != nil {
		info.Diagnostic = "Could not read the Codex CLI version."
		return info
	}
	info.Version = ver
	info.LatestVersion = latestVer
	info.UpdateAvailable = agent.IsNewerVersion(ver, latestVer)
	info.Available = true
	return info
}

// ProbeQuota refreshes Codex account and rate-limit quota directly over the
// official app-server RPC without re-running --version, model/list, or skills/list.
func (a Adapter) ProbeQuota(parent context.Context, cfg domain.RuntimeConfig) (*agent.AccountInfo, *agent.QuotaInfo) {
	ctx, cancel := context.WithTimeout(parent, 15*time.Second)
	defer cancel()
	resolved, err := a.resolve(cfg)
	if err != nil {
		return nil, nil
	}
	probeArgs := append(append([]string(nil), resolved.PrefixArgs...), "app-server", "--listen", "stdio://")
	probeEnvOverrides, cleanupProbe := prepareCodexProbeHome(ctx, cfg.Env)
	defer cleanupProbe()
	env := codexEnv(append(append([]domain.EnvVar(nil), cfg.Env...), probeEnvOverrides...))
	p, err := stdio.Open(ctx, resolved.Path, "", probeArgs, env)
	if err != nil {
		return nil, nil
	}
	defer p.Close()
	rpc := connect(ctx, p)
	if err := initialize(ctx, rpc); err != nil {
		return nil, nil
	}
	acc, quota, _ := probeCodexAccountAndQuota(ctx, rpc, env)
	return acc, quota
}

func probeCodexAccountAndQuota(ctx context.Context, client *rpc, env []string) (*agent.AccountInfo, *agent.QuotaInfo, string) {
	statusCtx, cancelStatus := context.WithTimeout(ctx, 10*time.Second)
	var (
		accRaw   json.RawMessage
		accErr   error
		rlRaw    json.RawMessage
		rlErr    error
		statusWg sync.WaitGroup
	)
	statusWg.Go(func() {
		accErr = client.call(statusCtx, "account/read", map[string]bool{"refreshToken": false}, &accRaw)
	})
	statusWg.Go(func() {
		rlErr = client.call(statusCtx, "account/rateLimits/read", map[string]any{}, &rlRaw)
	})
	statusWg.Wait()
	cancelStatus()

	var (
		rpcAcc       *agent.AccountInfo
		requiresAuth bool
	)
	if accErr == nil {
		rpcAcc, requiresAuth = parseCodexAccount(accRaw)
	}
	var (
		quota        *agent.QuotaInfo
		planType     string
		hasLiveQuota bool
	)
	if rlErr == nil && len(rlRaw) > 0 {
		q, pt := parseCodexRateLimits(rlRaw)
		quota = q
		planType = pt
		hasLiveQuota = q != nil && (len(q.Buckets) > 0 || q.Credits != "" || q.Unlimited)
	}

	var localAcc *agent.AccountInfo
	if rpcAcc == nil || (rpcAcc.LoggedIn && (rpcAcc.Email == "" || rpcAcc.Plan == "")) {
		localAcc = codexReadLocalAccountFn(env)
	}
	acc := mergeCodexAccount(rpcAcc, localAcc, planType, hasLiveQuota)

	var diag string
	switch {
	case acc != nil && acc.LoggedIn:
		diag = "The app-server handshake passed."
	case accErr != nil:
		diag = "The app-server handshake passed. Authentication could not be determined."
	case requiresAuth && (acc == nil || !acc.LoggedIn):
		diag = "The app-server handshake passed. Sign in with the official Codex CLI if required."
	default:
		diag = "The app-server handshake passed."
	}

	if rlErr != nil && (acc == nil || (acc.LoggedIn && acc.AuthMethod == "chatgpt")) {
		note := "Quota refresh failed"
		if errors.Is(rlErr, context.DeadlineExceeded) {
			note = "Quota request timed out"
		}
		quota = &agent.QuotaInfo{Note: note}
		diag += " " + note + "."
	}
	return acc, quota, diag
}

func formatCodexPlan(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	switch strings.ToLower(s) {
	case "free":
		return "Free"
	case "plus":
		return "Plus"
	case "pro":
		return "Pro"
	case "team":
		return "Team"
	case "enterprise":
		return "Enterprise"
	case "edu":
		return "Edu"
	default:
		return strings.ToUpper(s[:1]) + s[1:]
	}
}

func formatCodexWindowLabel(mins int) string {
	switch {
	case mins <= 0:
		return "Quota"
	case mins == 300:
		return "5h"
	case mins == 10080:
		return "7d"
	case mins >= 1440 && mins%1440 == 0:
		return fmt.Sprintf("%dd", mins/1440)
	case mins >= 60 && mins%60 == 0:
		return fmt.Sprintf("%dh", mins/60)
	default:
		return fmt.Sprintf("%dm", mins)
	}
}

func parseCodexAccount(raw json.RawMessage) (*agent.AccountInfo, bool) {
	if len(raw) == 0 {
		return nil, false
	}
	var resp struct {
		Account *struct {
			Type          string `json:"type"`
			Email         string `json:"email"`
			PlanType      string `json:"planType"`
			WorkspaceName string `json:"workspaceName"`
		} `json:"account"`
		RequiresOpenaiAuth bool `json:"requiresOpenaiAuth"`
	}
	if json.Unmarshal(raw, &resp) != nil {
		return nil, false
	}
	if resp.Account == nil {
		return &agent.AccountInfo{LoggedIn: false}, resp.RequiresOpenaiAuth
	}
	return &agent.AccountInfo{
		LoggedIn:   true,
		AuthMethod: strings.TrimSpace(resp.Account.Type),
		Email:      strings.TrimSpace(resp.Account.Email),
		Plan:       formatCodexPlan(resp.Account.PlanType),
		Workspace:  strings.TrimSpace(resp.Account.WorkspaceName),
	}, resp.RequiresOpenaiAuth
}

type codexRateLimitWindow struct {
	UsedPercent        float64 `json:"usedPercent"`
	WindowDurationMins int     `json:"windowDurationMins"`
	ResetsAt           int64   `json:"resetsAt"`
}

type codexRateLimitSnap struct {
	LimitID   string                `json:"limitId"`
	LimitName string                `json:"limitName"`
	Primary   *codexRateLimitWindow `json:"primary"`
	Secondary *codexRateLimitWindow `json:"secondary"`
	Credits   *struct {
		HasCredits bool   `json:"hasCredits"`
		Unlimited  bool   `json:"unlimited"`
		Balance    string `json:"balance"`
	} `json:"credits"`
	PlanType string `json:"planType"`
}

func parseCodexRateLimits(raw json.RawMessage) (*agent.QuotaInfo, string) {
	if len(raw) == 0 {
		return nil, ""
	}
	var resp struct {
		RateLimits          *codexRateLimitSnap            `json:"rateLimits"`
		RateLimitsByLimitID map[string]*codexRateLimitSnap `json:"rateLimitsByLimitId"`
		ResetCredits        *struct {
			AvailableCount int `json:"availableCount"`
			Credits        []struct {
				ID        string `json:"id"`
				Title     string `json:"title"`
				Status    string `json:"status"`
				GrantedAt int64  `json:"grantedAt"`
				ExpiresAt int64  `json:"expiresAt"`
			} `json:"credits"`
		} `json:"rateLimitResetCredits"`
	}
	if json.Unmarshal(raw, &resp) != nil {
		return nil, ""
	}

	quota := &agent.QuotaInfo{UpdatedAt: time.Now().Unix()}
	planType := ""
	seenLimitID := map[string]bool{}

	appendSnap := func(snap *codexRateLimitSnap, defaultGroup string) {
		if snap == nil {
			return
		}
		if snap.PlanType != "" && planType == "" {
			planType = snap.PlanType
		}
		id := strings.TrimSpace(snap.LimitID)
		if id != "" {
			if seenLimitID[id] {
				return
			}
			seenLimitID[id] = true
		}
		group := strings.TrimSpace(snap.LimitName)
		if group == "" {
			group = defaultGroup
		}
		if snap.Primary != nil {
			quota.Buckets = append(quota.Buckets, agent.QuotaBucket{
				ID:            id + ":primary",
				Group:         group,
				Label:         formatCodexWindowLabel(snap.Primary.WindowDurationMins),
				UsedPercent:   clampPercent(snap.Primary.UsedPercent),
				ResetsAt:      snap.Primary.ResetsAt,
				WindowMinutes: snap.Primary.WindowDurationMins,
			})
		}
		if snap.Secondary != nil {
			quota.Buckets = append(quota.Buckets, agent.QuotaBucket{
				ID:            id + ":secondary",
				Group:         group,
				Label:         formatCodexWindowLabel(snap.Secondary.WindowDurationMins),
				UsedPercent:   clampPercent(snap.Secondary.UsedPercent),
				ResetsAt:      snap.Secondary.ResetsAt,
				WindowMinutes: snap.Secondary.WindowDurationMins,
			})
		}
		if snap.Credits != nil && snap.Credits.HasCredits {
			if snap.Credits.Unlimited {
				quota.Unlimited = true
			} else if bal := agent.FormatCredits(snap.Credits.Balance); bal != "" && quota.Credits == "" {
				quota.Credits = bal
			}
		}
	}

	if resp.RateLimits != nil {
		if strings.TrimSpace(resp.RateLimits.LimitID) == "" {
			resp.RateLimits.LimitID = "codex"
		}
		appendSnap(resp.RateLimits, "Codex")
	}
	for id, snap := range resp.RateLimitsByLimitID {
		if snap == nil {
			continue
		}
		if snap.LimitID == "" {
			snap.LimitID = id
		}
		group := strings.TrimSpace(snap.LimitName)
		if group == "" && id != "" && id != "codex" {
			group = id
		}
		appendSnap(snap, group)
	}
	if resp.ResetCredits != nil {
		quota.ResetCredits = max(0, resp.ResetCredits.AvailableCount)
		quota.ResetCreditsKnown = true
		seen := make(map[string]struct{}, len(resp.ResetCredits.Credits))
		for _, entry := range resp.ResetCredits.Credits {
			if strings.TrimSpace(entry.ID) == "" {
				continue
			}
			if _, exists := seen[entry.ID]; exists {
				continue
			}
			seen[entry.ID] = struct{}{}
			quota.ResetCards = append(quota.ResetCards, agent.QuotaResetCredit{
				ID: entry.ID, Title: entry.Title, Status: entry.Status,
				GrantedAt: entry.GrantedAt, ExpiresAt: entry.ExpiresAt,
			})
		}
	}

	if len(quota.Buckets) == 0 && quota.Credits == "" && !quota.Unlimited && !quota.ResetCreditsKnown {
		return nil, planType
	}
	return quota, planType
}

func clampPercent(v float64) float64 {
	if v < 0 {
		return 0
	}
	if v > 100 {
		return 100
	}
	return v
}

// probeContextWindows reads the native catalog because model/list omits per-model window limits.
func probeContextWindows(parent context.Context, resolved platform.ResolvedExecutable, env []string, extraArgs string) map[string]domain.ContextWindowInfo {
	extra, err := agent.SplitArgs(extraArgs)
	if err != nil {
		return nil
	}
	ctx, cancel := context.WithTimeout(parent, 4*time.Second)
	defer cancel()
	args := append(append([]string(nil), resolved.PrefixArgs...), "debug", "models")
	cmd := exec.CommandContext(ctx, resolved.Path, append(args, extra...)...)
	cmd.WaitDelay = 2 * time.Second
	cmd.Env = env
	platform.Hide(cmd)
	output, err := cmd.Output()
	if err != nil {
		return nil
	}
	return parseContextWindows(output)
}

func parseContextWindows(raw []byte) map[string]domain.ContextWindowInfo {
	var catalog struct {
		Models []struct {
			Slug             string `json:"slug"`
			ContextWindow    int64  `json:"context_window"`
			MaxContextWindow int64  `json:"max_context_window"`
			EffectivePercent int64  `json:"effective_context_window_percent"`
		} `json:"models"`
	}
	if json.Unmarshal(raw, &catalog) != nil {
		return nil
	}
	windows := make(map[string]domain.ContextWindowInfo, len(catalog.Models))
	for _, model := range catalog.Models {
		slug := strings.ToLower(strings.TrimSpace(model.Slug))
		nominal := model.ContextWindow
		if nominal <= 0 {
			nominal = model.MaxContextWindow
		}
		if slug == "" || nominal <= 0 {
			continue
		}
		if model.MaxContextWindow > 0 {
			nominal = min(nominal, model.MaxContextWindow)
		}
		windows[slug] = domain.ContextWindowInfo{
			Default:          nominal,
			Max:              model.MaxContextWindow,
			EffectivePercent: model.EffectivePercent,
		}
	}
	return windows
}

// ConfigDefaults holds user-level defaults read from Codex app-server `config/read`.
type ConfigDefaults struct {
	Model         string
	Effort        domain.EffortLevel
	ServiceTier   domain.ServiceTier
	ContextWindow int64
}

// ParseModelListPage decodes one Codex app-server model/list result payload into
// live ModelInfo entries (filtering out hidden models) plus the pagination cursor.
func ParseModelListPage(raw json.RawMessage) ([]domain.ModelInfo, string, error) {
	var page struct {
		Data []struct {
			ID                        string `json:"id"`
			Model                     string `json:"model"`
			DisplayName               string `json:"displayName"`
			Description               string `json:"description"`
			Hidden                    bool   `json:"hidden"`
			IsDefault                 bool   `json:"isDefault"`
			DefaultReasoningEffort    string `json:"defaultReasoningEffort"`
			SupportedReasoningEfforts []struct {
				ReasoningEffort string `json:"reasoningEffort"`
			} `json:"supportedReasoningEfforts"`
			AdditionalSpeedTiers []string `json:"additionalSpeedTiers"`
			ServiceTiers         []struct {
				ID          string `json:"id"`
				Name        string `json:"name"`
				Description string `json:"description"`
			} `json:"serviceTiers"`
			DefaultServiceTier string `json:"defaultServiceTier"`
		} `json:"data"`
		NextCursor string `json:"nextCursor"`
	}
	if err := json.Unmarshal(raw, &page); err != nil {
		return nil, "", err
	}
	out := make([]domain.ModelInfo, 0, len(page.Data))
	seen := make(map[string]struct{}, len(page.Data))
	for _, item := range page.Data {
		if item.Hidden {
			continue
		}
		id := strings.TrimSpace(item.Model)
		if id == "" {
			id = strings.TrimSpace(item.ID)
		}
		if id == "" {
			continue
		}
		key := strings.ToLower(id)
		if _, dup := seen[key]; dup {
			continue
		}
		seen[key] = struct{}{}
		name := strings.TrimSpace(item.DisplayName)
		if name == "" {
			name = id
		}
		var efforts []domain.EffortLevel
		seenEff := make(map[domain.EffortLevel]struct{}, len(item.SupportedReasoningEfforts))
		for _, e := range item.SupportedReasoningEfforts {
			lvl := domain.NormalizeEffortLevel(domain.EffortLevel(e.ReasoningEffort))
			if lvl == domain.EffortDefault {
				continue
			}
			if _, ok := seenEff[lvl]; ok {
				continue
			}
			seenEff[lvl] = struct{}{}
			efforts = append(efforts, lvl)
		}

		// Parse real per-model speed tiers from serviceTiers (falling back to additionalSpeedTiers).
		var serviceTiers []domain.ServiceTierOption
		seenTiers := make(map[domain.ServiceTier]struct{}, 4)
		addTier := func(rawID, tierName, desc string) {
			t := domain.NormalizeServiceTier(domain.ServiceTier(rawID))
			if t == domain.TierDefault || t == domain.TierStandard {
				return
			}
			if _, ok := seenTiers[t]; ok {
				return
			}
			seenTiers[t] = struct{}{}
			if strings.TrimSpace(tierName) == "" {
				if t == domain.TierFast {
					tierName = "Fast"
				} else if t == domain.TierUltrafast {
					tierName = "Ultrafast"
				}
			}
			serviceTiers = append(serviceTiers, domain.ServiceTierOption{
				Tier:        t,
				Name:        strings.TrimSpace(tierName),
				Description: strings.TrimSpace(desc),
			})
		}
		if len(item.ServiceTiers) > 0 {
			for _, st := range item.ServiceTiers {
				addTier(st.ID, st.Name, st.Description)
			}
		} else {
			for _, rawTier := range item.AdditionalSpeedTiers {
				addTier(rawTier, "", "")
			}
		}
		if len(serviceTiers) > 0 {
			serviceTiers = append([]domain.ServiceTierOption{{
				Tier: domain.TierStandard,
				Name: "Standard",
			}}, serviceTiers...)
		}

		defTier := domain.TierStandard
		if normDef := domain.NormalizeServiceTier(domain.ServiceTier(item.DefaultServiceTier)); normDef != domain.TierDefault {
			for _, st := range serviceTiers {
				if st.Tier == normDef {
					defTier = normDef
					break
				}
			}
		}

		out = append(out, domain.ModelInfo{
			ID:                 id,
			Name:               name,
			Description:        strings.TrimSpace(item.Description),
			IsDefault:          item.IsDefault,
			Efforts:            efforts,
			DefaultEffort:      domain.NormalizeEffortLevel(domain.EffortLevel(item.DefaultReasoningEffort)),
			ServiceTiers:       serviceTiers,
			DefaultServiceTier: defTier,
		})
	}
	return out, strings.TrimSpace(page.NextCursor), nil
}

// ApplyConfigDefaults overlays user-configured Codex CLI defaults (from `config/read`)
// onto the discovered model catalog whenever each model supports the configured value.
func ApplyConfigDefaults(models []domain.ModelInfo, cfg ConfigDefaults) []domain.ModelInfo {
	if len(models) == 0 {
		return models
	}
	out := make([]domain.ModelInfo, len(models))
	copy(out, models)

	if cfgModel := strings.TrimSpace(cfg.Model); cfgModel != "" {
		matchedIdx := -1
		for i := range out {
			if out[i].MatchesID(cfgModel) {
				matchedIdx = i
				break
			}
		}
		if matchedIdx >= 0 {
			for i := range out {
				out[i].IsDefault = (i == matchedIdx)
			}
		}
	}

	for i := range out {
		if cfg.ContextWindow > 0 && out[i].ContextWindow != nil {
			window := *out[i].ContextWindow
			window.Default = cfg.ContextWindow
			if window.Max > 0 {
				window.Default = min(window.Default, window.Max)
			}
			out[i].ContextWindow = &window
		}
		if cfg.Effort != domain.EffortDefault && out[i].SupportsEffort(cfg.Effort) {
			out[i].DefaultEffort = cfg.Effort
		}
		if cfg.ServiceTier != domain.TierDefault && out[i].SupportsServiceTier(cfg.ServiceTier) {
			out[i].DefaultServiceTier = cfg.ServiceTier
		}
	}
	return out
}

func readConfigDefaults(ctx context.Context, r *rpc) (ConfigDefaults, bool) {
	var resp struct {
		Config struct {
			Model                string `json:"model"`
			ModelReasoningEffort string `json:"model_reasoning_effort"`
			ServiceTier          string `json:"service_tier"`
			ContextWindow        int64  `json:"model_context_window"`
		} `json:"config"`
	}
	if err := r.call(ctx, "config/read", map[string]any{"includeLayers": false}, &resp); err != nil {
		return ConfigDefaults{}, false
	}
	return ConfigDefaults{
		Model:         strings.TrimSpace(resp.Config.Model),
		Effort:        domain.NormalizeEffortLevel(domain.EffortLevel(resp.Config.ModelReasoningEffort)),
		ServiceTier:   domain.NormalizeServiceTier(domain.ServiceTier(resp.Config.ServiceTier)),
		ContextWindow: resp.Config.ContextWindow,
	}, true
}

func codexEnv(extra []domain.EnvVar) []string {
	env := agent.BuildEnv(os.Environ(), []string{"CODEX_THREAD_ID", "CODEX_SQLITE_HOME", agent.ToolTokenEnv}, extra)
	// Preserve a desktop originator so Codex app-server's startup refresh keeps full
	// desktop models in Kephal's isolated CODEX_HOME, and default Python tools to UTF-8.
	defaults := []struct{ key, val string }{
		{"CODEX_INTERNAL_ORIGINATOR_OVERRIDE", "Kephal"},
		{"PYTHONUTF8", "1"},
		{"PYTHONIOENCODING", "utf-8"},
	}
	for _, d := range defaults {
		found := false
		for _, kv := range env {
			name, _, _ := strings.Cut(kv, "=")
			if strings.EqualFold(name, d.key) {
				found = true
				break
			}
		}
		if !found {
			env = append(env, d.key+"="+d.val)
		}
	}
	return env
}

// prepareCodexProbeHome builds a strictly 0-intrusion CODEX_HOME inside Kephal's
// data directory (or a cleaned-up temp dir when DataDir is unset) reusing ONLY
// the user's login file (~/.codex/auth.json) so probes never write SQLite DBs,
// global state, or models_cache.json into ~/.codex.
func prepareCodexProbeHome(ctx context.Context, cfgEnv []domain.EnvVar) ([]domain.EnvVar, func()) {
	for _, kv := range cfgEnv {
		if strings.EqualFold(strings.TrimSpace(kv.Key), "CODEX_HOME") && strings.TrimSpace(kv.Value) != "" {
			return nil, func() {}
		}
	}
	var probeHome string
	cleanup := func() {}
	if dataDir := agent.DataDirFromContext(ctx); dataDir != "" {
		probeHome = filepath.Join(dataDir, "runtime-profiles", "codex", "probe")
		if err := os.MkdirAll(probeHome, 0o700); err != nil {
			return nil, cleanup
		}
	} else {
		tmp, err := os.MkdirTemp("", "kephal-codex-probe-*")
		if err != nil {
			return nil, cleanup
		}
		probeHome = tmp
		cleanup = func() { _ = os.RemoveAll(tmp) }
	}
	cfgPath := filepath.Join(probeHome, "config.toml")
	minimalTOML := []byte("# Managed by Kephal probe isolation.\n\n[features]\napps = false\nplugins = false\nhooks = false\n")
	if cur, err := os.ReadFile(cfgPath); err != nil || string(cur) != string(minimalTOML) {
		_ = os.WriteFile(cfgPath, minimalTOML, 0o600)
	}
	if home, err := os.UserHomeDir(); err == nil && strings.TrimSpace(home) != "" {
		authSrc := filepath.Join(home, ".codex", "auth.json")
		authDst := filepath.Join(probeHome, "auth.json")
		if _, err := os.Lstat(authSrc); err == nil {
			_ = os.Remove(authDst)
			if serr := os.Symlink(authSrc, authDst); serr != nil {
				if raw, rerr := os.ReadFile(authSrc); rerr == nil {
					_ = os.WriteFile(authDst, raw, 0o600)
				}
			}
		}
	}
	return []domain.EnvVar{{Key: "CODEX_HOME", Value: probeHome}}, cleanup
}

// readHostCodexConfigDefaults inspects top-level model/effort/tier keys from
// ~/.codex/config.toml strictly read-only so isolated probes preserve the user's
// default model selection without writing a single byte to ~/.codex.
func readHostCodexConfigDefaults() (ConfigDefaults, bool) {
	home, err := os.UserHomeDir()
	if err != nil || strings.TrimSpace(home) == "" {
		return ConfigDefaults{}, false
	}
	raw, err := os.ReadFile(filepath.Join(home, ".codex", "config.toml"))
	if err != nil {
		return ConfigDefaults{}, false
	}
	var def ConfigDefaults
	inTable := false
	for _, line := range strings.Split(string(raw), "\n") {
		s := strings.TrimSpace(line)
		if s == "" || strings.HasPrefix(s, "#") {
			continue
		}
		if strings.HasPrefix(s, "[") {
			inTable = true
			continue
		}
		if inTable {
			continue
		}
		k, v, ok := strings.Cut(s, "=")
		if !ok {
			continue
		}
		if idx := strings.Index(v, "#"); idx >= 0 {
			v = v[:idx]
		}
		key := strings.TrimSpace(k)
		val := strings.Trim(strings.TrimSpace(v), `"'`)
		switch key {
		case "model":
			def.Model = val
		case "model_reasoning_effort":
			def.Effort = domain.NormalizeEffortLevel(domain.EffortLevel(val))
		case "service_tier":
			def.ServiceTier = domain.NormalizeServiceTier(domain.ServiceTier(val))
		}
	}
	return def, def.Model != "" || def.Effort != domain.EffortDefault || def.ServiceTier != domain.TierDefault
}

func listModels(ctx context.Context, r *rpc) []domain.ModelInfo {
	var all []domain.ModelInfo
	seen := make(map[string]struct{})
	cursor := ""
	for range 5 {
		params := map[string]any{}
		if cursor != "" {
			params["cursor"] = cursor
		}
		var raw json.RawMessage
		if err := r.call(ctx, "model/list", params, &raw); err != nil {
			break
		}
		pageModels, nextCursor, err := ParseModelListPage(raw)
		if err != nil {
			break
		}
		for _, m := range pageModels {
			key := strings.ToLower(m.ID)
			if _, dup := seen[key]; dup {
				continue
			}
			seen[key] = struct{}{}
			all = append(all, m)
		}
		if nextCursor == "" || nextCursor == cursor {
			break
		}
		cursor = nextCursor
	}
	return all
}

// ParseSkillsList decodes a Codex app-server `skills/list` result payload into
// Kephal AgentCommand skill entries.
func ParseSkillsList(raw json.RawMessage) []domain.AgentCommand {
	var resp struct {
		Data []struct {
			Cwd    string `json:"cwd"`
			Skills []struct {
				Name             string  `json:"name"`
				Description      string  `json:"description"`
				ShortDescription string  `json:"shortDescription"`
				Path             string  `json:"path"`
				Scope            string  `json:"scope"`
				Enabled          *bool   `json:"enabled"`
				PluginID         *string `json:"pluginId"`
				Interface        *struct {
					DisplayName      string `json:"displayName"`
					ShortDescription string `json:"shortDescription"`
				} `json:"interface"`
			} `json:"skills"`
		} `json:"data"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil {
		return nil
	}
	var out []domain.AgentCommand
	for _, entry := range resp.Data {
		for _, sk := range entry.Skills {
			if sk.Enabled != nil && !*sk.Enabled {
				continue
			}
			name := strings.TrimSpace(sk.Name)
			if name == "" {
				continue
			}
			scope := strings.ToLower(strings.TrimSpace(sk.Scope))
			switch scope {
			case "repo":
				scope = "project"
			case "admin":
				scope = "system"
			case "":
				scope = "user"
			}
			if sk.PluginID != nil && strings.TrimSpace(*sk.PluginID) != "" && scope != "project" {
				scope = "plugin"
			}
			displayName := ""
			desc := ""
			if sk.Interface != nil {
				displayName = strings.TrimSpace(sk.Interface.DisplayName)
				desc = strings.TrimSpace(sk.Interface.ShortDescription)
			}
			if desc == "" {
				desc = strings.TrimSpace(sk.ShortDescription)
			}
			if desc == "" {
				desc = strings.TrimSpace(sk.Description)
			}
			skillPath := strings.TrimSpace(sk.Path)
			if skillPath != "" {
				skillPath = platform.CanonicalPath(skillPath)
			}
			out = append(out, domain.AgentCommand{
				Name:        name,
				DisplayName: displayName,
				Description: desc,
				Kind:        domain.CommandKindSkill,
				Scope:       scope,
				Path:        skillPath,
				Source:      "codex",
			})
		}
	}
	return out
}

func listSkills(ctx context.Context, r *rpc) []domain.AgentCommand {
	callCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	var raw json.RawMessage
	if err := r.call(callCtx, "skills/list", map[string]any{}, &raw); err != nil {
		return nil
	}
	return ParseSkillsList(raw)
}

func codexAttachmentInputs(body string, attachments []domain.Attachment) (string, []map[string]any) {
	var imageInputs []map[string]any
	var files []domain.Attachment
	for _, att := range attachments {
		path := strings.TrimSpace(att.Path)
		if path == "" {
			continue
		}
		if att.ImageMIME() != "" {
			imageInputs = append(imageInputs, map[string]any{"type": "localImage", "path": path})
		} else {
			files = append(files, att)
		}
	}
	return agent.AppendAttachmentPaths(body, files), imageInputs
}

func buildCodexTurnInputs(worktree, input string, attachments []domain.Attachment, skills []domain.SkillInvocation, catalog []domain.AgentCommand) []map[string]any {
	body := input
	if expanded, ok := agent.ExpandCodexPromptCommand(worktree, body); ok {
		body = expanded
	} else if expanded, ok := agent.ExpandCodexBuiltinCommand(body); ok {
		body = expanded
	}

	body, imageInputs := codexAttachmentInputs(body, attachments)

	inlineMentions := agent.ExtractInlineSkillMentions(body)
	needCatalog := len(inlineMentions) > 0
	if !needCatalog {
		for _, sk := range skills {
			if strings.TrimSpace(sk.Path) == "" && strings.TrimSpace(sk.Name) != "" {
				needCatalog = true
				break
			}
		}
	}
	skillByName := make(map[string]domain.AgentCommand)
	if needCatalog {
		if len(catalog) == 0 {
			catalog = agent.DiscoverRuntimeCommands("codex", worktree, nil)
		}
		for _, item := range catalog {
			if item.Kind == domain.CommandKindSkill && item.Path != "" {
				skillByName[strings.ToLower(item.Name)] = item
			}
		}
	}

	var skillInputs []map[string]any
	var unresolvedSkills []string
	seenSkill := make(map[string]struct{})
	addSkill := func(name, path string) {
		name = strings.TrimLeft(strings.TrimSpace(name), "/$")
		path = strings.TrimSpace(path)
		if name == "" {
			return
		}
		if path == "" {
			if matched, ok := skillByName[strings.ToLower(name)]; ok {
				name = matched.Name
				path = matched.Path
			}
		}
		key := strings.ToLower(name)
		if _, dup := seenSkill[key]; dup {
			return
		}
		seenSkill[key] = struct{}{}
		if path != "" {
			skillInputs = append(skillInputs, map[string]any{
				"type": "skill",
				"name": name,
				"path": path,
			})
		} else {
			unresolvedSkills = append(unresolvedSkills, name)
		}
	}
	for _, sk := range skills {
		addSkill(sk.Name, sk.Path)
	}
	for _, mention := range inlineMentions {
		if matched, ok := skillByName[strings.ToLower(mention)]; ok {
			addSkill(matched.Name, matched.Path)
		}
	}
	if len(unresolvedSkills) > 0 {
		prefix := "Use skill(s): $" + strings.Join(unresolvedSkills, ", $")
		if strings.TrimSpace(body) == "" {
			body = prefix
		} else {
			body = prefix + "\n\n" + body
		}
	}
	if strings.TrimSpace(body) == "" {
		if len(skillInputs) > 0 {
			body = "Apply the selected skill(s) to this workspace."
		} else if len(imageInputs) > 0 {
			body = "Please inspect the attached image(s)."
		}
	}

	turnInputs := make([]map[string]any, 0, 1+len(imageInputs)+len(skillInputs))
	if strings.TrimSpace(body) != "" {
		turnInputs = append(turnInputs, map[string]any{"type": "text", "text": body})
	}
	turnInputs = append(turnInputs, imageInputs...)
	turnInputs = append(turnInputs, skillInputs...)
	return turnInputs
}

func buildCodexExecEnv(cfg domain.RuntimeConfig, tool *agent.ToolAccess) []string {
	env := codexEnv(cfg.Env)
	if tool != nil {
		if tool.Token != "" {
			env = append(env, agent.ToolTokenEnv+"="+tool.Token)
		}
		if tool.ThreadID != "" {
			env = append(env, agent.ThreadIDEnv+"="+tool.ThreadID)
		}
	}
	return env
}

func openWithEnv(ctx context.Context, resolved platform.ResolvedExecutable, cwd string, args []string, env []string) (*stdio.Process, error) {
	return openSandboxed(ctx, nil, resolved, cwd, args, env)
}

func openSandboxed(ctx context.Context, sb *sandbox.Policy, resolved platform.ResolvedExecutable, cwd string, args []string, env []string) (*stdio.Process, error) {
	fullArgs := make([]string, 0, len(resolved.PrefixArgs)+len(args))
	fullArgs = append(fullArgs, resolved.PrefixArgs...)
	fullArgs = append(fullArgs, args...)
	return stdio.OpenSandboxed(ctx, sb, resolved.Path, cwd, fullArgs, env)
}

func open(ctx context.Context, resolved platform.ResolvedExecutable, cwd string, args []string, cfg domain.RuntimeConfig, tool *agent.ToolAccess) (*stdio.Process, error) {
	return openWithEnv(ctx, resolved, cwd, args, buildCodexExecEnv(cfg, tool))
}

func initialize(ctx context.Context, r *rpc) error {
	err := r.call(ctx, "initialize", map[string]any{
		"clientInfo": map[string]string{
			"name": "kephal", "title": "kephal", "version": "0.1.0",
		},
		"capabilities": map[string]any{
			"experimentalApi": true,
		},
	}, nil)
	if err != nil {
		return err
	}
	return r.notify("initialized")
}

type turn struct {
	ID, Status string
	Error      *struct{ Message string }
}

func (a Adapter) Execute(ctx context.Context, spec agent.Spec, sink agent.Sink, controls <-chan agent.Control) agent.Outcome {
	resolved, err := a.resolve(spec.Config)
	if err != nil {
		return fail(err)
	}
	args, params, err := BuildArgsWithProviders(spec.Thread, spec.Config, spec.Tools, spec.ModelProviders)
	if err != nil {
		return fail(err)
	}
	// Preserve Kephal's qualified `<providerID>/<modelID>` label in Bound() when executing a
	// custom provider model so multi-provider threads keep their exact provider routing across turns.
	selectedModel := strings.TrimSpace(spec.Thread.Model)
	if selectedModel == "" {
		selectedModel = strings.TrimSpace(spec.Config.Model)
	}
	customBoundModel := ""
	if prov, entry, ok := domain.ResolveCustomModel(spec.ModelProviders, "codex", selectedModel); ok {
		customBoundModel = domain.CustomModelQualifiedID(prov.ID, entry.ID)
	}
	cfgForEnv := spec.Config
	applyProfile := spec.Profile != nil && (len(spec.Profile.ExtraArgs) > 0 || len(spec.Profile.Env) > 0)
	if applyProfile {
		if len(spec.Profile.ExtraArgs) > 0 {
			args = append(args, spec.Profile.ExtraArgs...)
		}
		if len(spec.Profile.Env) > 0 {
			cfgForEnv.Env = append(append([]domain.EnvVar(nil), spec.Config.Env...), spec.Profile.Env...)
		}
	}
	env := buildCodexExecEnv(cfgForEnv, spec.Tools)
	usePool := a.pool != nil && spec.Thread.ID != ""
	launchSig := codexLaunchSig(resolved, spec.Thread.Worktree, args, env)
	if applyProfile && spec.Profile.Hash != "" {
		launchSig = domain.Digest([]byte(launchSig + "\x00" + spec.Profile.Hash))
	}
	threadSig := codexThreadSig(params)

	releaseServer := func(srv *codexServer, keep bool) {
		if srv == nil {
			return
		}
		if usePool {
			a.pool.release(srv, keep)
			return
		}
		srv.close()
	}

	isCompact := strings.EqualFold(strings.TrimSpace(spec.Run.Input), "/compact") &&
		len(spec.Run.Attachments) == 0 && len(spec.Run.Skills) == 0

	var (
		srv         *codexServer
		boundID     string
		boundModel  string
		turnID      string
		turnStarted time.Time
		compactOnly bool
	)

	for attempt := 0; attempt < 2; attempt++ {
		reused := false
		if attempt == 0 && usePool {
			if warm := a.pool.acquire(spec.Thread.ID, launchSig); warm != nil {
				srv = warm
				reused = true
			}
		}
		if srv == nil {
			var life context.Context
			var closeLife context.CancelFunc
			if usePool {
				// Pooled app-servers outlive individual turn contexts; cleanup is
				// governed by idle TTL, LRU eviction, EvictThread, and Close().
				life, closeLife = context.WithCancel(context.Background())
			} else {
				life, closeLife = context.WithCancel(ctx)
			}
			p, err := openSandboxed(life, spec.Sandbox, resolved, spec.Thread.Worktree, args, env)
			if err != nil {
				closeLife()
				return fail(err)
			}
			r := connect(life, p)
			initCtx, cancelInit := context.WithTimeout(ctx, codexInitTimeout)
			err = initialize(initCtx, r)
			cancelInit()
			if err != nil {
				closeLife()
				p.Close()
				if ctx.Err() != nil {
					return stoppedOnShutdown()
				}
				return fail(wrapCodexRPCErr("initialize", err))
			}
			srv = &codexServer{
				threadKey: spec.Thread.ID,
				launchSig: launchSig,
				proc:      p,
				rpc:       r,
				life:      life,
				closeLife: closeLife,
			}
			if usePool {
				a.pool.register(srv)
			}
		}

		r := srv.rpc
		boundSent := false
		if reused && spec.Thread.ProviderID != "" && srv.loadedThreadID == spec.Thread.ProviderID && srv.loadedThreadSig == threadSig {
			boundID = srv.loadedThreadID
			boundModel = srv.loadedModel
			if customBoundModel != "" {
				boundModel = customBoundModel
			} else if model, ok := params["model"].(string); ok && model != "" {
				boundModel = model
			}
		} else {
			method := "thread/start"
			if spec.Thread.ProviderID != "" {
				method = "thread/resume"
			}
			var thread struct {
				Thread struct{ ID string }
				Model  string
			}
			boot, cancelBoot := context.WithTimeout(ctx, codexBootRPCTimeout)
			err := r.call(boot, method, params, &thread)
			cancelBoot()
			if err != nil {
				releaseServer(srv, false)
				srv = nil
				if ctx.Err() != nil {
					return stoppedOnShutdown()
				}
				var rejected *rpcError
				if reused && attempt == 0 && !errors.As(err, &rejected) {
					continue
				}
				return fail(wrapCodexRPCErr(method, err))
			}
			if thread.Thread.ID == "" || (spec.Thread.ProviderID != "" && spec.Thread.ProviderID != thread.Thread.ID) {
				releaseServer(srv, false)
				return fail(errors.New("Codex did not return the expected session ID"))
			}
			srv.loadedThreadID = thread.Thread.ID
			srv.loadedThreadSig = threadSig
			srv.loadedModel = thread.Model
			boundID = thread.Thread.ID
			boundModel = thread.Model
			if customBoundModel != "" {
				boundModel = customBoundModel
				srv.loadedModel = customBoundModel
			}
			if !reused {
				if err := sink.Bound(boundID, boundModel); err != nil {
					releaseServer(srv, false)
					if ctx.Err() != nil {
						return stoppedOnShutdown()
					}
					return fail(err)
				}
				boundSent = true
			}
		}

		select {
		case <-ctx.Done():
			releaseServer(srv, false)
			return stoppedOnShutdown()
		case control, ok := <-controls:
			if !ok {
				controls = nil
			}
			if control.Kind == "cancel" {
				releaseServer(srv, false)
				return agent.Result(domain.Cancelled, "Cancelled before the user message reached Codex.")
			}
		default:
		}

		if isCompact {
			if spec.Thread.ProviderID == "" {
				if !boundSent {
					if err := sink.Bound(boundID, boundModel); err != nil {
						releaseServer(srv, false)
						if ctx.Err() != nil {
							return stoppedOnShutdown()
						}
						return fail(err)
					}
				}
				if err := sink.Started("compact-noop"); err != nil {
					releaseServer(srv, false)
					return fail(err)
				}
				_ = sink.Update(agent.Update{
					ID:     "compact-noop",
					Kind:   "assistant",
					Title:  "Codex",
					Text:   "No conversation history to compact yet.",
					Status: "completed",
				})
				releaseServer(srv, usePool && ctx.Err() == nil && srv.rpc.alive())
				return agent.Result(domain.Completed, "")
			}
			turnStarted = time.Now()
			boot, cancelBoot := context.WithTimeout(ctx, codexBootRPCTimeout)
			err := r.call(boot, "thread/compact/start", map[string]any{"threadId": boundID}, nil)
			cancelBoot()
			if err != nil {
				releaseServer(srv, false)
				srv = nil
				if ctx.Err() != nil {
					return stoppedOnShutdown()
				}
				var rejected *rpcError
				if reused && attempt == 0 && !errors.As(err, &rejected) {
					continue
				}
				return fail(wrapCodexRPCErr("thread/compact/start", err))
			}
			if !boundSent {
				if err := sink.Bound(boundID, boundModel); err != nil {
					releaseServer(srv, false)
					if ctx.Err() != nil {
						return stoppedOnShutdown()
					}
					return fail(err)
				}
			}
			if err := sink.Started("compact"); err != nil {
				releaseServer(srv, false)
				if ctx.Err() != nil {
					return stoppedOnShutdown()
				}
				return fail(err)
			}
			compactOnly = true
			turnID = ""
			break
		}

		turnInputs := buildCodexTurnInputs(spec.Thread.Worktree, spec.Run.Input, spec.Run.Attachments, spec.Run.Skills, nil)
		turnParams := map[string]any{
			"threadId": boundID, "clientUserMessageId": spec.Run.ID,
			"input": turnInputs,
		}
		if model, ok := params["model"].(string); ok && model != "" {
			turnParams["model"] = model
		}
		if effort := domain.EffectiveEffort(spec.Thread.Effort, spec.Config.Effort); effort != "" {
			turnParams["effort"] = string(effort)
		}
		if !hasExplicitReasoningSummary(spec.Config.ExtraArgs) {
			turnParams["summary"] = "detailed"
		}
		if wireTier, explicit := params["serviceTier"]; explicit {
			turnParams["serviceTier"] = wireTier
			if wireTier == nil && spec.Thread.ProviderID != "" {
				turnParams["serviceTierForTurn"] = "default"
			}
		} else if spec.Thread.ProviderID != "" {
			// Explicitly reset resumed thread turns to standard speed per Codex app-server TurnStartParams.
			turnParams["serviceTierForTurn"] = "default"
		}
		turnStarted = time.Now()
		var started struct{ Turn turn }
		boot, cancelBoot := context.WithTimeout(ctx, codexBootRPCTimeout)
		err := r.call(boot, "turn/start", turnParams, &started)
		cancelBoot()
		if err != nil {
			releaseServer(srv, false)
			srv = nil
			if ctx.Err() != nil {
				return stoppedOnShutdown()
			}
			var rejected *rpcError
			if reused && attempt == 0 && !errors.As(err, &rejected) {
				continue
			}
			if errors.As(err, &rejected) {
				return fail(err)
			}
			return fail(fmt.Errorf("turn/start confirmation was lost: %w", err))
		}
		if started.Turn.ID == "" {
			releaseServer(srv, false)
			return fail(errors.New("Codex accepted the request without a turn ID"))
		}
		if boundModel != "" {
			srv.loadedModel = boundModel
		}
		if !boundSent {
			if err := sink.Bound(boundID, boundModel); err != nil {
				releaseServer(srv, false)
				if ctx.Err() != nil {
					return stoppedOnShutdown()
				}
				return fail(err)
			}
		}
		if err := sink.Started(started.Turn.ID); err != nil {
			releaseServer(srv, false)
			if ctx.Err() != nil {
				return stoppedOnShutdown()
			}
			return fail(err)
		}
		turnID = started.Turn.ID
		break
	}

	speedTier := string(domain.EffectiveServiceTier(spec.Thread.ServiceTier, spec.Config.ServiceTier))
	if compactOnly {
		speedTier = ""
	}
	rn := &run{
		worktree: spec.Thread.Worktree, rpc: srv.rpc, thread: boundID, turn: turnID, compactOnly: compactOnly, sink: sink,
		pending:   make(map[string]pendingApproval),
		subagents: make(map[string]*subAgentState),
		speed:     agent.NewSpeedTracker(turnStarted, speedTier),
	}
	outcome, cleanCompleted := rn.stream(ctx, controls)
	keep := usePool && cleanCompleted && outcome.State == domain.Completed && !rn.cancelling && ctx.Err() == nil && len(rn.pending) == 0 && srv.rpc.alive()
	releaseServer(srv, keep)
	return outcome
}

func wrapCodexRPCErr(method string, err error) error {
	if err == nil {
		return nil
	}
	var rejected *rpcError
	if errors.As(err, &rejected) {
		return err
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return fmt.Errorf("Codex %s timed out: %w", method, err)
	}
	return fmt.Errorf("Codex %s failed: %w", method, err)
}

func fail(err error) agent.Outcome {
	if err == nil {
		return agent.Result(domain.Failed, "Codex exited before completing the turn.")
	}
	return agent.Result(domain.Failed, err.Error())
}

func stoppedOnShutdown() agent.Outcome {
	return agent.Result(domain.Interrupted, "Stopped when the application closed.")
}

func unknown(err error) agent.Outcome { return fail(err) }

type pendingApproval struct {
	wireID           json.RawMessage
	method           string
	itemID           string
	expires          time.Time
	canAccept        bool
	canAcceptSession bool
	nonBlocking      bool
	answered         bool
	permissions      json.RawMessage
	questions        json.RawMessage
}

type run struct {
	worktree string
	*rpc
	thread, turn string
	compactOnly  bool
	sink         agent.Sink
	pending      map[string]pendingApproval
	subagents    map[string]*subAgentState
	openRetries  []agent.Update
	cancelling   bool
	speed        *agent.SpeedTracker
}

func (r *run) stream(ctx context.Context, controls <-chan agent.Control) (agent.Outcome, bool) {
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	type pendingSteer struct {
		entryID  string
		deadline time.Time
	}
	steers := make(map[string]pendingSteer)
	updateSteer := func(entryID, status string) error {
		return r.sink.Update(agent.Update{ID: entryID, Kind: "steer", Status: status})
	}
	defer func() {
		for id, steer := range steers {
			r.forgetRequest(id)
			_ = updateSteer(steer.entryID, "unknown")
		}
	}()
	var stopAfter <-chan time.Time
	for {
		select {
		case <-ctx.Done():
			return agent.StoppedOutcome(ctx), false
		case <-stopAfter:
			r.p.Kill()
			return agent.Result(domain.Interrupted, "Stopped after waiting for Codex to interrupt."), false
		case control, ok := <-controls:
			if !ok {
				controls = nil
				continue
			}
			switch control.Kind {
			case "steer":
				status := "declined"
				if !r.cancelling {
					inputs := buildCodexTurnInputs(r.worktree, control.Text, control.Attachments, control.Skills, nil)
					id, err := r.sendRequest(ctx, "turn/steer", map[string]any{
						"threadId": r.thread, "expectedTurnId": r.turn, "clientUserMessageId": control.ID,
						"input": inputs,
					}, nil)
					if err == nil {
						steers[id] = pendingSteer{entryID: control.ID, deadline: time.Now().Add(6 * time.Second)}
						continue
					}
					status = "unknown"
				}
				if err := updateSteer(control.ID, status); err != nil {
					return unknown(err), false
				}
			case "cancel":
				if r.cancelling {
					continue
				}
				r.cancelling = true
				for id, p := range r.pending {
					if !p.answered && !p.nonBlocking {
						_ = r.respondApproval(p, "decline")
						_ = r.sink.ApprovalResolved(id, "expired")
						delete(r.pending, id)
					}
				}
				if r.turn != "" {
					callCtx, cancel := context.WithTimeout(ctx, 4*time.Second)
					err := r.call(callCtx, "turn/interrupt", map[string]string{"threadId": r.thread, "turnId": r.turn}, nil)
					cancel()
					if err != nil {
						_ = r.sink.Update(agent.Update{ID: "interrupt", Kind: "diagnostic", Title: "Interrupt", Text: err.Error()})
					}
				}
				stopAfter = time.After(8 * time.Second)
			case "approval":
				p, ok := r.pending[control.ID]
				if !ok || r.cancelling || !time.Now().Before(p.expires) {
					continue
				}
				if err := r.respondApproval(p, control.Decision); err != nil {
					return unknown(err), false
				}
				// Keep the wire identity until the provider explicitly resolves
				// the request or the run becomes terminal.
				p.expires = time.Time{}
				p.answered = true
				r.pending[control.ID] = p
			}
		case now := <-ticker.C:
			for id, steer := range steers {
				if !now.Before(steer.deadline) {
					r.forgetRequest(id)
					delete(steers, id)
					if err := updateSteer(steer.entryID, "unknown"); err != nil {
						return unknown(err), false
					}
				}
			}
			for id, approval := range r.pending {
				if !approval.expires.IsZero() && !now.Before(approval.expires) {
					if err := r.respondApproval(approval, "decline"); err != nil {
						return unknown(err), false
					}
					if err := r.sink.ApprovalResolved(id, "expired"); err != nil {
						return unknown(err), false
					}
					delete(r.pending, id)
				}
			}
		case msg, ok := <-r.inbox:
			if !ok {
				<-r.done
				if ctx.Err() != nil {
					return agent.StoppedOutcome(ctx), false
				}
				if r.cancelling {
					return agent.Result(domain.Interrupted, "Codex confirmed interruption."), false
				}
				return fail(r.readErr), false
			}
			if msg.Method == "" {
				// An RPC reply settles only the steering entry. The turn keeps receiving events.
				if steer, ok := steers[string(msg.ID)]; ok {
					delete(steers, string(msg.ID))
					status := "acknowledged"
					if msg.Error != nil {
						status = "declined"
					}
					if err := updateSteer(steer.entryID, status); err != nil {
						return unknown(err), false
					}
				}
				continue
			}
			outcome, err := r.handle(ctx, msg)
			if err != nil {
				return unknown(err), false
			}
			if outcome != nil {
				return *outcome, true
			}
		}
	}
}

// PermissionPolicy maps a Kephal permission mode to Codex's approval policy and
// sandbox mode. Shared by the app-server adapter and interactive CLI terminal tabs.
func PermissionPolicy(mode domain.PermissionMode) (approval, sandbox string) {
	switch domain.NormalizePermissionMode(mode) {
	case domain.ModeFullAccess:
		return "never", "danger-full-access"
	case domain.ModeAuto, domain.ModeAutoAcceptEdits:
		return "on-request", "workspace-write"
	default: // ModeApprovalRequired
		return "untrusted", "read-only"
	}
}

// PermissionConfigArgs renders PermissionPolicy as `codex -c` overrides.
func PermissionConfigArgs(mode domain.PermissionMode) []string {
	approval, sandbox := PermissionPolicy(mode)
	return []string{"-c", "approval_policy=" + approval, "-c", "sandbox_mode=" + sandbox}
}
