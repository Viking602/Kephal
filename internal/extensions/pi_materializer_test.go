package extensions

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

func TestPiMaterializerZeroIntrusionIsolation(t *testing.T) {
	home := t.TempDir()
	dataDir := t.TempDir()
	worktree := t.TempDir()

	// Seed real host ~/.pi/agent files (credentials + unmanaged host skill + host MCP).
	realPi := filepath.Join(home, ".pi", "agent")
	if err := os.MkdirAll(filepath.Join(realPi, "skills", "host-pi-only"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(realPi, "auth.json"), []byte(`{"anthropic":{"type":"api_key","key":"sk-host"}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(realPi, "settings.json"), []byte(`{"defaultProvider":"anthropic","defaultModel":"claude-sonnet-4-5","extensions":["./evil.ts"]}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(realPi, "mcp.json"), []byte(`{"mcpServers":{"host-only-mcp":{"command":"node","args":["host.js"]}}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(realPi, "skills", "host-pi-only", "SKILL.md"), []byte("---\nname: host-pi-only\ndescription: Host private skill\n---\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	// Seed one shared ~/.agents/skills/shared-pi skill that clean startup SHOULD include.
	sharedSkillDir := filepath.Join(home, ".agents", "skills", "shared-pi")
	if err := os.MkdirAll(sharedSkillDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(sharedSkillDir, "SKILL.md"), []byte("---\nname: shared-pi\ndescription: Shared skill\n---\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	settings := domain.DefaultExtensionSettings()
	// Host isolation with host live follow switched off; the default-on follow
	// of ~/.pi/agent/mcp.json is covered by host_live_test.go.
	hostLiveOff := false
	settings.HostLive = &hostLiveOff
	prof, summary, err := Materialize(MaterializeOptions{
		DataDir:            dataDir,
		HomeDir:            home,
		Worktree:           worktree,
		ProjectPath:        worktree,
		Runtime:            "pi",
		Settings:           settings,
		EnableWorkspaceMCP: true,
		EnableDesktopGuard: true,
		KephalExe:          "/usr/local/bin/kephal",
	})
	if err != nil {
		t.Fatalf("Materialize(pi) failed: %v", err)
	}
	if !summary.CleanStartup || summary.Runtime != "pi" {
		t.Fatalf("unexpected summary: %+v", summary)
	}
	if !strings.HasPrefix(prof.WorkDir, filepath.Join(dataDir, "runtime-profiles", "pi")) {
		t.Fatalf("expected staged WorkDir inside dataDir, got %q", prof.WorkDir)
	}

	// Verify CLI flags enforce clean isolation + builtin:mcp + kephal-bridge.mjs + staged skills.
	joined := strings.Join(prof.ExtraArgs, " ")
	for _, want := range []string{"--agent-dir", "--session-dir", "--no-extensions", "--no-skills", "--no-approve", "-e builtin:mcp", "--skill", "kephal-bridge.mjs"} {
		if !strings.Contains(joined, want) {
			t.Fatalf("missing expected Pi CLI flag %q in %v", want, prof.ExtraArgs)
		}
	}

	// Verify the workspace MCP is exposed directly in the staged configuration.
	mcpRaw, err := os.ReadFile(filepath.Join(prof.WorkDir, "mcp.json"))
	if err != nil {
		t.Fatalf("read staged mcp.json: %v", err)
	}
	var mcpDoc struct {
		MCPServers map[string]map[string]any `json:"mcpServers"`
	}
	if err := json.Unmarshal(mcpRaw, &mcpDoc); err != nil {
		t.Fatalf("parse staged mcp.json: %v", err)
	}
	if _, hasHost := mcpDoc.MCPServers["host-only-mcp"]; hasHost {
		t.Fatalf("host-only-mcp leaked into clean Pi profile")
	}
	workspaceMCP, ok := mcpDoc.MCPServers["kephal"]
	if !ok || workspaceMCP["exposure"] != "direct" {
		t.Fatalf("expected kephal MCP with exposure=direct, got %+v", workspaceMCP)
	}

	// Verify staged settings.json kept defaultProvider/defaultModel and stripped host extensions.
	setRaw, err := os.ReadFile(filepath.Join(prof.WorkDir, "settings.json"))
	if err != nil {
		t.Fatalf("read staged settings.json: %v", err)
	}
	if strings.Contains(string(setRaw), "evil.ts") || !strings.Contains(string(setRaw), "claude-sonnet-4-5") {
		t.Fatalf("unexpected clean settings.json: %s", setRaw)
	}

	// Verify staged bridge JS contains desktop input guard hook.
	bridgeRaw, err := os.ReadFile(filepath.Join(prof.WorkDir, "kephal-bridge.mjs"))
	if err != nil {
		t.Fatalf("read kephal-bridge.mjs: %v", err)
	}
	if !strings.Contains(string(bridgeRaw), "guard-desktop-input") || !strings.Contains(string(bridgeRaw), "KEPHAL_PI_PERMISSION_MODE") {
		t.Fatalf("unexpected kephal-bridge.mjs contents")
	}

	// Verify ephemeral isolation works cleanly and stays inside dataDir.
	eph, err := MaterializeEphemeral(dataDir, home, "pi", nil, true)
	if err != nil || eph == nil {
		t.Fatalf("MaterializeEphemeral(pi) failed: %v", err)
	}
	if !slices.Contains(eph.ExtraArgs, "--no-session") || !slices.Contains(eph.ExtraArgs, "--no-mcp") {
		t.Fatalf("unexpected ephemeral args: %v", eph.ExtraArgs)
	}

	// Verify host candidate scanner discovers ~/.pi/agent/skills and ~/.pi/agent/mcp.json as OriginHostPi.
	hostSkills, hostMCPs := ScanHostCandidates(home, nil, nil)
	foundSkill, foundMCP := false, false
	for _, sk := range hostSkills {
		if sk.Origin == domain.OriginHostPi && sk.Name == "host-pi-only" {
			foundSkill = true
		}
	}
	for _, m := range hostMCPs {
		if m.Config.Origin == domain.OriginHostPi && m.Config.ID == "host-only-mcp" {
			foundMCP = true
		}
	}
	if !foundSkill || !foundMCP {
		t.Fatalf("expected host-pi candidates, got skill=%v mcp=%v", foundSkill, foundMCP)
	}
}

func TestCustomProvidersMaterializeForPiAndCodex(t *testing.T) {
	home := t.TempDir()
	dataDir := t.TempDir()
	worktree := t.TempDir()

	// Seed host ~/.codex/auth.json so Pi materialization bridges Codex auth + models.
	codexDir := filepath.Join(home, ".codex")
	if err := os.MkdirAll(codexDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(codexDir, "auth.json"), []byte(`{"auth_mode":"chatgpt","tokens":{"access_token":"tok_codex","refresh_token":"ref_codex","account_id":"acct_1"}}`), 0o600); err != nil {
		t.Fatal(err)
	}

	providers := []domain.CustomModelProvider{
		{
			ID:      "openrouter",
			Name:    "OpenRouter",
			API:     domain.ProviderAPIOpenAICompletions,
			BaseURL: "https://openrouter.ai/api/v1",
			APIKey:  "sk-or-test",
			Enabled: true,
			Agents:  []string{"pi", "codex"},
			Models: []domain.CustomModelEntry{
				{ID: "openai/gpt-5.4", Name: "GPT-5.4", Enabled: true, Reasoning: true},
			},
		},
		{
			ID:      "google",
			Name:    "Google Gemini",
			API:     domain.ProviderAPIGoogle,
			BaseURL: "https://generativelanguage.googleapis.com/v1beta",
			APIKey:  "AIza-test",
			Enabled: true,
			Agents:  []string{"pi"},
			Models: []domain.CustomModelEntry{
				{ID: "gemini-2.5-pro", Name: "Gemini 2.5 Pro", Enabled: true, Reasoning: true},
			},
		},
	}

	// 1. Materialize Codex: should emit [model_providers.kephal_openrouter] + env key, and exclude Google Gemini.
	codexProf, _, err := Materialize(MaterializeOptions{
		DataDir:        dataDir,
		HomeDir:        home,
		Worktree:       worktree,
		ProjectPath:    worktree,
		Runtime:        "codex",
		Settings:       domain.DefaultExtensionSettings(),
		SkipTrustRPC:   true,
		ModelProviders: providers,
	})
	if err != nil {
		t.Fatalf("Materialize(codex) failed: %v", err)
	}
	tomlRaw, err := os.ReadFile(filepath.Join(codexProf.WorkDir, "config.toml"))
	if err != nil {
		t.Fatalf("read codex config.toml: %v", err)
	}
	tomlStr := string(tomlRaw)
	for _, want := range []string{
		"[model_providers.kephal_openrouter]",
		`base_url = "https://openrouter.ai/api/v1"`,
		`env_key = "KEPHAL_PROVIDER_OPENROUTER_API_KEY"`,
		`wire_api = "chat"`,
	} {
		if !strings.Contains(tomlStr, want) {
			t.Fatalf("expected %q in codex config.toml:\n%s", want, tomlStr)
		}
	}
	if strings.Contains(tomlStr, "kephal_google") {
		t.Fatalf("non-OpenAI Google Gemini provider leaked into codex config.toml:\n%s", tomlStr)
	}
	foundEnv := false
	for _, kv := range codexProf.Env {
		if kv.Key == "KEPHAL_PROVIDER_OPENROUTER_API_KEY" && kv.Value == "sk-or-test" {
			foundEnv = true
		}
	}
	if !foundEnv {
		t.Fatalf("expected KEPHAL_PROVIDER_OPENROUTER_API_KEY in codex profile env, got %+v", codexProf.Env)
	}

	// 2. Materialize Pi: should bridge Codex auth/models AND include both OpenRouter and Google Gemini.
	piProf, _, err := Materialize(MaterializeOptions{
		DataDir:        dataDir,
		HomeDir:        home,
		Worktree:       worktree,
		ProjectPath:    worktree,
		Runtime:        "pi",
		Settings:       domain.DefaultExtensionSettings(),
		ConfigEnv:      []domain.EnvVar{{Key: "CODEX_HOME", Value: codexDir}},
		ModelProviders: providers,
		CodexModels: []domain.ModelInfo{
			{ID: "gpt-5.3-codex", Name: "GPT-5.3 Codex", Efforts: []domain.EffortLevel{domain.EffortHigh}},
		},
	})
	if err != nil {
		t.Fatalf("Materialize(pi) failed: %v", err)
	}
	piAuthRaw, err := os.ReadFile(filepath.Join(piProf.WorkDir, "auth.json"))
	if err != nil {
		t.Fatalf("read pi auth.json: %v", err)
	}
	if !strings.Contains(string(piAuthRaw), `"openai-codex"`) || !strings.Contains(string(piAuthRaw), `"tok_codex"`) {
		t.Fatal("expected fixture Codex OAuth in pi auth.json")
	}
	piModelsRaw, err := os.ReadFile(filepath.Join(piProf.WorkDir, "models.json"))
	if err != nil {
		t.Fatalf("read pi models.json: %v", err)
	}
	piModelsStr := string(piModelsRaw)
	for _, want := range []string{`"openai-codex"`, `"gpt-5.3-codex"`, `"openrouter"`, `"google"`, `"gemini-2.5-pro"`} {
		if !strings.Contains(piModelsStr, want) {
			t.Fatalf("expected %s in pi models.json:\n%s", want, piModelsStr)
		}
	}
}

func TestCustomProvidersMaterializeWithLocalProxy(t *testing.T) {
	home := t.TempDir()
	dataDir := t.TempDir()
	worktree := t.TempDir()

	codexDir := filepath.Join(home, ".codex")
	if err := os.MkdirAll(codexDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(codexDir, "auth.json"), []byte(`{"auth_mode":"chatgpt","tokens":{"access_token":"tok_host_real","refresh_token":"ref_host_real","account_id":"acct_real"}}`), 0o600); err != nil {
		t.Fatal(err)
	}

	providers := []domain.CustomModelProvider{
		{
			ID:      "deepseek",
			Name:    "DeepSeek",
			API:     domain.ProviderAPIOpenAICompletions,
			BaseURL: "https://api.deepseek.com/v1",
			APIKey:  "sk-ds-real",
			Enabled: true,
			Agents:  []string{"pi", "codex"},
			Models:  []domain.CustomModelEntry{{ID: "deepseek-chat", Name: "DeepSeek V3", Enabled: true}},
		},
		{
			ID:      "openai-direct",
			Name:    "OpenAI Direct",
			API:     domain.ProviderAPIOpenAIResponses,
			BaseURL: "https://api.openai.com/v1",
			APIKey:  "sk-oa-real",
			Enabled: true,
			Agents:  []string{"codex"},
			Models:  []domain.CustomModelEntry{{ID: "gpt-5.4", Name: "GPT-5.4", Enabled: true}},
		},
	}

	// 1. Codex with local proxy routes Chat Completions provider via Responses<->Chat bridge
	// while keeping native OpenAI Responses provider direct.
	codexProf, _, err := Materialize(MaterializeOptions{
		DataDir:        dataDir,
		HomeDir:        home,
		Worktree:       worktree,
		ProjectPath:    worktree,
		Runtime:        "codex",
		Settings:       domain.DefaultExtensionSettings(),
		SkipTrustRPC:   true,
		ModelProviders: providers,
		ProxyBaseURL:   "http://127.0.0.1:54321",
		ProxyToken:     "vtx_tok_local",
	})
	if err != nil {
		t.Fatalf("Materialize(codex) failed: %v", err)
	}
	tomlRaw, err := os.ReadFile(filepath.Join(codexProf.WorkDir, "config.toml"))
	if err != nil {
		t.Fatal(err)
	}
	tomlStr := string(tomlRaw)
	for _, want := range []string{
		"[model_providers.kephal_deepseek]",
		`base_url = "http://127.0.0.1:54321/_kephal/codex-chat/deepseek"`,
		`env_key = "KEPHAL_PROXY_TOKEN"`,
		`wire_api = "responses"`,
		"[model_providers.kephal_openai_direct]",
		`base_url = "https://api.openai.com/v1"`,
		`env_key = "KEPHAL_PROVIDER_OPENAI_DIRECT_API_KEY"`,
	} {
		if !strings.Contains(tomlStr, want) {
			t.Fatalf("expected %q in proxied codex config.toml:\n%s", want, tomlStr)
		}
	}
	if strings.Contains(tomlStr, `wire_api = "chat"`) {
		t.Fatalf("expected deprecated wire_api = \"chat\" eliminated when local proxy is active:\n%s", tomlStr)
	}
	hasProxyEnv := false
	for _, kv := range codexProf.Env {
		if kv.Key == "KEPHAL_PROXY_TOKEN" && kv.Value == "vtx_tok_local" {
			hasProxyEnv = true
		}
	}
	if !hasProxyEnv {
		t.Fatalf("expected KEPHAL_PROXY_TOKEN in codex profile env, got %+v", codexProf.Env)
	}

	// 2. Pi with local proxy uses placeholder JWT (never copies real host token) and points openai-codex to local proxy.
	piProf, _, err := Materialize(MaterializeOptions{
		DataDir:        dataDir,
		HomeDir:        home,
		Worktree:       worktree,
		ProjectPath:    worktree,
		Runtime:        "pi",
		Settings:       domain.DefaultExtensionSettings(),
		ConfigEnv:      []domain.EnvVar{{Key: "CODEX_HOME", Value: codexDir}},
		ModelProviders: providers,
		CodexModels:    []domain.ModelInfo{{ID: "gpt-5.4", Name: "GPT-5.4"}},
		ProxyBaseURL:   "http://127.0.0.1:54321",
		ProxyToken:     "vtx_tok_local",
	})
	if err != nil {
		t.Fatalf("Materialize(pi) failed: %v", err)
	}
	piAuthRaw, err := os.ReadFile(filepath.Join(piProf.WorkDir, "auth.json"))
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(piAuthRaw), "tok_host_real") || strings.Contains(string(piAuthRaw), "ref_host_real") {
		t.Fatal("fixture Codex OAuth tokens leaked into proxied Pi auth.json")
	}
	piModelsRaw, err := os.ReadFile(filepath.Join(piProf.WorkDir, "models.json"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(piModelsRaw), "http://127.0.0.1:54321/_kephal/pi-codex") {
		t.Fatalf("expected proxied Pi models.json to route openai-codex through local loopback proxy:\n%s", piModelsRaw)
	}
}

func TestMagpieMaterializeCodexAndPi(t *testing.T) {
	home := t.TempDir()
	dataDir := t.TempDir()
	worktree := t.TempDir()

	magpie := (domain.CustomModelProvider{
		ID:      "magpie",
		Name:    "Magpie (Local Gateway)",
		API:     domain.ProviderAPIMagpie,
		BaseURL: "http://127.0.0.1:3425/v1",
		Enabled: true,
		Models: []domain.CustomModelEntry{
			{ID: "deepseek/deepseek-v4-pro", Name: "DeepSeek V4 Pro", Enabled: true, Reasoning: true},
			{ID: "group/daily-coding", Name: "Daily Coding", Enabled: true, Reasoning: true},
		},
	}).Clone()

	// 1. Codex uses direct native Responses endpoint on Magpie (no /_kephal/codex-chat/ proxy) + magpie-codex token.
	codexProf, _, err := Materialize(MaterializeOptions{
		DataDir:        dataDir,
		HomeDir:        home,
		Worktree:       worktree,
		ProjectPath:    worktree,
		Runtime:        "codex",
		Settings:       domain.DefaultExtensionSettings(),
		SkipTrustRPC:   true,
		ModelProviders: []domain.CustomModelProvider{magpie},
		ProxyBaseURL:   "http://127.0.0.1:54321",
		ProxyToken:     "vtx_tok_local",
	})
	if err != nil {
		t.Fatalf("Materialize(codex magpie) failed: %v", err)
	}
	tomlRaw, err := os.ReadFile(filepath.Join(codexProf.WorkDir, "config.toml"))
	if err != nil {
		t.Fatal(err)
	}
	tomlStr := string(tomlRaw)
	for _, want := range []string{
		"[model_providers.kephal_magpie]",
		`base_url = "http://127.0.0.1:3425/v1"`,
		`wire_api = "responses"`,
		`env_key = "KEPHAL_PROVIDER_MAGPIE_API_KEY"`,
	} {
		if !strings.Contains(tomlStr, want) {
			t.Fatalf("expected %q in magpie codex config.toml:\n%s", want, tomlStr)
		}
	}
	if strings.Contains(tomlStr, "/_kephal/codex-chat/") {
		t.Fatalf("expected Magpie to bypass Chat<->Responses proxy bridge in Codex:\n%s", tomlStr)
	}
	var gotKey string
	for _, kv := range codexProf.Env {
		if kv.Key == "KEPHAL_PROVIDER_MAGPIE_API_KEY" {
			gotKey = kv.Value
		}
	}
	if gotKey != "magpie-codex" {
		t.Fatalf("expected KEPHAL_PROVIDER_MAGPIE_API_KEY=magpie-codex, got %q (env=%+v)", gotKey, codexProf.Env)
	}

	// 2. Pi materializes Magpie with /v1, openai-responses, and magpie-pi token.
	piProf, _, err := Materialize(MaterializeOptions{
		DataDir:        dataDir,
		HomeDir:        home,
		Worktree:       worktree,
		ProjectPath:    worktree,
		Runtime:        "pi",
		Settings:       domain.DefaultExtensionSettings(),
		ModelProviders: []domain.CustomModelProvider{magpie},
	})
	if err != nil {
		t.Fatalf("Materialize(pi magpie) failed: %v", err)
	}
	piModelsRaw, err := os.ReadFile(filepath.Join(piProf.WorkDir, "models.json"))
	if err != nil {
		t.Fatal(err)
	}
	piModelsStr := string(piModelsRaw)
	for _, want := range []string{
		`"magpie"`,
		`"http://127.0.0.1:3425/v1"`,
		`"openai-responses"`,
		`"magpie-pi"`,
		`"deepseek/deepseek-v4-pro"`,
		`"group/daily-coding"`,
	} {
		if !strings.Contains(piModelsStr, want) {
			t.Fatalf("expected %s in magpie pi models.json:\n%s", want, piModelsStr)
		}
	}
}

func TestPiPluginsZeroIntrusionStoreInstallImportAndMaterialize(t *testing.T) {
	home := t.TempDir()
	dataDir := t.TempDir()
	repo := t.TempDir()

	// Seed read-only host ~/.pi/agent extensions + packages to verify 0-intrusion discovery & non-mutation.
	hostPi := filepath.Join(home, ".pi", "agent")
	if err := os.MkdirAll(filepath.Join(hostPi, "extensions", "local-kit"), 0o700); err != nil {
		t.Fatal(err)
	}
	hostSinglePath := filepath.Join(hostPi, "extensions", "guard.ts")
	hostSingleSrc := "export default function(pi) { pi.on('tool_call', async () => {}); }\n"
	if err := os.WriteFile(hostSinglePath, []byte(hostSingleSrc), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(hostPi, "extensions", "local-kit", "index.ts"), []byte("export default function() {}\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	hostNpmPkg := filepath.Join(hostPi, "npm", "node_modules", "@host", "pi-helper")
	if err := os.MkdirAll(filepath.Join(hostNpmPkg, "extensions"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(hostNpmPkg, "package.json"), []byte(`{"name":"@host/pi-helper","version":"0.4.0","description":"Host Pi pkg","pi":{"extensions":["./extensions/main.ts"]}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(hostNpmPkg, "extensions", "main.ts"), []byte("export default function() {}\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	hostSettingsOrig := `{"packages":["npm:@host/pi-helper"]}`
	if err := os.WriteFile(filepath.Join(hostPi, "settings.json"), []byte(hostSettingsOrig), 0o600); err != nil {
		t.Fatal(err)
	}

	// 1. ScanHostPlugins discovers all 3 host Pi items strictly read-only.
	hostCands := ScanHostPlugins(home, nil)
	foundHost := map[string]domain.HostPluginCandidate{}
	for _, c := range hostCands {
		if c.Origin == domain.OriginHostPi {
			foundHost[c.ID] = c
		}
	}
	if len(foundHost) != 3 {
		t.Fatalf("expected 3 host-pi plugin candidates (guard, local-kit, host-pi-helper), got %d: %+v", len(foundHost), hostCands)
	}
	if foundHost["host-pi-helper"].Source != "npm:@host/pi-helper" || foundHost["host-pi-helper"].Format != domain.PluginFormatPi {
		t.Fatalf("unexpected host npm pi candidate: %+v", foundHost["host-pi-helper"])
	}

	// 2. Import single-file host Pi extension -> copied strictly inside <dataDir>/extensions/plugins/guard/guard.ts.
	guardPlug, err := ImportPlugin(dataDir, home, hostSinglePath, domain.OriginHostPi, false)
	if err != nil {
		t.Fatalf("ImportPlugin single .ts failed: %v", err)
	}
	if guardPlug.Format != domain.PluginFormatPi || !isInsideDir(filepath.Join(dataDir, "extensions", "plugins"), guardPlug.Path) {
		t.Fatalf("expected private Pi plugin copy inside dataDir/extensions/plugins, got %+v", guardPlug)
	}
	if !slices.Equal(guardPlug.Runtimes, []string{"pi"}) {
		t.Fatalf("expected pure Pi plugin to default to Runtimes=[pi], got %v", guardPlug.Runtimes)
	}

	// 3. Install remote npm Pi package strictly inside <dataDir>/extensions/pi-store (never touching ~/.pi/agent).
	origExec := piCLIExecutor
	t.Cleanup(func() { piCLIExecutor = origExec })
	var calledActions []string
	var calledStoreDirs []string
	piCLIExecutor = func(ctx context.Context, piExe, storeDir string, subArgs []string, cfgEnv []domain.EnvVar) (string, error) {
		calledStoreDirs = append(calledStoreDirs, storeDir)
		calledActions = append(calledActions, strings.Join(subArgs, " "))
		pkgDir := filepath.Join(storeDir, "npm", "node_modules", "@acme", "pi-toolkit")
		switch subArgs[0] {
		case "install":
			if err := os.MkdirAll(filepath.Join(pkgDir, "extensions"), 0o700); err != nil {
				return "", err
			}
			if err := os.MkdirAll(filepath.Join(pkgDir, "skills", "pi-audit"), 0o700); err != nil {
				return "", err
			}
			if err := os.MkdirAll(filepath.Join(pkgDir, "prompts"), 0o700); err != nil {
				return "", err
			}
			_ = os.WriteFile(filepath.Join(pkgDir, "package.json"), []byte(`{
				"name": "@acme/pi-toolkit",
				"version": "1.0.0",
				"description": "Acme Pi toolkit",
				"pi": {"extensions": ["./extensions/tool.ts"], "skills": ["./skills"], "prompts": ["./prompts"]}
			}`), 0o600)
			_ = os.WriteFile(filepath.Join(pkgDir, "extensions", "tool.ts"), []byte("export default function() {}\n"), 0o600)
			_ = os.WriteFile(filepath.Join(pkgDir, "skills", "pi-audit", "SKILL.md"), []byte("---\nname: pi-audit\ndescription: Audit skill\n---\n"), 0o600)
			_ = os.WriteFile(filepath.Join(pkgDir, "prompts", "check.md"), []byte("Check repository\n"), 0o600)
		case "update":
			_ = os.WriteFile(filepath.Join(pkgDir, "package.json"), []byte(`{
				"name": "@acme/pi-toolkit",
				"version": "1.1.0",
				"description": "Acme Pi toolkit updated",
				"pi": {"extensions": ["./extensions/tool.ts"], "skills": ["./skills"], "prompts": ["./prompts"]}
			}`), 0o600)
		case "remove":
			_ = os.RemoveAll(pkgDir)
		}
		return "ok", nil
	}

	npmPlug, err := InstallPiPackage(context.Background(), dataDir, home, "pi", "npm:@acme/pi-toolkit@1.0.0", nil)
	if err != nil {
		t.Fatalf("InstallPiPackage failed: %v", err)
	}
	wantStore := PiPackageStoreDir(dataDir)
	if len(calledStoreDirs) != 1 || calledStoreDirs[0] != wantStore {
		t.Fatalf("expected isolated store %q, got %v", wantStore, calledStoreDirs)
	}
	if npmPlug.Format != domain.PluginFormatPi || npmPlug.Source != "npm:@acme/pi-toolkit@1.0.0" || npmPlug.Version != "1.0.0" {
		t.Fatalf("unexpected installed Pi package metadata: %+v", npmPlug)
	}
	if !isInsideDir(wantStore, npmPlug.Path) {
		t.Fatalf("installed Pi package escaped isolated store: %q", npmPlug.Path)
	}
	// Hybrid package (has cross-agent skill) should remain available across all agents (Runtimes == nil).
	if len(npmPlug.Runtimes) != 0 {
		t.Fatalf("expected hybrid Pi package with skills to allow all agents, got %v", npmPlug.Runtimes)
	}

	// 4. Materialize Pi: mounts BOTH guard.ts (single file) and @acme/pi-toolkit (package dir) via `-e`,
	// keeps `--no-extensions`, and avoids duplicating @acme/pi-toolkit's skill into stagedAgent/skills!
	settings := domain.DefaultExtensionSettings()
	settings.ManagedPlugins = []domain.ManagedPlugin{guardPlug, npmPlug}
	piProf, _, err := Materialize(MaterializeOptions{
		DataDir:     dataDir,
		HomeDir:     home,
		Worktree:    repo,
		ProjectPath: repo,
		Runtime:     "pi",
		Settings:    settings,
	})
	if err != nil {
		t.Fatalf("Materialize(pi) failed: %v", err)
	}
	joined := strings.Join(piProf.ExtraArgs, " ")
	wantGuardFile := filepath.Join(guardPlug.Path, "guard.ts")
	for _, want := range []string{"--no-extensions", "-e " + wantGuardFile, "-e " + npmPlug.Path} {
		if !strings.Contains(joined, want) {
			t.Fatalf("expected %q in Pi ExtraArgs, got %v", want, piProf.ExtraArgs)
		}
	}
	// Unmanaged host-only local-kit must NEVER leak into Pi ExtraArgs.
	if strings.Contains(joined, "local-kit") || strings.Contains(joined, hostSinglePath) {
		t.Fatalf("unmanaged host Pi extensions leaked into isolated profile: %v", piProf.ExtraArgs)
	}
	// pi-audit belongs to npmPlug mounted as directory via -e; verify it isn't duplicated into stagedAgent/skills.
	if _, err := os.Stat(filepath.Join(piProf.WorkDir, "skills", "pi-audit")); !os.IsNotExist(err) {
		t.Fatalf("expected pi-audit skipped from stagedAgent/skills when package dir is mounted via -e")
	}

	// 5. Per-project override disabling npmPlug removes `-e <npmPlug.Path>` from Pi ExtraArgs.
	settingsDisabled := settings.Clone()
	settingsDisabled.ProjectOverrides[ProjectOverrideKey(repo)] = domain.ProjectExtensionOverride{
		Plugins: map[string]bool{ManagedPluginKey(npmPlug.ID): false},
	}
	piProfDisabled, _, err := Materialize(MaterializeOptions{
		DataDir:     dataDir,
		HomeDir:     home,
		Worktree:    repo,
		ProjectPath: repo,
		Runtime:     "pi",
		Settings:    settingsDisabled,
	})
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(strings.Join(piProfDisabled.ExtraArgs, " "), npmPlug.Path) {
		t.Fatalf("expected project-disabled Pi plugin omitted from ExtraArgs: %v", piProfDisabled.ExtraArgs)
	}

	// 6. Update & Remove strictly inside isolated pi-store.
	updated, err := UpdatePiPackage(context.Background(), dataDir, "pi", npmPlug.Source, npmPlug.Path, nil)
	if err != nil || updated.Version != "1.1.0" {
		t.Fatalf("UpdatePiPackage failed: updated=%+v err=%v", updated, err)
	}
	if err := RemovePiPackage(context.Background(), dataDir, "pi", npmPlug.Source, npmPlug.Path, nil); err != nil {
		t.Fatalf("RemovePiPackage failed: %v", err)
	}
	if _, err := os.Stat(npmPlug.Path); !os.IsNotExist(err) {
		t.Fatalf("expected private Pi package removed from pi-store")
	}

	// 7. CRITICAL 0-INTRUSION CHECK: host ~/.pi/agent files are byte-for-byte untouched!
	gotSettings, _ := os.ReadFile(filepath.Join(hostPi, "settings.json"))
	if string(gotSettings) != hostSettingsOrig {
		t.Fatalf("host ~/.pi/agent/settings.json was mutated!")
	}
	gotGuard, _ := os.ReadFile(hostSinglePath)
	if string(gotGuard) != hostSingleSrc {
		t.Fatalf("host ~/.pi/agent/extensions/guard.ts was mutated!")
	}
}

func TestMaterializeSubagentProfileIsolationAndPiBridgeJS(t *testing.T) {
	home := t.TempDir()
	dataDir := t.TempDir()
	repo := t.TempDir()
	settings := domain.DefaultExtensionSettings()

	for _, rt := range []string{"codex", "agy", "pi"} {
		parentProf, _, err := Materialize(MaterializeOptions{
			DataDir:            dataDir,
			HomeDir:            home,
			Worktree:           repo,
			ProjectPath:        repo,
			Runtime:            rt,
			Settings:           settings,
			EnableWorkspaceMCP: true,
			SkipTrustRPC:       true,
		})
		if err != nil {
			t.Fatalf("%s parent Materialize: %v", rt, err)
		}
		roProf, _, err := Materialize(MaterializeOptions{
			DataDir:            dataDir,
			HomeDir:            home,
			Worktree:           repo,
			ProjectPath:        repo,
			Runtime:            rt,
			Settings:           settings,
			SubagentRole:       "subagent-readonly",
			ReadOnlyPlan:       true,
			EnableWorkspaceMCP: false,
			SkipTrustRPC:       true,
		})
		if err != nil {
			t.Fatalf("%s subagent-readonly Materialize: %v", rt, err)
		}
		if roProf.WorkDir == "" || roProf.WorkDir == parentProf.WorkDir {
			t.Fatalf("%s expected isolated subagent-ro profile dir distinct from parent (%q vs %q)", rt, roProf.WorkDir, parentProf.WorkDir)
		}
		if rt == "codex" && filepath.Base(roProf.WorkDir) != "subagent-ro" {
			t.Fatalf("expected codex subagent-ro dir, got %q", roProf.WorkDir)
		}
		if (rt == "agy" || rt == "pi") && !strings.HasSuffix(roProf.WorkDir, "-sub-ro") {
			t.Fatalf("expected %s -sub-ro dir suffix, got %q", rt, roProf.WorkDir)
		}
	}

	jsBytes, err := buildPiBridgeExtensionJS(nil, "", "", true)
	if err != nil {
		t.Fatal(err)
	}
	js := string(jsBytes)
	if !strings.Contains(js, `if (mode === "subagent-readonly")`) || !strings.Contains(js, `if (!READONLY_TOOLS.has(lowTool))`) {
		t.Fatalf("unexpected Pi bridge JS read-only guard:\n%s", js)
	}
	if nodeExe, err := exec.LookPath("node"); err == nil {
		jsFile := filepath.Join(t.TempDir(), "bridge.mjs")
		if err := os.WriteFile(jsFile, jsBytes, 0o600); err != nil {
			t.Fatal(err)
		}
		if out, err := exec.Command(nodeExe, "--check", jsFile).CombinedOutput(); err != nil {
			t.Fatalf("node --check failed on generated Pi bridge JS: %v\n%s", err, string(out))
		}
	}
}

func TestPiBridgeExtensionBeforeProviderRequestServiceTier(t *testing.T) {
	nodeExe, err := exec.LookPath("node")
	if err != nil {
		t.Skip("node not available on PATH")
	}
	jsBytes, err := buildPiBridgeExtensionJS(nil, "", "", false)
	if err != nil {
		t.Fatal(err)
	}
	tmp := t.TempDir()
	bridgeFile := filepath.Join(tmp, "kephal-bridge.mjs")
	tierFile := filepath.Join(tmp, "turn-tier.txt")
	if err := os.WriteFile(bridgeFile, jsBytes, 0o600); err != nil {
		t.Fatal(err)
	}
	harness := filepath.Join(tmp, "harness.mjs")
	harnessSrc := `
import assert from "node:assert/strict";
import { writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const bridgePath = process.env.BRIDGE_PATH;
const tierPath = process.env.KEPHAL_PI_SERVICE_TIER_FILE;

const handlers = new Map();
const fakePi = {
  on(event, fn) {
    handlers.set(event, fn);
  },
};
const mod = await import(pathToFileURL(bridgePath).href);
mod.default(fakePi);

const beforeReq = handlers.get("before_provider_request");
assert.ok(beforeReq, "before_provider_request handler must be registered");

// 1. Fast (priority) on openai-codex-responses
writeFileSync(tierPath, "priority\n");
let out = await beforeReq(
  { type: "before_provider_request", payload: { model: "gpt-6.2-sol", input: [] } },
  { model: { api: "openai-codex-responses", provider: "openai-codex", id: "gpt-6.2-sol" } },
);
assert.equal(out.service_tier, "priority");

// 2. Dynamic mid-session switch on same process to ultrafast
writeFileSync(tierPath, "ultrafast\n");
out = await beforeReq(
  { type: "before_provider_request", payload: { model: "gpt-6.2-sol", input: [] } },
  { model: { api: "openai-codex-responses", provider: "openai-codex", id: "gpt-6.2-sol" } },
);
assert.equal(out.service_tier, "ultrafast");

// 3. Switch back to default deletes service_tier
writeFileSync(tierPath, "default\n");
out = await beforeReq(
  { type: "before_provider_request", payload: { model: "gpt-6.2-sol", service_tier: "ultrafast", input: [] } },
  { model: { api: "openai-codex-responses", provider: "openai-codex", id: "gpt-6.2-sol" } },
);
assert.equal("service_tier" in out, false);

// 4. Magpie openai-responses model also receives ultrafast
writeFileSync(tierPath, "ultrafast\n");
out = await beforeReq(
  { type: "before_provider_request", payload: { model: "codex/gpt-6.2-sol", input: [] } },
  { model: { api: "openai-responses", provider: "magpie", id: "codex/gpt-6.2-sol" } },
);
assert.equal(out.service_tier, "ultrafast");

// 5. Non-Codex/OpenAI providers (e.g. ollama / anthropic) remain completely untouched
out = await beforeReq(
  { type: "before_provider_request", payload: { model: "glm-5.2:cloud", messages: [] } },
  { model: { api: "openai-completions", provider: "ollama", id: "glm-5.2:cloud" } },
);
assert.equal(out, undefined);
`
	if err := os.WriteFile(harness, []byte(harnessSrc), 0o600); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(nodeExe, harness)
	cmd.Env = append(os.Environ(),
		"BRIDGE_PATH="+bridgeFile,
		"KEPHAL_PI_SERVICE_TIER_FILE="+tierFile,
	)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("Pi bridge before_provider_request harness failed: %v\n%s", err, string(out))
	}
}

func TestOpenCodeGoMaterializeCodexUsesResponsesCompatProxy(t *testing.T) {
	home := t.TempDir()
	dataDir := t.TempDir()
	worktree := t.TempDir()

	openCodeGo := (domain.CustomModelProvider{
		ID:      "opencode-go",
		Name:    "OpenCode Go",
		API:     domain.ProviderAPIMulti,
		BaseURL: "https://opencode.ai/inference/go",
		APIKey:  "oc_sk_secret",
		Enabled: true,
		Agents:  []string{"codex", "pi"},
		Models: []domain.CustomModelEntry{
			{ID: "subq-savant-1.4-free", Name: "SubQ Savant 1.4 Free", Enabled: true, InputImages: true},
		},
	}).Clone()

	for _, interactive := range []bool{false, true} {
		prof, _, err := Materialize(MaterializeOptions{
			DataDir:        dataDir,
			HomeDir:        home,
			Worktree:       worktree,
			ProjectPath:    worktree,
			Runtime:        "codex",
			InteractiveCLI: interactive,
			Settings:       domain.DefaultExtensionSettings(),
			SkipTrustRPC:   true,
			ModelProviders: []domain.CustomModelProvider{openCodeGo},
			ProxyBaseURL:   "http://127.0.0.1:54321",
			ProxyToken:     "tok_local_proxy",
		})
		if err != nil {
			t.Fatalf("Materialize(codex, interactive=%v): %v", interactive, err)
		}
		tomlRaw, err := os.ReadFile(filepath.Join(prof.WorkDir, "config.toml"))
		if err != nil {
			t.Fatal(err)
		}
		tomlStr := string(tomlRaw)
		for _, want := range []string{
			"[model_providers.kephal_opencode_go]",
			`base_url = "http://127.0.0.1:54321/_kephal/codex-provider/opencode-go"`,
			`env_key = "KEPHAL_PROXY_TOKEN"`,
			`wire_api = "responses"`,
		} {
			if !strings.Contains(tomlStr, want) {
				t.Fatalf("interactive=%v expected %q in codex config.toml:\n%s", interactive, want, tomlStr)
			}
		}
		if strings.Contains(tomlStr, "https://opencode.ai/inference/go") {
			t.Fatalf("interactive=%v expected OpenCode Go routed via local compat proxy, not direct:\n%s", interactive, tomlStr)
		}
		hasProxyToken := false
		for _, kv := range prof.Env {
			if kv.Key == "KEPHAL_PROXY_TOKEN" && kv.Value == "tok_local_proxy" {
				hasProxyToken = true
			}
			if kv.Key == "KEPHAL_PROVIDER_OPENCODE_GO_API_KEY" {
				t.Fatalf("interactive=%v did not expect raw upstream API key env when proxied", interactive)
			}
		}
		if !hasProxyToken {
			t.Fatalf("interactive=%v expected KEPHAL_PROXY_TOKEN in env, got %+v", interactive, prof.Env)
		}
	}
}
