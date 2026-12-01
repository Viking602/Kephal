package ui

import (
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"

	"vortex/internal/app"
	"vortex/internal/domain"
	agent "vortex/internal/runtime"
)

func TestLocalMagpieCatalogConnectsAllModelsToSelectedAgents(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.ReduceMotion = true
	s.openSettings(10, "")
	s.probes["agy"] = agent.Info{Available: true, Models: []domain.ModelInfo{
		{ID: "agy-native-fixture", Name: "AGY native fixture"},
	}}
	st := &app.MagpieStatus{Installed: true, BaseURL: "http://127.0.0.1:3425"}
	s.mp.magpieStatus = st
	tt := ui.NewTester(s.view, 1360, 880)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	settleFrames(t, tt, 400*time.Millisecond)

	s.mp.catalogQuery = "agy-native-fixture"
	tt.Frame()
	if !tt.HasText("AGY native fixture") {
		t.Fatal("the overview should include native AGY models")
	}
	mustClick(t, tt, s.tr("Magpie (Local Gateway)"))
	if !tt.HasText(s.tr("Not running")) {
		t.Fatal("an installed but offline gateway should display its status")
	}
	mustClick(t, tt, s.tr("Configure gateway"))
	if !s.mp.wizardOpen || s.mp.wizardStep != 2 {
		t.Fatal("configuring the detected gateway should open the connection wizard")
	}
	s.closeAddProviderWizard()

	st.Running = true
	for i := 0; i < 505; i++ {
		st.Models = append(st.Models, domain.CustomModelEntry{
			ID: fmt.Sprintf("magpie/fixture-%03d", i), Name: fmt.Sprintf("Fixture %03d", i), Enabled: true,
		})
	}
	st.ModelCount = len(st.Models)
	st.Version = "0.1.5235"
	s.selectModelProvider(modelCatalogID)
	settleFrames(t, tt, 300*time.Millisecond)
	saveShotIfRequested(t, "model-providers-magpie-idle", tt.Image())
	mustClick(t, tt, s.tr("Magpie (Local Gateway)"))
	settleFrames(t, tt, 300*time.Millisecond)
	s.mp.catalogList.ScrollTo(len(st.Models)-1, ui.End)
	settleFrames(t, tt, 150*time.Millisecond)
	if !tt.HasText("Fixture 504") {
		t.Fatal("the complete discovery list should scroll past the old 80-model limit")
	}
	saveShotIfRequested(t, "model-catalog-magpie", tt.Image())
	mustClick(t, tt, s.tr("Connect all models"))
	if len(s.runtimeSettings.ModelProviders) != 1 || len(s.runtimeSettings.ModelProviders[0].Models) != len(st.Models) {
		t.Fatal("one-click connect should save the entire discovered catalog")
	}
	prov := s.runtimeSettings.ModelProviders[0]
	lastID := domain.CustomModelQualifiedID(prov.ID, st.Models[len(st.Models)-1].ID)
	for _, rt := range []string{"codex", "claude", "pi", "dim"} {
		if m, ok := s.findModel(rt, lastID); !ok || m.CustomProviderID != prov.ID {
			t.Fatalf("%s picker did not receive the selected provider's complete catalog", rt)
		}
	}
	if _, ok := s.findModel("agy", lastID); ok {
		t.Fatal("AGY must keep its native model catalog")
	}

	oldProbe := s.probes["codex"]
	last := len(st.Models) - 1
	s.settingsDraft.ModelProviders[0].Models[last].Agents = []string{"pi"}
	s.saveModelProvidersDraft()
	s.applyRuntimeProbe("codex", oldProbe)
	if _, ok := s.findModel("codex", lastID); ok {
		t.Fatal("a stale probe must not restore a model removed from Codex")
	}
	if _, ok := s.findModel("pi", lastID); !ok {
		t.Fatal("the model should remain available to the assigned Pi agent")
	}
}

