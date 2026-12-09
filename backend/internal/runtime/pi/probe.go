package pi

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
)

const (
	piVersionTimeout = 6 * time.Second
	piProbeTimeout   = 14 * time.Second
)

var piProviderEnvHints = []struct {
	envKey   string
	provider string
}{
	{"ANTHROPIC_API_KEY", "anthropic"},
	{"ANTHROPIC_AUTH_TOKEN", "anthropic"},
	{"OPENAI_API_KEY", "openai"},
	{"GEMINI_API_KEY", "google"},
	{"GOOGLE_API_KEY", "google"},
	{"OPENROUTER_API_KEY", "openrouter"},
	{"XAI_API_KEY", "xai"},
	{"GROQ_API_KEY", "groq"},
	{"MISTRAL_API_KEY", "mistral"},
	{"DEEPSEEK_API_KEY", "deepseek"},
	{"CEREBRAS_API_KEY", "cerebras"},
	{"COPILOT_GITHUB_TOKEN", "github-copilot"},
	{"GH_TOKEN", "github-copilot"},
	{"AZURE_OPENAI_API_KEY", "azure-openai-responses"},
	{"AWS_ACCESS_KEY_ID", "amazon-bedrock"},
	{"AWS_BEARER_TOKEN_BEDROCK", "amazon-bedrock"},
	{"GOOGLE_CLOUD_PROJECT", "google-vertex"},
	{"KIMI_API_KEY", "kimi-coding"},
	{"MINIMAX_API_KEY", "minimax"},
	{"OPENCODE_API_KEY", "opencode"},
}

func (a *Adapter) Probe(ctx context.Context) agent.Info {
	return a.ProbeWith(ctx, domain.RuntimeConfig{})
}

func (a *Adapter) ProbeWith(ctx context.Context, cfg domain.RuntimeConfig) agent.Info {
	cmdName := a.commandName(cfg)
	info := agent.Info{
		Name: "pi",
		Path: cmdName,
		Capabilities: map[string]agent.Capability{
			"stream":        {State: "supported", Reason: "Pi headless JSONL RPC streaming"},
			"thinking":      {State: "supported", Reason: "Thinking deltas and set_thinking_level RPC"},
			"steer":         {State: "supported", Reason: "Native mid-turn steer RPC command"},
			"approvals":     {State: "supported", Reason: "Extension UI confirm/select/input dialogs"},
			"multiProvider": {State: "supported", Reason: "Multi-provider model catalog via pi-ai"},
		},
	}

	resolved, err := platform.ResolveExecutable(cmdName)
	if err != nil {
		info.Diagnostic = err.Error()
		return info
	}
	info.Path = resolved.DisplayPath
	info.Available = true

	baseEnv := piEnv(cfg.Env)

	// 1. Version probe (`pi --version`).
	verCtx, verCancel := context.WithTimeout(ctx, piVersionTimeout)
	verOut, verErr := runPiCommand(verCtx, resolved, "", []string{"--version"}, baseEnv)
	verCancel()
	if verErr != nil && len(bytes.TrimSpace(verOut)) == 0 {
		info.Diagnostic = verErr.Error()
	} else {
		info.Version = parsePiVersion(string(verOut))
	}
	if info.Version != "" {
		if latest, update := agent.CheckLatestVersion(ctx, "pi", info.Version); latest != "" {
			info.LatestVersion = latest
			info.UpdateAvailable = update
		}
	}

	// 2. Stage strictly isolated probe agent-dir (bridging Codex auth/models + custom providers).
	bridgeCfg, hasBridge := agent.PiBridgeConfigFromContext(ctx)
	if !hasBridge {
		bridgeCfg.BridgeCodexToPi = true
	}
	probeAgentDir, cleanup := preparePiProbeAgentDir(ctx, baseEnv, bridgeCfg)
	defer cleanup()

	// 3. Query available models, active default model, and commands via quick RPC probe.
	probeCtx, probeCancel := context.WithTimeout(ctx, piProbeTimeout)
	models, cmds, rpcErr := probePiRPC(probeCtx, resolved, probeAgentDir, baseEnv)
	probeCancel()
	if len(models) == 0 {
		// Fallback to `pi --list-models` if RPC startup timed out or wasn't available.
		listCtx, listCancel := context.WithTimeout(ctx, piProbeTimeout)
		args := []string{"--list-models", "--no-extensions", "--no-skills", "--no-mcp", "--offline"}
		if probeAgentDir != "" {
			args = append([]string{"--agent-dir", probeAgentDir}, args...)
		}
		listOut, listErr := runPiCommand(listCtx, resolved, "", args, baseEnv)
		listCancel()
		if listErr == nil {
			models = parsePiListModels(string(listOut))
		} else if info.Diagnostic == "" && rpcErr != nil {
			info.Diagnostic = rpcErr.Error()
		}
	}
	configured := make(map[string]string)
	for _, p := range bridgeCfg.ModelProviders {
		for _, m := range p.EnabledModelsForRuntime("pi") {
			configured[strings.ToLower(domain.CustomModelQualifiedID(p.ID, m.ID))] = p.ID
		}
	}
	codexBySlug := make(map[string]domain.ModelInfo, len(bridgeCfg.CodexModels))
	for _, cm := range agent.FilterNativeCodexModels(bridgeCfg.CodexModels) {
		codexBySlug[strings.ToLower(strings.TrimSpace(cm.ID))] = cm
	}
	for i := range models {
		models[i].CustomProviderID = configured[strings.ToLower(models[i].ID)]
		prov, slug := splitProviderModel(models[i].ID)
		if (strings.EqualFold(prov, "openai-codex") || strings.EqualFold(prov, "openai")) && slug != "" {
			if cm, ok := codexBySlug[strings.ToLower(slug)]; ok {
				if models[i].ResolvedID == "" {
					models[i].ResolvedID = cm.ID
				}
				if len(cm.ServiceTiers) > 0 {
					models[i].ServiceTiers = append([]domain.ServiceTierOption(nil), cm.ServiceTiers...)
					if cm.DefaultServiceTier != domain.TierDefault {
						models[i].DefaultServiceTier = cm.DefaultServiceTier
					} else if models[i].DefaultServiceTier == domain.TierDefault {
						models[i].DefaultServiceTier = domain.TierStandard
					}
				}
			}
		}
	}
	info.Models = models
	info.Commands = cmds
	info.Account = readPiAccountInfo(baseEnv, models, bridgeCfg.BridgeCodexToPi)
	return info
}

func runPiCommand(ctx context.Context, resolved platform.ResolvedExecutable, cwd string, args, env []string) ([]byte, error) {
	full := make([]string, 0, len(resolved.PrefixArgs)+len(args))
	full = append(full, resolved.PrefixArgs...)
	full = append(full, args...)
	cmd := exec.CommandContext(ctx, resolved.Path, full...)
	if cwd != "" {
		cmd.Dir = cwd
	}
	cmd.Env = env
	cmd.WaitDelay = 2 * time.Second
	platform.Hide(cmd)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	err := cmd.Run()
	if err != nil {
		msg := strings.TrimSpace(stderr.String())
		if msg == "" {
			msg = strings.TrimSpace(stdout.String())
		}
		if msg != "" {
			return stdout.Bytes(), fmt.Errorf("%w: %s", err, msg)
		}
		return stdout.Bytes(), err
	}
	return stdout.Bytes(), nil
}

func parsePiVersion(raw string) string {
	for _, line := range strings.Split(raw, "\n") {
		s := strings.TrimSpace(line)
		if s == "" {
			continue
		}
		fields := strings.Fields(s)
		for i := len(fields) - 1; i >= 0; i-- {
			cand := strings.TrimPrefix(strings.TrimSpace(fields[i]), "v")
			if len(cand) > 0 && cand[0] >= '0' && cand[0] <= '9' && strings.Contains(cand, ".") {
				return cand
			}
		}
		return s
	}
	return ""
}