func TestSettingsModelProvidersPageRendersCleanly(t *testing.T) {
	for _, appearance := range []string{"light", "dark"} {
		s := demoDesktop()
		s.prefs.Language = "zh-Hans"
		s.prefs.Theme = "spring-missive"
		s.prefs.Appearance = appearance
		s.openSettings(10, "")
		s.mp.codexHostAuth = &agent.AccountInfo{
			LoggedIn:   true,
			AuthMethod: "chatgpt",
			Email:      "user@example.com",
			Plan:       "Plus",
		}
		s.probes["codex"] = agent.Info{
			Name:      "Codex",
			Available: true,
			Models: []domain.ModelInfo{
				{ID: "gpt-5.4", Name: "GPT-5.4"},
				{ID: "gpt-5.3-codex", Name: "GPT-5.3 Codex"},
			},
		}

		ds := domain.CustomModelProvider{
			ID:      "deepseek",
			Name:    "DeepSeek",
			API:     domain.ProviderAPIOpenAICompletions,
			BaseURL: "https://api.deepseek.com/v1",
			APIKey:  "sk-1234567890abcd",
			Enabled: true,
			Agents:  []string{"pi", "codex", "dim"},
			Models: []domain.CustomModelEntry{
				{ID: "deepseek-chat", Name: "DeepSeek V3", Enabled: true, ContextWindow: 128_000},
				{ID: "deepseek-reasoner", Name: "DeepSeek R1", Enabled: true, Reasoning: true, Agents: []string{"pi", "dim"}},
			},
		}
		ant := domain.CustomModelProvider{
			ID:      "anthropic-compat",
			Name:    "Anthropic Proxy",
			API:     domain.ProviderAPIAnthropic,
			BaseURL: "https://claude-proxy.example.com",
			APIKey:  "sk-ant-1234",
			Headers: map[string]string{"X-Team": "core"},
			Enabled: true,
			Agents:  []string{"claude", "pi", "dim"},
			Models: []domain.CustomModelEntry{
				{ID: "claude-sonnet-4-6", Name: "Claude Sonnet 4.6", Enabled: true, Reasoning: true, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortMax}},
			},
		}
		mag := domain.CustomModelProvider{
			ID:      "magpie",
			Name:    "Magpie (Local Gateway)",
			API:     domain.ProviderAPIMagpie,
			BaseURL: "http://127.0.0.1:3425",
			Enabled: true,
			Agents:  []string{"codex", "claude", "pi", "dim"},
			Models: []domain.CustomModelEntry{
				{ID: "group/daily-coding", Name: "Daily Coding", Enabled: true, Reasoning: true, IsGroup: true, ContextWindow: 200_000},
				{ID: "claude/claude-opus-4-6", Name: "Claude Opus 4.6", Enabled: true, Reasoning: true, NativeEndpoints: []string{"/v1/messages"}, ContextWindow: 200_000},
			},
		}
		s.mp.magpieStatus = &app.MagpieStatus{
			Installed:  true,
			Running:    true,
			BaseURL:    "http://127.0.0.1:3425",
			Version:    "0.42.0",
			LatencyMs:  4,
			ModelCount: 5,
			GroupCount: 2,
			QuotaCount: 3,
			Models: []domain.CustomModelEntry{
				{ID: "group/daily-coding", Name: "Daily Coding", Enabled: true, Reasoning: true, IsGroup: true},
				{ID: "deepseek/deepseek-v4-pro", Name: "DeepSeek V4 Pro", Enabled: true, Reasoning: true},
			},
		}
		s.runtimeSettings.ModelProviders = []domain.CustomModelProvider{ds, ant, mag}
		s.settingsDraft.ModelProviders = []domain.CustomModelProvider{ds.Clone(), ant.Clone(), mag.Clone()}

		tt := ui.NewTester(s.view, 1280, 860)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})

		// 1. Built-in OpenAI (Codex) unified detail view & Agent Compatibility strip
		s.selectModelProvider(builtinCodexProviderID)
		settleFrames(t, tt, 300*time.Millisecond)
		for _, want := range []string{
			"模型与供应商",
			"筛选 Agent",
			"OpenAI (Codex)",
			"user@example.com",
			"同步 Codex 至 Pi",
			"DeepSeek",
			"Anthropic Proxy",
			"DimAgent",
			"Claude Code",
		} {
			if !tt.HasText(want) {
				t.Fatalf("appearance=%s builtin codex view missing %q; got=%v", appearance, want, tt.Texts())
			}
		}
		assertNoIneligibleAgentInModelProviders(t, appearance, "compat-strip", tt.Texts(), "筛选 Agent")
		saveShotIfRequested(t, "model-providers-"+appearance, tt.Image())

		// 2. OpenAI Chat custom provider detail editor (Codex bridge + Dim RPC direct notices)
		s.selectModelProvider("deepseek")
		tt.Frame()
		for _, want := range []string{
			"DeepSeek",
			"测试连接",
			"DeepSeek V3",
			"DeepSeek R1",
		} {
			if !tt.HasText(want) {
				t.Fatalf("appearance=%s custom detail view missing %q; got=%v", appearance, want, tt.Texts())
			}
		}
		assertNoIneligibleAgentInModelProviders(t, appearance, "deepseek-detail", tt.Texts(), "供应商列表")

		// 3. Anthropic-compatible provider detail editor (Claude + Pi + DimAgent + Custom Headers + Inline Model Editor)
		s.selectModelProvider("anthropic-compat")
		s.mp.headersOpen = true
		s.mp.editingModelIdx = 1
		tt.Frame()
		for _, want := range []string{
			"Anthropic Proxy",
			"Claude Sonnet 4.6",
			"自定义请求头 (HTTP Headers) (1)",
			"X-Team",
			"上下文窗口",
			"最大输出 Token",
			"思考档位:",
		} {
			if !tt.HasText(want) {
				t.Fatalf("appearance=%s anthropic detail view missing %q; got=%v", appearance, want, tt.Texts())
			}
		}

		// 3b. Magpie Gateway detail view (version badge, Sync Magpie, pooled accounts, per-agent auto-routes, Group badge)
		s.selectModelProvider("magpie")
		tt.Frame()
		for _, want := range []string{
			"Magpie 多协议本地网关",
			"同步 Magpie",
			"v0.42.0",
			"Daily Coding",
			"分组",
			"Claude Opus 4.6",
		} {
			if !tt.HasText(want) {
				t.Fatalf("appearance=%s magpie detail view missing %q; got=%v", appearance, want, tt.Texts())
			}
		}

		// 4. 3-Step Add Provider Wizard: Step 1 -> Step 2 -> Step 3
		s.openAddProviderWizard()
		tt.Frame()
		for _, want := range []string{
			"1. 选择供应商",
			"2. 连接并测试",
			"3. 选择模型",
			"已在本机检测到",
			"Magpie (本地网关)",
			"Anthropic 协议供应商",
			"智谱 GLM",
			"Kimi 编程版",
			"API 密钥供应商",
			"本地与自定义接口",
			"OpenRouter",
			"Ollama (Local)",
		} {
			if !tt.HasText(want) {
				t.Fatalf("appearance=%s wizard step 1 missing %q; got=%v", appearance, want, tt.Texts())
			}
		}
		assertNoIneligibleAgentInModelProviders(t, appearance, "wizard-step-1", tt.Texts(), "添加供应商向导")

		// Remove existing magpie draft so openDetectedMagpieWizard opens Step 2 fresh for Magpie.
		s.settingsDraft.ModelProviders = s.settingsDraft.ModelProviders[:2]
		s.openDetectedMagpieWizard()
		tt.Frame()
		for _, want := range []string{
			"Magpie (本地网关)",
			"测试连接",
			"下一步：选择模型",
		} {
			if !tt.HasText(want) {
				t.Fatalf("appearance=%s magpie wizard step 2 missing %q; got=%v", appearance, want, tt.Texts())
			}
		}
		s.mp.wizardStep = 3
		tt.Frame()
		for _, want := range []string{"完成并保存", "Daily Coding", "分组"} {
			if !tt.HasText(want) {
				t.Fatalf("appearance=%s magpie wizard step 3 missing %q; got=%v", appearance, want, tt.Texts())
			}
		}

		presets := domain.BuiltinProviderPresets()
		var dsPreset domain.CustomProviderPreset
		for _, pre := range presets {
			if pre.ID == "deepseek" {
				dsPreset = pre
				break
			}
		}
		s.startWizardStep2FromPreset(dsPreset)
		tt.Frame()
		for _, want := range []string{"测试连接", "下一步：选择模型"} {
			if !tt.HasText(want) {
				t.Fatalf("appearance=%s wizard step 2 missing %q; got=%v", appearance, want, tt.Texts())
			}
		}

		s.mp.wizardStep = 3
		tt.Frame()
		for _, want := range []string{"完成并保存", "DeepSeek V3"} {
			if !tt.HasText(want) {
				t.Fatalf("appearance=%s wizard step 3 missing %q; got=%v", appearance, want, tt.Texts())
			}
		}
	}
}