// preparePiProbeAgentDir stages a strictly isolated Pi agent directory under
// <dataDir>/runtime-profiles/pi/probe-agent (or a temp dir), merging read-only
// ~/.pi/agent/{auth,models}.json with bridged Codex credentials/models and custom providers.
func preparePiProbeAgentDir(ctx context.Context, baseEnv []string, bridgeCfg agent.PiBridgeConfig) (string, func()) {
	realAgentDir := piRealAgentDir(baseEnv)
	var (
		probeDir string
		isTemp   bool
	)
	if dataDir := agent.DataDirFromContext(ctx); dataDir != "" {
		probeDir = filepath.Join(dataDir, "runtime-profiles", "pi", "probe-agent")
		if err := os.MkdirAll(probeDir, 0o700); err != nil {
			return "", func() {}
		}
	} else {
		tmp, err := os.MkdirTemp("", "kephal-pi-probe-*")
		if err != nil {
			return "", func() {}
		}
		probeDir = tmp
		isTemp = true
	}
	cleanup := func() {
		if !isTemp {
			return
		}
		_ = os.RemoveAll(probeDir)
	}
	var proxyOpts agent.PiProxyOptions
	if strings.TrimSpace(bridgeCfg.ProxyBaseURL) != "" && strings.TrimSpace(bridgeCfg.ProxyToken) != "" {
		base := strings.TrimRight(bridgeCfg.ProxyBaseURL, "/")
		proxyOpts = agent.PiProxyOptions{
			BaseURL:       base,
			CodexProxyURL: base + "/_kephal/pi-codex",
			ProxyToken:    bridgeCfg.ProxyToken,
		}
	}
	_ = agent.StagePiAuthAndModelsWithProxy(
		probeDir,
		piHomeDir(baseEnv),
		baseEnv,
		bridgeCfg.BridgeCodexToPi,
		bridgeCfg.CodexModels,
		bridgeCfg.ModelProviders,
		proxyOpts,
	)
	if realAgentDir != "" && filepath.Clean(realAgentDir) != filepath.Clean(probeDir) {
		// Copy settings.json read-only so defaultProvider / defaultModel are reflected without risking writes.
		if raw, err := os.ReadFile(filepath.Join(realAgentDir, "settings.json")); err == nil {
			_ = os.WriteFile(filepath.Join(probeDir, "settings.json"), raw, 0o600)
		}
	}
	return probeDir, cleanup
}