func assertNoIneligibleAgentInModelProviders(t *testing.T, appearance, stage string, texts []string, anchor string) {
	t.Helper()
	tabStart := -1
	for i, txt := range texts {
		if txt == anchor {
			tabStart = i
			break
		}
	}
	if tabStart < 0 {
		t.Fatalf("appearance=%s stage=%s could not locate anchor %q in texts: %v", appearance, stage, anchor, texts)
	}
	for _, txt := range texts[tabStart:] {
		if txt == "Antigravity" || txt == "AGY" {
			t.Fatalf("appearance=%s stage=%s unexpected ineligible agent %q inside Model Providers tab", appearance, stage, txt)
		}
	}
}

func TestPiAccountCardShowsOpenAIBridgeNotAnthropic(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.openSettings(1, "pi")
	s.probes["pi"] = agent.Info{
		Name:      "pi",
		Available: true,
		Version:   "0.67.2",
		Account: &agent.AccountInfo{
			LoggedIn:   true,
			AuthMethod: "codex_bridge",
			Email:      "viking962@icloud.com",
			Plan:       "Plus",
		},
		Models: []domain.ModelInfo{
			{ID: "openai-codex/gpt-5.4", Name: "GPT-5.4"},
			{ID: "openai-codex/gpt-5.3-codex", Name: "GPT-5.3 Codex"},
		},
	}

	tt := ui.NewTester(s.view, 1280, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	for _, want := range []string{
		"viking962@icloud.com",
		"Codex 桥接",
		"OpenAI 账号 · 已复用 Codex 认证与模型",
		"已接入来源",
		"OpenAI (Codex) · 2 个模型",
	} {
		if !tt.HasText(want) {
			t.Fatalf("Pi account card missing expected text %q; got=%v", want, tt.Texts())
		}
	}
	for _, bad := range []string{"Plus", "Pro", "Anthropic OAuth", "Anthropic OAuth 账号", "openai-codex"} {
		if tt.HasText(bad) {
			t.Fatalf("Pi account card should NOT render %q; got=%v", bad, tt.Texts())
		}
	}
}

func TestModelProvidersDraftAddAndSave(t *testing.T) {
	s := demoDesktop()
	s.ensureSettingsInit()
	s.writes = nil // local headless save

	presets := domain.BuiltinProviderPresets()
	var openrouter domain.CustomProviderPreset
	for _, p := range presets {
		if p.ID == "openrouter" {
			openrouter = p
			break
		}
	}
	s.addProviderFromPreset(openrouter)
	if len(s.settingsDraft.ModelProviders) != 1 || s.settingsDraft.ModelProviders[0].ID != "openrouter" {
		t.Fatalf("expected openrouter added, got %+v", s.settingsDraft.ModelProviders)
	}
	if !s.modelProvidersDirty() {
		t.Fatalf("expected draft to be dirty after adding preset")
	}

	s.mp.newModelID = "qwen/qwen3-coder"
	s.mp.newModelName = "Qwen3 Coder"
	s.mp.newModelCtx = "256000"
	s.mp.newModelReason = true
	s.mp.newModelAgents = []string{"pi"}
	s.commitManualModelAdd(0)

	models := s.settingsDraft.ModelProviders[0].Models
	last := models[len(models)-1]
	if last.ID != "qwen/qwen3-coder" || last.ContextWindow != 256000 || !last.Reasoning {
		t.Fatalf("unexpected manually added model: %+v", last)
	}

	s.saveModelProvidersDraft()
	if s.modelProvidersDirty() {
		t.Fatalf("expected dirty flag cleared after saveModelProvidersDraft")
	}
	if len(s.runtimeSettings.ModelProviders) != 1 || len(s.runtimeSettings.ModelProviders[0].Models) != len(models) {
		t.Fatalf("expected saved runtimeSettings updated, got %+v", s.runtimeSettings.ModelProviders)
	}

	// Verify duplicate provider and smart Magpie catalog merge preserve user toggles.
	s.duplicateModelProviderAt(0)
	if len(s.settingsDraft.ModelProviders) != 2 || s.settingsDraft.ModelProviders[1].ID != "openrouter-copy" {
		t.Fatalf("expected duplicated provider openrouter-copy, got %+v", s.settingsDraft.ModelProviders)
	}

	s.settingsDraft.ModelProviders = append(s.settingsDraft.ModelProviders, (domain.CustomModelProvider{
		ID:      "magpie",
		Name:    "Magpie",
		API:     domain.ProviderAPIMagpie,
		BaseURL: "http://127.0.0.1:3425",
		Enabled: true,
		Models: []domain.CustomModelEntry{
			{ID: "claude/claude-opus-4-6", Name: "Old Label", Enabled: false, Agents: []string{"claude", "pi"}},
		},
	}).Clone())
	added, updated := s.mergeMagpieCatalogIntoProvider(2, []domain.CustomModelEntry{
		{ID: "claude/claude-opus-4-6", Name: "Claude Opus 4.6", Enabled: true, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortHigh, domain.EffortMax}, NativeEndpoints: []string{"/v1/messages"}},
		{ID: "group/daily-coding", Name: "Daily Coding", Enabled: true, IsGroup: true},
	})
	if added != 1 || updated != 1 {
		t.Fatalf("expected mergeMagpieCatalogIntoProvider added=1 updated=1, got added=%d updated=%d", added, updated)
	}
	merged := s.settingsDraft.ModelProviders[2].Models
	if merged[0].Enabled || merged[0].Name != "Claude Opus 4.6" || !merged[0].PrefersAnthropicNative() {
		t.Fatalf("expected existing model to keep Enabled=false while updating metadata: %+v", merged[0])
	}
	if !merged[1].Enabled || !merged[1].IsRoutingGroup() {
		t.Fatalf("expected newly merged Magpie routing group enabled: %+v", merged[1])
	}
}

func TestModelStudioAlternatePiCodexTarget(t *testing.T) {
	s := demoDesktop()
	s.probes = map[string]agent.Info{
		"codex": {
			Name:      "Codex",
			Available: true,
			Models: []domain.ModelInfo{
				{ID: "gpt-5.4", Name: "GPT-5.4"},
				{ID: "deepseek/deepseek-chat", Name: "DeepSeek V3"},
			},
		},
		"pi": {
			Name:      "Pi",
			Available: true,
			Models: []domain.ModelInfo{
				{ID: "openai-codex/gpt-5.4", Name: "GPT-5.4"},
				{ID: "deepseek/deepseek-chat", Name: "DeepSeek V3"},
				{ID: "deepseek/deepseek-reasoner", Name: "DeepSeek R1"},
				{ID: "anthropic-proxy/claude-sonnet-4-6", Name: "Claude Sonnet 4.6"},
			},
		},
		"dim": {
			Name:      "DimAgent",
			Available: true,
			Models: []domain.ModelInfo{
				{ID: "deepseek/deepseek-reasoner", Name: "DeepSeek R1"},
				{ID: "anthropic-proxy/claude-sonnet-4-6", Name: "Claude Sonnet 4.6"},
			},
		},
		"claude": {
			Name:      "Claude Code",
			Available: true,
			Models: []domain.ModelInfo{
				{ID: "claude-sonnet-4-5", Name: "Claude Sonnet 4.5"},
				{ID: "anthropic-proxy/claude-sonnet-4-6", Name: "Claude Sonnet 4.6"},
			},
		},
		"agy": {
			Name:      "AGY",
			Available: true,
			Models: []domain.ModelInfo{
				{ID: "deepseek/deepseek-chat", Name: "DeepSeek V3"},
			},
		},
	}

	// Native Codex -> bridged Pi
	if rt, mid, ok := s.alternatePiCodexTarget("codex", domain.ModelInfo{ID: "gpt-5.4"}); !ok || rt != "pi" || mid != "openai-codex/gpt-5.4" {
		t.Fatalf("codex->pi failed: rt=%q mid=%q ok=%v", rt, mid, ok)
	}
	// Bridged Pi -> native Codex
	if rt, mid, ok := s.alternatePiCodexTarget("pi", domain.ModelInfo{ID: "openai-codex/gpt-5.4"}); !ok || rt != "codex" || mid != "gpt-5.4" {
		t.Fatalf("pi->codex failed: rt=%q mid=%q ok=%v", rt, mid, ok)
	}
	// Shared custom model Pi <-> Codex
	if rt, mid, ok := s.alternatePiCodexTarget("pi", domain.ModelInfo{ID: "deepseek/deepseek-chat"}); !ok || rt != "codex" || mid != "deepseek/deepseek-chat" {
		t.Fatalf("custom pi->codex failed: rt=%q mid=%q ok=%v", rt, mid, ok)
	}
	if rt, mid, ok := s.alternatePiCodexTarget("codex", domain.ModelInfo{ID: "deepseek/deepseek-chat"}); !ok || rt != "pi" || mid != "deepseek/deepseek-chat" {
		t.Fatalf("custom codex->pi failed: rt=%q mid=%q ok=%v", rt, mid, ok)
	}
	// Shared custom OpenAI model Pi <-> DimAgent
	if rt, mid, ok := s.alternatePiCodexTarget("pi", domain.ModelInfo{ID: "deepseek/deepseek-reasoner"}); !ok || rt != "dim" || mid != "deepseek/deepseek-reasoner" {
		t.Fatalf("custom pi->dim failed: rt=%q mid=%q ok=%v", rt, mid, ok)
	}
	if rt, mid, ok := s.alternatePiCodexTarget("dim", domain.ModelInfo{ID: "deepseek/deepseek-reasoner"}); !ok || rt != "pi" || mid != "deepseek/deepseek-reasoner" {
		t.Fatalf("custom dim->pi failed: rt=%q mid=%q ok=%v", rt, mid, ok)
	}
	// Shared custom Anthropic model Claude <-> Pi / DimAgent
	if rt, mid, ok := s.alternatePiCodexTarget("claude", domain.ModelInfo{ID: "anthropic-proxy/claude-sonnet-4-6"}); !ok || (rt != "pi" && rt != "dim") || mid != "anthropic-proxy/claude-sonnet-4-6" {
		t.Fatalf("custom claude->pi/dim failed: rt=%q mid=%q ok=%v", rt, mid, ok)
	}
	if rt, mid, ok := s.alternatePiCodexTarget("pi", domain.ModelInfo{ID: "anthropic-proxy/claude-sonnet-4-6"}); !ok || (rt != "claude" && rt != "dim") || mid != "anthropic-proxy/claude-sonnet-4-6" {
		t.Fatalf("custom pi->claude/dim failed: rt=%q mid=%q ok=%v", rt, mid, ok)
	}
	// Built-in bare Claude model -> no alternate
	if _, _, ok := s.alternatePiCodexTarget("claude", domain.ModelInfo{ID: "claude-sonnet-4-5"}); ok {
		t.Fatalf("expected no alternate for native bare claude model")
	}
	// Ineligible runtime (agy) -> never offers alternate
	if _, _, ok := s.alternatePiCodexTarget("agy", domain.ModelInfo{ID: "deepseek/deepseek-chat"}); ok {
		t.Fatalf("expected no alternate for ineligible agy runtime")
	}
}