func probePiRPC(ctx context.Context, resolved platform.ResolvedExecutable, agentDir string, baseEnv []string) ([]domain.ModelInfo, []domain.AgentCommand, error) {
	args := []string{
		"--mode", "rpc",
		"--no-session",
		"--no-mcp",
		"--no-extensions",
		"--no-skills",
		"--no-prompt-templates",
		"--no-themes",
		"--no-context-files",
		"--offline",
	}
	if agentDir != "" {
		args = append(args, "--agent-dir", agentDir)
	}
	env := agent.BuildEnv(baseEnv, nil, []domain.EnvVar{
		{Key: "PI_OFFLINE", Value: "1"},
		{Key: "PI_SKIP_VERSION_CHECK", Value: "1"},
	})
	if agentDir != "" {
		env = agent.BuildEnv(env, nil, []domain.EnvVar{{Key: "PI_CODING_AGENT_DIR", Value: agentDir}})
	}
	conn, err := openRPCConn(ctx, "", "", nil, resolved, "", args, env)
	if err != nil {
		return nil, nil, err
	}
	defer conn.close()

	st := conn.snapshot()
	defaultModelID := st.ModelID()

	rpcModels, err := conn.getAvailableModels(ctx)
	if err != nil {
		return nil, nil, err
	}
	models := make([]domain.ModelInfo, 0, len(rpcModels))
	for _, rm := range rpcModels {
		qid := rm.QualifiedID()
		if qid == "" {
			continue
		}
		display := strings.TrimSpace(rm.Name)
		if display == "" {
			display = rm.ID
		}
		if rm.Provider != "" && !strings.Contains(strings.ToLower(display), strings.ToLower(rm.Provider)) {
			display = fmt.Sprintf("%s (%s)", display, rm.Provider)
		}
		efforts := supportedEffortsForPiModel(rm)
		desc := ""
		if rm.ContextWindow > 0 {
			desc = formatContextTokens(rm.ContextWindow) + " context"
		}
		models = append(models, domain.ModelInfo{
			ID:            qid,
			Name:          display,
			Description:   desc,
			IsDefault:     defaultModelID != "" && strings.EqualFold(qid, defaultModelID),
			Efforts:       efforts,
			DefaultEffort: defaultEffortForPiModel(efforts, st.ThinkingLevel),
		})
	}
	sortPiModels(models)

	var cmds []domain.AgentCommand
	if rpcCmds, cerr := conn.getCommands(ctx); cerr == nil {
		for _, rc := range rpcCmds {
			name := strings.TrimPrefix(strings.TrimSpace(rc.Name), "/")
			if name == "" {
				continue
			}
			kind := domain.CommandKindSlash
			if rc.Source == "skill" {
				kind = domain.CommandKindSkill
				name = strings.TrimPrefix(name, "skill:")
			}
			scope := firstNonEmpty(rc.SourceInfo.Scope, rc.Source, "system")
			cmds = append(cmds, domain.AgentCommand{
				Name:        name,
				Description: strings.TrimSpace(rc.Description),
				Kind:        kind,
				Scope:       scope,
				Source:      "pi",
				Path:        strings.TrimSpace(rc.SourceInfo.Path),
			})
		}
	}
	return models, cmds, nil
}

func supportedEffortsForPiModel(m rpcModel) []domain.EffortLevel {
	if !m.Reasoning {
		return nil
	}
	levels := []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh}
	if m.ThinkingLevelMap != nil {
		if v, ok := m.ThinkingLevelMap["xhigh"]; ok && v != nil && strings.TrimSpace(*v) != "" {
			levels = append(levels, domain.EffortXHigh)
		}
		if v, ok := m.ThinkingLevelMap["max"]; ok && v != nil && strings.TrimSpace(*v) != "" {
			levels = append(levels, domain.EffortMax)
		}
	}
	return levels
}

func defaultEffortForPiModel(supported []domain.EffortLevel, currentThinking string) domain.EffortLevel {
	if len(supported) == 0 {
		return ""
	}
	switch strings.ToLower(strings.TrimSpace(currentThinking)) {
	case "low", "minimal":
		return domain.EffortLow
	case "high":
		return domain.EffortHigh
	case "xhigh":
		for _, e := range supported {
			if e == domain.EffortXHigh {
				return domain.EffortXHigh
			}
		}
		return domain.EffortHigh
	case "max":
		for _, e := range supported {
			if e == domain.EffortMax {
				return domain.EffortMax
			}
		}
		return domain.EffortHigh
	default:
		return domain.EffortMedium
	}
}

func formatContextTokens(n int64) string {
	if n >= 1_000_000 {
		if n%1_000_000 == 0 {
			return fmt.Sprintf("%dM", n/1_000_000)
		}
		return fmt.Sprintf("%.1fM", float64(n)/1_000_000)
	}
	if n >= 1_000 {
		return fmt.Sprintf("%dK", n/1_000)
	}
	return strconv.FormatInt(n, 10)
}

func sortPiModels(models []domain.ModelInfo) {
	sort.SliceStable(models, func(i, j int) bool {
		if models[i].IsDefault != models[j].IsDefault {
			return models[i].IsDefault
		}
		return strings.ToLower(models[i].ID) < strings.ToLower(models[j].ID)
	})
}