func TestModelProvidersAgentScopePopoverAndNarrowLayout(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.ReduceMotion = true
	s.openSettings(10, "")

	ds := domain.CustomModelProvider{
		ID:      "deepseek",
		Name:    "DeepSeek",
		API:     domain.ProviderAPIOpenAICompletions,
		BaseURL: "https://api.deepseek.com/v1",
		APIKey:  "sk-1234567890abcd",
		Enabled: true,
		Agents:  []string{"codex", "pi", "dim"},
		Models: []domain.CustomModelEntry{
			{ID: "deepseek-chat", Name: "DeepSeek V3", Enabled: true, ContextWindow: 128_000},
		},
	}
	s.runtimeSettings.ModelProviders = []domain.CustomModelProvider{ds}
	s.settingsDraft.ModelProviders = []domain.CustomModelProvider{ds.Clone()}
	s.selectModelProvider("deepseek")

	tt := ui.NewTester(s.view, 1280, 960)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	settleFrames(t, tt, 300*time.Millisecond)

	// Clicking the per-model Agent Scope pill opens the checklist popover and guards Settings Esc close.
	mustClick(t, tt, s.tr("Provider default"))
	if !s.mp.modelAgentPopOpen || !s.hasSettingsChildOverlay() {
		t.Fatalf("expected model agent scope popover open and registered in hasSettingsChildOverlay")
	}
	if !tt.HasText(s.tr("Agent scope")) {
		t.Fatalf("expected Agent scope popover header; texts=%v", tt.Texts())
	}

	// Switching provider closes the popover cleanly.
	s.selectModelProvider(modelCatalogID)
	if s.mp.modelAgentPopOpen {
		t.Fatalf("expected popover closed after switching provider")
	}

	// Narrow viewport renders all key Model Providers states cleanly.
	ttNarrow := ui.NewTester(s.view, 760, 860)
	ttNarrow.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	s.selectModelProvider("deepseek")
	settleFrames(t, ttNarrow, 300*time.Millisecond)
	if !ttNarrow.HasText("DeepSeek") || !ttNarrow.HasText("DeepSeek V3") {
		t.Fatalf("narrow detail view missing expected provider/model text; got=%v", ttNarrow.Texts())
	}
	s.openAddProviderWizard()
	ttNarrow.Frame()
	if !ttNarrow.HasText("1. 选择供应商") {
		t.Fatalf("narrow wizard view missing step 1; got=%v", ttNarrow.Texts())
	}
}

func TestPiChatGPTFastAndUltrafastSpeedTierUI(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.ReduceMotion = true
	s.probes["pi"] = agent.Info{
		Name:      "pi",
		Available: true,
		Models: []domain.ModelInfo{
			{
				ID:                 "openai-codex/gpt-6.2-sol",
				Name:               "GPT-6.2-Sol (openai-codex)",
				Efforts:            []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortMax},
				DefaultEffort:      domain.EffortHigh,
				DefaultServiceTier: domain.TierStandard,
				ServiceTiers: []domain.ServiceTierOption{
					{Tier: domain.TierStandard, Name: "Standard"},
					{Tier: domain.TierFast, Name: "Fast"},
					{Tier: domain.TierUltrafast, Name: "Ultrafast"},
				},
			},
			{
				ID:                 "openai-codex/gpt-6.2-astra",
				Name:               "GPT-6.2-Astra (openai-codex)",
				Efforts:            []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh},
				DefaultEffort:      domain.EffortMedium,
				DefaultServiceTier: domain.TierStandard,
				ServiceTiers: []domain.ServiceTierOption{
					{Tier: domain.TierStandard, Name: "Standard"},
					{Tier: domain.TierFast, Name: "Fast"},
				},
			},
			{
				ID:   "ollama/glm-5.2:cloud",
				Name: "glm-5.2:cloud (ollama)",
			},
		},
	}

	// 1. Existing thread on Pi openai-codex/gpt-6.2-sol supports Fast and Ultrafast switching.
	rtPi := "pi"
	mSol := "openai-codex/gpt-6.2-sol"
	s.updateThreadConfig(s.selected, &rtPi, &mSol, nil, nil, nil)
	tt := ui.NewTester(s.view, 1280, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	s.composerSpeedMenuOpen = true
	tt.Frame()
	if !tt.HasText("快速") || !tt.HasText("超快") {
		t.Fatalf("expected Pi openai-codex/gpt-6.2-sol speed popover to offer Fast and Ultrafast; texts=%v", tt.Texts())
	}
	mustClick(t, tt, "超快")
	if cur, ok := s.current(); !ok || cur.ServiceTier != domain.TierUltrafast {
		t.Fatalf("expected Pi thread ServiceTier updated to ultrafast, got %+v", cur)
	}

	s.composerSpeedMenuOpen = true
	tt.Frame()
	mustClick(t, tt, "快速")
	if cur, ok := s.current(); !ok || cur.ServiceTier != domain.TierFast {
		t.Fatalf("expected Pi thread ServiceTier updated to fast, got %+v", cur)
	}

	// 2. Switching to Pi openai-codex/gpt-6.2-astra only offers Standard + Fast (no Ultrafast).
	mAstra := "openai-codex/gpt-6.2-astra"
	s.updateThreadConfig(s.selected, &rtPi, &mAstra, nil, nil, nil)
	s.composerSpeedMenuOpen = true
	tt.Frame()
	if !tt.HasText("快速") || tt.HasText("超快") {
		t.Fatalf("expected Pi openai-codex/gpt-6.2-astra to offer Fast without Ultrafast")
	}
	s.composerSpeedMenuOpen = false

	// 3. Switching to non-ChatGPT Pi model (ollama/glm-5.2:cloud) disables speed popover cleanly.
	mOllama := "ollama/glm-5.2:cloud"
	s.updateThreadConfig(s.selected, &rtPi, &mOllama, nil, nil, nil)
	s.composerSpeedMenuOpen = true
	tt.Frame()
	if s.composerSpeedMenuOpen {
		t.Fatalf("expected speed menu closed/disabled on non-speed-tier Ollama Pi model")
	}

	// 4. Settings -> Agent Providers -> Pi exposes Speed Tier selector and marks settings dirty on change.
	s.openSettings(1, "pi")
	settleFrames(t, tt, 300*time.Millisecond)
	if !tt.HasText(s.tr("Speed tier")) {
		t.Fatalf("expected Settings -> Agent Providers -> Pi to show Speed tier row")
	}
	mustClick(t, tt, "超快")
	if s.settingsDraft.ConfigFor("pi").ServiceTier != domain.TierUltrafast {
		t.Fatalf("expected Pi draft ServiceTier updated to ultrafast, got %q", s.settingsDraft.ConfigFor("pi").ServiceTier)
	}
	if !s.settingsDirty() {
		t.Fatalf("expected settingsDirty() to detect Pi ServiceTier change")
	}
}