// parsePiListModels parses tabular output from `pi --list-models`
// ("provider   model   context   max-out   thinking   images") as an offline fallback.
func parsePiListModels(raw string) []domain.ModelInfo {
	var models []domain.ModelInfo
	seen := make(map[string]bool)
	for _, line := range strings.Split(raw, "\n") {
		s := strings.TrimSpace(line)
		if s == "" || strings.HasPrefix(s, "-") || strings.HasPrefix(strings.ToLower(s), "provider") {
			continue
		}
		fields := strings.Fields(s)
		if len(fields) < 2 {
			continue
		}
		prov, mid := fields[0], fields[1]
		qid := prov + "/" + mid
		if seen[qid] {
			continue
		}
		seen[qid] = true
		var desc string
		var efforts []domain.EffortLevel
		if len(fields) >= 3 && fields[2] != "-" {
			desc = fields[2] + " context"
		}
		if len(fields) >= 5 && (strings.EqualFold(fields[4], "yes") || strings.EqualFold(fields[4], "true")) {
			efforts = []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh}
		}
		models = append(models, domain.ModelInfo{
			ID:            qid,
			Name:          fmt.Sprintf("%s (%s)", mid, prov),
			Description:   desc,
			Efforts:       efforts,
			DefaultEffort: defaultEffortForPiModel(efforts, "medium"),
		})
	}
	sortPiModels(models)
	return models
}

func piRealAgentDir(env []string) string {
	if v, ok := envLookup(env, "PI_CODING_AGENT_DIR"); ok && strings.TrimSpace(v) != "" {
		return strings.TrimSpace(v)
	}
	home := piHomeDir(env)
	if home == "" {
		return ""
	}
	return filepath.Join(home, ".pi", "agent")
}

func piHomeDir(env []string) string {
	if runtime.GOOS == "windows" {
		if h, ok := envLookup(env, "USERPROFILE"); ok && strings.TrimSpace(h) != "" {
			return strings.TrimSpace(h)
		}
	}
	if h, ok := envLookup(env, "HOME"); ok && strings.TrimSpace(h) != "" {
		return strings.TrimSpace(h)
	}
	if home, err := os.UserHomeDir(); err == nil {
		return home
	}
	return ""
}

func envLookup(env []string, key string) (string, bool) {
	for i := len(env) - 1; i >= 0; i-- {
		k, v, ok := strings.Cut(env[i], "=")
		if !ok {
			continue
		}
		if runtime.GOOS == "windows" {
			if strings.EqualFold(k, key) {
				return v, true
			}
		} else if k == key {
			return v, true
		}
	}
	return "", false
}

// readPiAccountInfo summarizes Pi authentication from ~/.pi/agent/auth.json,
// bridged Codex host credentials, provider API-key environment variables, and discovered models.
func readPiAccountInfo(env []string, models []domain.ModelInfo, bridgeCodex bool) *agent.AccountInfo {
	var (
		oauthProviders []string
		keyProviders   []string
		seen           = map[string]bool{}
		email          string
		codexPlan      string
		workspace      string
		codexBridged   bool
	)
	addProvider := func(list *[]string, prov string) {
		p := strings.ToLower(strings.TrimSpace(prov))
		if p == "" || seen[p] {
			return
		}
		seen[p] = true
		*list = append(*list, p)
	}

	if agentDir := piRealAgentDir(env); agentDir != "" {
		if raw, err := os.ReadFile(filepath.Join(agentDir, "auth.json")); err == nil {
			var auth map[string]struct {
				Type   string `json:"type"`
				Key    string `json:"key"`
				Access string `json:"access"`
			}
			if json.Unmarshal(raw, &auth) == nil {
				for prov, cred := range auth {
					switch cred.Type {
					case "oauth":
						if strings.TrimSpace(cred.Access) != "" {
							addProvider(&oauthProviders, prov)
						}
					case "api_key":
						if strings.TrimSpace(cred.Key) != "" {
							addProvider(&keyProviders, prov)
						}
					}
				}
			}
		}
	}

	if bridgeCodex {
		codexAuth := agent.ReadCodexHostAuth(piHomeDir(env), env)
		if codexAuth.HasOAuth {
			addProvider(&oauthProviders, "openai-codex")
			codexBridged = true
			if email == "" && codexAuth.Email != "" {
				email = codexAuth.Email
			}
			if codexPlan == "" && codexAuth.Plan != "" {
				codexPlan = codexAuth.Plan
			}
			if workspace == "" && codexAuth.Workspace != "" {
				workspace = codexAuth.Workspace
			}
		} else if codexAuth.APIKey != "" {
			addProvider(&keyProviders, "openai")
		}
	}

	for _, hint := range piProviderEnvHints {
		if v, ok := envLookup(env, hint.envKey); ok && strings.TrimSpace(v) != "" {
			addProvider(&keyProviders, hint.provider)
		}
	}

	if len(oauthProviders) == 0 && len(keyProviders) == 0 {
		for _, m := range models {
			if prov, _ := splitProviderModel(m.ID); prov != "" {
				addProvider(&keyProviders, prov)
			}
		}
	}

	sort.Strings(oauthProviders)
	sort.Strings(keyProviders)
	all := append(append([]string(nil), oauthProviders...), keyProviders...)
	if len(all) == 0 {
		return &agent.AccountInfo{
			LoggedIn:   false,
			AuthMethod: "pi",
		}
	}

	// OpenAI / Codex OAuth (primary or bridged) gets crisp OpenAI identity rather than raw slugs.
	if len(oauthProviders) == 1 && oauthProviders[0] == "openai-codex" && len(keyProviders) == 0 {
		method := "openai"
		if codexBridged {
			method = "codex_bridge"
		}
		return &agent.AccountInfo{
			LoggedIn:   true,
			AuthMethod: method,
			Email:      email,
			Plan:       codexPlan,
			Workspace:  workspace,
		}
	}
	if len(oauthProviders) == 0 && len(keyProviders) == 1 && keyProviders[0] == "openai" {
		return &agent.AccountInfo{
			LoggedIn:   true,
			AuthMethod: "openai_api_key",
			Plan:       "OpenAI",
		}
	}

	method := "api_key"
	if len(oauthProviders) > 0 && len(keyProviders) > 0 {
		method = "oauth+api_key"
	} else if len(oauthProviders) > 0 {
		method = "oauth"
	}
	if codexBridged && codexPlan != "" {
		return &agent.AccountInfo{
			LoggedIn:   true,
			AuthMethod: "codex_bridge",
			Email:      email,
			Plan:       codexPlan,
			Workspace:  workspace,
		}
	}
	pretty := make([]string, 0, len(all))
	for _, prov := range all {
		pretty = append(pretty, formatPiProviderDisplayName(prov))
	}
	plan := strings.Join(pretty, ", ")
	if len(pretty) > 3 {
		plan = fmt.Sprintf("%s +%d", strings.Join(pretty[:3], ", "), len(pretty)-3)
	}
	return &agent.AccountInfo{
		LoggedIn:   true,
		AuthMethod: method,
		Email:      email,
		Plan:       plan,
		Workspace:  workspace,
	}
}

func formatPiProviderDisplayName(prov string) string {
	switch strings.ToLower(strings.TrimSpace(prov)) {
	case "anthropic":
		return "Anthropic"
	case "magpie":
		return "Magpie"
	case "openai-codex":
		return "OpenAI (Codex)"
	case "openai":
		return "OpenAI"
	case "google", "google-gemini-cli", "google-vertex":
		return "Google Gemini"
	case "openrouter":
		return "OpenRouter"
	case "deepseek":
		return "DeepSeek"
	case "xai":
		return "xAI"
	case "siliconflow":
		return "SiliconFlow"
	case "ollama":
		return "Ollama"
	case "github-copilot":
		return "GitHub Copilot"
	default:
		return prov
	}
}