func TestDimSpeedTierAndNoAlternateAgentPillInPicker(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.ReduceMotion = true
	s.probes["pi"] = agent.Info{
		Name:      "pi",
		Available: true,
		Models: []domain.ModelInfo{
			{ID: "openai-codex/gpt-6.2-sol", Name: "GPT-6.2-Sol (openai-codex)"},
		},
	}
	s.probes["dim"] = agent.Info{
		Name:      "DimAgent",
		Available: true,
		Models: []domain.ModelInfo{
			{
				ID:                 "magpie/codex/gpt-6.2-sol",
				Name:               "GPT-6.2-Sol · ChatGPT",
				CustomProviderID:   "magpie",
				ResolvedID:         "codex/gpt-6.2-sol",
				Efforts:            []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortMax},
				DefaultEffort:      domain.EffortHigh,
				DefaultServiceTier: domain.TierStandard,
				ServiceTiers: []domain.ServiceTierOption{
					{Tier: domain.TierStandard, Name: "Standard"},
					{Tier: domain.TierFast, Name: "Fast"},
					{Tier: domain.TierUltrafast, Name: "Ultrafast"},
				},
			},
			{
				ID:               "magpie/yylx/claude-opus-5-5",
				Name:             "Claude Opus 5.5 · 鱼鱼连线",
				CustomProviderID: "magpie",
				ResolvedID:       "yylx/claude-opus-5-5",
			},
		},
	}

	// 1. In Model Picker under Codex tab, selected GPT-6.2-Sol must NOT render another agent's pill ("Pi").
	// Note: "Pi" appears once on the left Agent Rail icon button label, never inside the model list after the header.
	s.modelPopOpen = true
	s.modelProviderTab = "codex"
	tt := ui.NewTester(s.view, 1280, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	texts := tt.Texts()
	listStart := -1
	for i, txt := range texts {
		if strings.Contains(txt, "个模型") {
			listStart = i + 1
			break
		}
	}
	if listStart < 0 {
		t.Fatalf("expected Codex model list header in Model Picker; texts=%v", texts)
	}
	hasEffortCount := false
	for _, txt := range texts[listStart:] {
		if txt == "6 档" {
			hasEffortCount = true
		}
		if txt == "Pi" || txt == "DimAgent" || txt == "Claude Code" || txt == "AGY" || strings.Contains(txt, "切换到 Pi") {
			t.Fatalf("Model Picker model rows inside Codex must not display another agent pill (%q); listTexts=%v", txt, texts[listStart:])
		}
	}
	if !hasEffortCount {
		t.Fatalf("expected Codex GPT-6.2-Sol row to keep effort count (6 档); listTexts=%v", texts[listStart:])
	}
	s.modelPopOpen = false

	// 2. DimAgent with Magpie Codex model supports Fast and Ultrafast switching.
	rtDim := "dim"
	mSol := "magpie/codex/gpt-6.2-sol"
	s.updateThreadConfig(s.selected, &rtDim, &mSol, nil, nil, nil)
	s.composerSpeedMenuOpen = true
	tt.Frame()
	if !tt.HasText("快速") || !tt.HasText("超快") {
		t.Fatalf("expected DimAgent magpie/codex/gpt-6.2-sol to offer Fast and Ultrafast; texts=%v", tt.Texts())
	}
	mustClick(t, tt, "超快")
	if cur, ok := s.current(); !ok || cur.ServiceTier != domain.TierUltrafast {
		t.Fatalf("expected DimAgent thread ServiceTier updated to ultrafast, got %+v", cur)
	}

	// 3. DimAgent with non-tiered Claude model disables the speed popover cleanly.
	mClaude := "magpie/yylx/claude-opus-5-5"
	s.updateThreadConfig(s.selected, &rtDim, &mClaude, nil, nil, nil)
	s.composerSpeedMenuOpen = true
	tt.Frame()
	if s.composerSpeedMenuOpen {
		t.Fatalf("expected speed menu closed/disabled on non-tiered DimAgent Claude model")
	}

	// 4. Settings -> Agent Providers -> DimAgent exposes Speed Tier selector.
	s.openSettings(1, "dim")
	settleFrames(t, tt, 300*time.Millisecond)
	if !tt.HasText(s.tr("Speed tier")) {
		t.Fatalf("expected Settings -> Agent Providers -> DimAgent to show Speed tier row")
	}
	mustClick(t, tt, "快速")
	if s.settingsDraft.ConfigFor("dim").ServiceTier != domain.TierFast {
		t.Fatalf("expected DimAgent draft ServiceTier updated to fast, got %q", s.settingsDraft.ConfigFor("dim").ServiceTier)
	}
}
