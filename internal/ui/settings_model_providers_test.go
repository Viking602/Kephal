package ui

import (
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"kephal/internal/app"
	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

func TestLocalMagpieCatalogConnectsAllModelsToSelectedAgents(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.ReduceMotion = true
	s.openSettings(10, "")
	s.probes["agy"] = agent.Info{
		Available: true,
		Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "google", Email: "agy@example.com"},
		Models: []domain.ModelInfo{
			{ID: "agy-native-fixture", Name: "AGY native fixture"},
		},
	}
	// Simulate an unlogged-in Claude Code CLI that returned static models: must NOT appear in sidebar!
	s.probes["claude"] = agent.Info{
		Available: true,
		Account:   &agent.AccountInfo{LoggedIn: false, AuthMethod: "none"},
		Models: []domain.ModelInfo{
			{ID: "opus", Name: "Claude Opus 5.5"},
		},
	}
	st := &app.MagpieStatus{Installed: true, BaseURL: "http://127.0.0.1:3425"}
	s.mp.magpieStatus = st
	tt, viewContext := newUITesterWithContext(s.view, 1360, 880)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	settleFrames(t, tt, 400*time.Millisecond)

	// Offline/unconfigured Magpie must NOT pollute the default provider sidebar as a phantom entry.
	if tt.HasText("Magpie 多协议本地网关") || tt.HasText("未运行") {
		t.Fatalf("unconfigured offline Magpie must not hijack the default provider view; texts=%v", tt.Texts())
	}
	// Cross-agent overview AND duplicate "各 Agent 模型" sidebar section must NOT exist.
	if tt.HasText("跨 Agent 模型总览") || tt.HasText("各 Agent 模型") {
		t.Fatalf("duplicate agent overview section must be removed; texts=%v", tt.Texts())
	}
	// Unlogged-in Claude Code must NOT appear anywhere inside Settings -> Model Providers!
	mpTexts := tt.Texts()
	subIdx := -1
	for i, txt := range mpTexts {
		if txt == "订阅与登录" {
			subIdx = i
			break
		}
	}
	if subIdx < 0 {
		t.Fatalf("expected '订阅与登录' section in Settings -> Model Providers; texts=%v", mpTexts)
	}
	for _, txt := range mpTexts[subIdx:] {
		if strings.Contains(txt, "Claude Code") || strings.Contains(txt, "Claude Opus 5.5") {
			t.Fatalf("unlogged-in Claude Code must NOT appear in Settings -> Model Providers (%q); texts=%v", txt, mpTexts[subIdx:])
		}
	}

	// Switch to logged-in AGY login provider: AGY native model must appear cleanly with AGY-only scope.
	viewContext.Post(func() { s.selectModelProvider(builtinAGYProviderID) })
	settleFrames(t, tt, 150*time.Millisecond)
	if !tt.HasText("AGY native fixture") || !tt.HasText("Google 登录模型仅在 AGY 会话内生效。") {
		t.Fatalf("AGY login provider view should display its native models; texts=%v", tt.Texts())
	}
	saveShotIfRequested(t, "mp-01-agy-exclusive", tt.Image())

	// Magpie is one of the supported presets inside Add Provider.
	st.Running = true
	for i := 0; i < 505; i++ {
		st.Models = append(st.Models, domain.CustomModelEntry{
			ID: fmt.Sprintf("magpie/fixture-%03d", i), Name: fmt.Sprintf("Fixture %03d", i), Enabled: true,
		})
	}
	st.ModelCount = len(st.Models)
	st.Version = "0.1.5235"

	viewContext.Post(func() { s.openAddProviderWizard() })
	settleFrames(t, tt, 200*time.Millisecond)
	if !tt.HasText(s.tr("Custom provider (any API endpoint)")) {
		t.Fatal("Add Provider wizard step 1 should lead with arbitrary custom provider creation")
	}
	if !tt.HasText(s.tr("Magpie (Local Gateway)")) {
		t.Fatal("Magpie should be available as one preset inside Add Provider")
	}
	saveShotIfRequested(t, "mp-02-add-wizard-step1", tt.Image())

	// Search for Magpie so its preset card is visible on screen, then select it.
	viewContext.Post(func() {
		s.mp.wizPresetSearch = "magpie"
		s.bumpMP()
	})
	settleFrames(t, tt, 300*time.Millisecond)
	mustClick(t, tt, "Magpie (Local Gateway)")
	settleFrames(t, tt, 300*time.Millisecond)
	if !s.mp.wizardOpen || s.mp.wizardStep != 2 {
		t.Fatalf("selecting Magpie preset should open Step 2, got open=%v step=%d", s.mp.wizardOpen, s.mp.wizardStep)
	}
	viewContext.Post(func() { s.advanceWizardToStep3() })
	settleFrames(t, tt, 250*time.Millisecond)
	// Scroll virtualized 2-column card list to the final row to ensure all 505 models are reachable.
	rowCount := (len(st.Models) + 1) / 2
	viewContext.Post(func() { s.mp.wizModelList.ScrollTo(rowCount-1, style.End) })
	settleFrames(t, tt, 250*time.Millisecond)
	if !tt.HasText("Fixture 504") {
		t.Fatal("the complete discovery card grid should scroll past the old 80-model limit")
	}
	saveShotIfRequested(t, "mp-03-add-wizard-step3-cards", tt.Image())

	viewContext.Post(func() {
		s.finishAddProviderWizard()
	})
	tt.Frame()
	if len(s.runtimeSettings.ModelProviders) != 1 || len(s.runtimeSettings.ModelProviders[0].Models) != len(st.Models) {
		t.Fatal("finishing wizard should save the entire discovered catalog")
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
	viewContext.Post(func() {
		s.settingsDraft.ModelProviders[0].Models[last].Agents = []string{"pi"}
		s.saveModelProvidersDraft()
		s.applyRuntimeProbe("codex", oldProbe)
	})
	tt.Frame()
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
		s.prefs.Theme = "nebula"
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
				{
					ID:        "gpt-5.4",
					Name:      "GPT-5.4",
					IsDefault: true,
					Efforts:   []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh},
					MaxTokens: 32_768,
					ServiceTiers: []domain.ServiceTierOption{
						{Tier: domain.TierStandard, Name: "Standard"},
						{Tier: domain.TierFast, Name: "Fast"},
					},
				},
				{ID: "gpt-5.3-codex", Name: "GPT-5.3 Codex", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh}},
				{ID: "deepseek/deepseek-chat", Name: "DeepSeek V3", CustomProviderID: "deepseek", ResolvedID: "deepseek-chat", ContextWindow: &domain.ContextWindowInfo{Default: 128_000}, MaxTokens: 8192},
			},
		}
		s.probes["claude"] = agent.Info{
			Name:      "Claude Code",
			Available: true,
			Account: &agent.AccountInfo{
				LoggedIn:   true,
				AuthMethod: "oauth",
				Email:      "claude@example.com",
				Plan:       "Max 5x",
			},
			Models: []domain.ModelInfo{
				{ID: "claude-opus-4-6", Name: "Claude Opus 4.6", IsDefault: true, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortMax}, ContextWindow: &domain.ContextWindowInfo{Default: 200_000}, MaxTokens: 32_768},
				{ID: "claude-sonnet-4-6", Name: "Claude Sonnet 4.6", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh}, ContextWindow: &domain.ContextWindowInfo{Default: 200_000}, MaxTokens: 16_384},
				{ID: "anthropic-compat/claude-sonnet-4-6", Name: "Claude Proxy Sonnet", CustomProviderID: "anthropic-compat", ResolvedID: "claude-sonnet-4-6", ContextWindow: &domain.ContextWindowInfo{Default: 200_000}, MaxTokens: 16_384},
			},
		}
		s.probes["agy"] = agent.Info{
			Name:      "AGY",
			Available: true,
			Account: &agent.AccountInfo{
				LoggedIn:   true,
				AuthMethod: "google",
				Email:      "agy@example.com",
			},
			Models: []domain.ModelInfo{
				{ID: "gemini-4-neon", Name: "Gemini 4 Neon", IsDefault: true, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortMax}, ContextWindow: &domain.ContextWindowInfo{Default: 1_000_000}, MaxTokens: 65_536},
				{ID: "gemini-4-carbon", Name: "Gemini 4 Carbon", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh}, ContextWindow: &domain.ContextWindowInfo{Default: 1_000_000}, MaxTokens: 65_536},
			},
		}
		s.probes["pi"] = agent.Info{
			Name:      "Pi",
			Available: true,
			Models: []domain.ModelInfo{
				{ID: "local-qwen/qwen3-coder", Name: "Qwen3 Coder (Local)", ContextWindow: &domain.ContextWindowInfo{Default: 128_000}, MaxTokens: 16_384},
				{ID: "openai-codex/gpt-5.4", Name: "GPT-5.4", Description: "Codex", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh}, ContextWindow: &domain.ContextWindowInfo{Default: 400_000}, MaxTokens: 32_768},
				{ID: "deepseek/deepseek-chat", Name: "DeepSeek V3", CustomProviderID: "deepseek", ResolvedID: "deepseek-chat", ContextWindow: &domain.ContextWindowInfo{Default: 128_000}, MaxTokens: 8192},
			},
		}

		noTools := false
		ds := domain.CustomModelProvider{
			ID:      "deepseek",
			Name:    "DeepSeek",
			API:     domain.ProviderAPIOpenAICompletions,
			BaseURL: "https://api.deepseek.com/v1",
			APIKey:  "sk-1234567890abcd",
			Enabled: true,
			Agents:  []string{"pi", "codex", "dim"},
			Models: []domain.CustomModelEntry{
				{ID: "deepseek-chat", Name: "DeepSeek V3", Enabled: true, ContextWindow: 128_000, MaxTokens: 8192},
				{ID: "deepseek-reasoner", Name: "DeepSeek R1", Enabled: true, Reasoning: true, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh}, ContextWindow: 128_000, MaxTokens: 16384, InputImages: false, ToolCalling: &noTools, Agents: []string{"pi", "dim"}},
				{ID: "deepseek-vl2", Name: "DeepSeek VL2", Enabled: true, InputImages: true, ContextWindow: 128_000, MaxTokens: 8192},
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
				{ID: "claude-sonnet-4-6", Name: "Claude Sonnet 4.6", Enabled: true, Reasoning: true, InputImages: true, ContextWindow: 200_000, MaxTokens: 16384, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortMax}},
				{ID: "claude-opus-4-6", Name: "Claude Opus 4.6", Enabled: true, Reasoning: true, InputImages: true, ContextWindow: 200_000, MaxTokens: 32768, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortMax}},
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
				{ID: "claude/claude-opus-4-6", Name: "Claude Opus 4.6", Enabled: true, Reasoning: true, InputImages: true, NativeEndpoints: []string{"/v1/messages"}, ContextWindow: 200_000},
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

		tt, viewContext := newUITesterWithContext(s.view, 1360, 880)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})

		// 1. Merged 2-group zero-duplication sidebar: "订阅与登录" (connected accounts ONLY) + "自定义供应商 (3)"
		viewContext.Post(func() { s.selectModelProvider(builtinCodexProviderID) })
		settleFrames(t, tt, 300*time.Millisecond)
		for _, want := range []string{
			"模型与供应商",
			"订阅与登录",
			"自定义供应商 (3)",
			"OpenAI (Codex)",
			"Claude Code",
			"AGY",
			"user@example.com",
			"DeepSeek",
			"Anthropic Proxy",
			"GPT-5.4",
			"视觉",
			"工具调用",
			"400K",
		} {
			if !tt.HasText(want) {
				t.Fatalf("appearance=%s builtin codex view missing %q; got=%v", appearance, want, tt.Texts())
			}
		}
		for _, forbidden := range []string{
			"同步 Codex 至 Pi",
			"同步 Codex 至 Pi / DimAgent",
			"以严格只读方式读取 ~/.codex/auth.json",
		} {
			if tt.HasText(forbidden) {
				t.Fatalf("appearance=%s builtin codex view must NOT display removed sync toggle/description %q; got=%v", appearance, forbidden, tt.Texts())
			}
		}
		// Model cards show compact 24x24 icon-only capability badges (accessibility labels exist
		// for screen readers & hit testing, while full descriptions stay hidden until hover).
		if tt.HasText("深度思考 · 4档（low / medium / high / xhigh）") || tt.HasText("快速 · 支持快速优先推理档位") {
			t.Fatalf("appearance=%s capability hover descriptions must not be visible before hover; got=%v", appearance, tt.Texts())
		}
		if info, ok := tt.AccessNamed("深度思考 · 4档"); !ok || !strings.Contains(info.Description, "low / medium / high / xhigh") {
			t.Fatalf("appearance=%s expected reasoning capability icon with effort tooltip description; ok=%v info=%+v", appearance, ok, info)
		}
		if info, ok := tt.AccessNamed("快速"); !ok || !strings.Contains(info.Description, "快速优先推理") {
			t.Fatalf("appearance=%s expected fast speed capability icon with tooltip description; ok=%v info=%+v", appearance, ok, info)
		}
		if rFast, ok := tt.Find("快速"); !ok || rFast.W > 28 || rFast.H > 28 {
			t.Fatalf("appearance=%s expected compact icon-only fast badge (<=28x28), got ok=%v rect=%+v", appearance, ok, rFast)
		}
		saveShotIfRequested(t, "mp-codex-"+appearance, tt.Image())
		// Hover the reasoning icon badge and verify the hover tooltip appears cleanly.
		if r, ok := tt.Find("深度思考 · 4档"); ok {
			if r.W > 28 || r.H > 28 {
				t.Fatalf("appearance=%s expected compact icon-only reasoning badge (<=28x28), got rect=%+v", appearance, r)
			}
			tt.MoveTo(ui.Point{X: r.X + r.W*0.5, Y: r.Y + r.H*0.5})
			tt.Advance(750 * time.Millisecond)
			if !tt.HasText("深度思考 · 4档（low / medium / high / xhigh）") {
				t.Fatalf("appearance=%s hovering reasoning capability icon did not show tooltip; texts=%v", appearance, tt.Texts())
			}
			saveShotIfRequested(t, "mp-codex-tooltip-"+appearance, tt.Image())
			tt.MoveTo(ui.Point{X: 4, Y: 4})
			tt.Advance(250 * time.Millisecond)
		} else {
			t.Fatalf("appearance=%s could not locate reasoning capability icon for hover test", appearance)
		}
		for _, unwanted := range []string{"各 Agent 模型", "跨 Agent 模型总览", "共享供应商池", "可共享"} {
			if tt.HasText(unwanted) {
				t.Fatalf("appearance=%s must not display duplicate/noisy label %q; got=%v", appearance, unwanted, tt.Texts())
			}
		}

		// 1b. Subscription/Login Provider views: Claude Code (OAuth) & AGY (Google Login)
		viewContext.Post(func() { s.selectModelProvider(builtinClaudeProviderID) })
		settleFrames(t, tt, 200*time.Millisecond)
		for _, want := range []string{
			"Claude Code",
			"OAuth",
			"Max 5x",
			"claude@example.com",
			"OAuth 登录模型仅在 Claude Code 会话内生效。",
			"Claude Opus 4.6",
		} {
			if !tt.HasText(want) {
				t.Fatalf("appearance=%s claude login view missing %q; got=%v", appearance, want, tt.Texts())
			}
		}
		if tt.HasText("Claude Proxy Sonnet") {
			t.Fatalf("appearance=%s Claude OAuth login view must not leak custom provider models", appearance)
		}
		saveShotIfRequested(t, "mp-login-claude-"+appearance, tt.Image())

		viewContext.Post(func() { s.selectModelProvider(builtinAGYProviderID) })
		settleFrames(t, tt, 200*time.Millisecond)
		for _, want := range []string{
			"AGY",
			"Google 登录",
			"agy@example.com",
			"Google 登录模型仅在 AGY 会话内生效。",
			"Gemini 4 Neon",
		} {
			if !tt.HasText(want) {
				t.Fatalf("appearance=%s agy login view missing %q; got=%v", appearance, want, tt.Texts())
			}
		}
		saveShotIfRequested(t, "mp-login-agy-"+appearance, tt.Image())

		// 1c. Unlogged-in official CLI accounts MUST disappear completely from the sidebar.
		savedClaude := s.probes["claude"]
		loggedOutClaude := savedClaude
		loggedOutClaude.Account = &agent.AccountInfo{LoggedIn: false, AuthMethod: "none"}
		viewContext.Post(func() {
			s.probes["claude"] = loggedOutClaude
			s.bumpProbes()
		})
		tt.Frame()
		if tt.HasText("Max 5x") {
			t.Fatalf("appearance=%s unlogged-in Claude Code must be hidden from sidebar; got=%v", appearance, tt.Texts())
		}
		viewContext.Post(func() {
			s.probes["claude"] = savedClaude
			s.bumpProbes()
		})
		tt.Frame()

		// 2. Custom provider detail with Model Cards + Capability Filtering (config collapsed by default)
		viewContext.Post(func() { s.selectModelProvider("deepseek") })
		settleFrames(t, tt, 250*time.Millisecond)
		for _, want := range []string{
			"DeepSeek",
			"测试连接",
			"连接配置",
			"DeepSeek V3",
			"DeepSeek R1",
			"DeepSeek VL2",
			"工具调用",
			"视觉",
			"128K",
		} {
			if !tt.HasText(want) {
				t.Fatalf("appearance=%s custom detail view missing %q; got=%v", appearance, want, tt.Texts())
			}
		}
		if r, ok := tt.Find("深度思考 · 3档"); !ok || r.W > 28 || r.H > 28 {
			t.Fatalf("appearance=%s custom detail card should show compact 24x24 reasoning icon; ok=%v rect=%+v", appearance, ok, r)
		}
		if info, ok := tt.AccessNamed("深度思考 · 3档"); !ok || !strings.Contains(info.Description, "low / medium / high") {
			t.Fatalf("appearance=%s custom detail missing reasoning icon tooltip metadata; ok=%v info=%+v", appearance, ok, info)
		}
		saveShotIfRequested(t, "mp-deepseek-cards-"+appearance, tt.Image())

		// Capability Filter: filter to Vision only -> DeepSeek VL2 stays, DeepSeek V3/R1 filtered out.
		viewContext.Post(func() {
			s.mp.capFilter = "vision"
			s.bumpMP()
		})
		tt.Frame()
		if !tt.HasText("DeepSeek VL2") || tt.HasText("DeepSeek V3") || tt.HasText("DeepSeek R1") {
			t.Fatalf("appearance=%s vision capability filter failed; texts=%v", appearance, tt.Texts())
		}
		viewContext.Post(func() {
			s.mp.capFilter = ""
			s.bumpMP()
		})
		tt.Frame()
		// Inside the custom provider detail pane (after "连接配置"), AGY must never appear as an execution agent.
		assertNoIneligibleAgentInModelProviders(t, appearance, "deepseek-detail", tt.Texts(), "连接配置")

		// 3. Anthropic provider with Inline Model Capability Editor (config collapsed so cards + editor are visible)
		viewContext.Post(func() {
			s.selectModelProvider("anthropic-compat")
			s.mp.editingModelIdx = 1
			s.bumpMP()
		})
		settleFrames(t, tt, 250*time.Millisecond)
		saveShotIfRequested(t, "mp-anthropic-card-edit-"+appearance, tt.Image())

		// Expand Connection Config + Custom Headers as well
		viewContext.Post(func() {
			s.mp.configOpen = true
			s.mp.headersOpen = true
			s.bumpMP()
		})
		settleFrames(t, tt, 250*time.Millisecond)
		for _, want := range []string{
			"Anthropic Proxy",
			"Claude Sonnet 4.6",
			"自定义请求头 (HTTP Headers) (1)",
			"X-Team",
			"编辑模型能力与参数 · claude-sonnet-4-6",
			"上下文窗口",
			"最大输出 Token",
			"思考档位:",
		} {
			if !tt.HasText(want) {
				t.Fatalf("appearance=%s anthropic detail view missing %q; got=%v", appearance, want, tt.Texts())
			}
		}
		saveShotIfRequested(t, "mp-anthropic-edit-"+appearance, tt.Image())

		// 3b. Magpie Gateway as an equal configured provider
		viewContext.Post(func() { s.selectModelProvider("magpie") })
		tt.Frame()
		for _, want := range []string{
			"Magpie 多协议本地网关",
			"同步 Magpie",
			"v0.42.0",
			"Daily Coding",
			"Claude Opus 4.6",
			"Anthropic",
		} {
			if !tt.HasText(want) {
				t.Fatalf("appearance=%s magpie detail view missing %q; got=%v", appearance, want, tt.Texts())
			}
		}
		if r, ok := tt.Find("路由分组"); !ok || r.W > 28 || r.H > 28 {
			t.Fatalf("appearance=%s magpie card should use compact 24x24 routing group icon; ok=%v rect=%+v", appearance, ok, r)
		}
		if info, ok := tt.AccessNamed("路由分组"); !ok || !strings.Contains(info.Description, "多上游") {
			t.Fatalf("appearance=%s magpie card missing routing group icon tooltip metadata; ok=%v info=%+v", appearance, ok, info)
		}

		// 4. Add Provider Wizard: Arbitrary Custom Provider (Chinese name + any endpoint) + Searchable Presets
		viewContext.Post(func() { s.openAddProviderWizard() })
		tt.Frame()
		for _, want := range []string{
			"1. 选择供应商",
			"2. 连接并测试",
			"3. 选择模型",
			"自定义任意供应商（支持任意接口地址）",
			"自定义接入",
			"预设供应商",
			"OpenAI",
			"Anthropic",
			"OpenCode Go",
			"DeepSeek",
			"智谱 GLM",
			"Kimi 编程版",
			"MiniMax",
			"通义千问 (DashScope)",
			"火山方舟 (豆包)",
			"OpenRouter",
			"Ollama (Local)",
			"Magpie (本地网关)",
		} {
			if !tt.HasText(want) {
				t.Fatalf("appearance=%s wizard step 1 missing %q; got=%v", appearance, want, tt.Texts())
			}
		}
		for _, forbidden := range []string{"Anthropic 协议供应商", "DeepSeek (Anthropic 协议)", "OpenCode Go (Anthropic 协议)"} {
			if tt.HasText(forbidden) {
				t.Fatalf("appearance=%s wizard step 1 should unify all presets without %q; got=%v", appearance, forbidden, tt.Texts())
			}
		}
		assertNoIneligibleAgentInModelProviders(t, appearance, "wizard-step-1", tt.Texts(), "添加供应商向导")
		saveShotIfRequested(t, "mp-wizard1-"+appearance, tt.Image())

		// Create an arbitrary custom provider with a pure-Chinese name and save directly.
		viewContext.Post(func() {
			s.startCustomProviderWizard(domain.ProviderAPIOpenAICompletions)
			s.mp.wizDraft.Name = "公司自建中转"
			s.mp.wizDraft.BaseURL = "https://llm-relay.corp.internal/v1"
			s.mp.wizDraft.APIKey = "sk-corp-123456"
			s.bumpMP()
		})
		tt.Frame()
		for _, want := range []string{"测试连接", "直接保存", "下一步：选择模型"} {
			if !tt.HasText(want) {
				t.Fatalf("appearance=%s custom wizard step 2 missing %q; got=%v", appearance, want, tt.Texts())
			}
		}
		viewContext.Post(func() {
			s.advanceWizardToStep3()
			s.mp.wizNewModelID = "corp-coder-r1"
			s.mp.wizNewModelName = "Corp Coder R1"
			s.bumpMP()
		})
		tt.Frame()
		mustClick(t, tt, s.tr("Add model"))
		tt.Frame()
		for _, want := range []string{"完成并保存", "Corp Coder R1"} {
			if !tt.HasText(want) {
				t.Fatalf("appearance=%s custom wizard step 3 missing %q; got=%v", appearance, want, tt.Texts())
			}
		}
		if _, ok := tt.AccessNamed("深度思考"); !ok {
			t.Fatalf("appearance=%s custom wizard step 3 missing reasoning capability icon", appearance)
		}
		if _, ok := tt.AccessNamed("工具调用"); !ok {
			t.Fatalf("appearance=%s custom wizard step 3 missing tool calling capability icon", appearance)
		}
		viewContext.Post(func() { s.finishAddProviderWizard() })
		tt.Frame()
		if !tt.HasText("公司自建中转") || !tt.HasText("Corp Coder R1") {
			t.Fatalf("appearance=%s saved arbitrary Chinese provider missing from workbench; texts=%v", appearance, tt.Texts())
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

func TestPiProviderSettingsOmitBridgedAccount(t *testing.T) {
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
			Email:      "pi-bridge@example.com",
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

	if !tt.HasText(s.tr("Default behavior")) {
		t.Fatal("Pi overview is missing its default settings")
	}
	for _, hidden := range []string{
		"账号与额度",
		"pi-bridge@example.com",
		"Codex 桥接",
		"已复用 Codex 认证与模型",
		"已接入来源",
		"OpenAI (Codex) ·",
	} {
		if tt.HasText(hidden) {
			t.Errorf("Pi provider settings display %q", hidden)
		}
	}
	saveShotIfRequested(t, "pi-provider-overview", tt.Image())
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

	tt, viewContext := newUITesterWithContext(s.view, 1280, 960)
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
	viewContext.Post(func() {
		s.selectModelProvider(modelCatalogID)
	})
	tt.Frame()
	if s.mp.modelAgentPopOpen {
		t.Fatalf("expected popover closed after switching provider")
	}

	// Narrow viewport renders all key Model Providers states cleanly.
	tt.Resize(760, 860)
	viewContext.Post(func() { s.selectModelProvider("deepseek") })
	settleFrames(t, tt, 300*time.Millisecond)
	if !tt.HasText("DeepSeek") || !tt.HasText("DeepSeek V3") {
		t.Fatalf("narrow detail view missing expected provider/model text; got=%v", tt.Texts())
	}
	viewContext.Post(func() { s.openAddProviderWizard() })
	tt.Frame()
	if !tt.HasText("1. 选择供应商") {
		t.Fatalf("narrow wizard view missing step 1; got=%v", tt.Texts())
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
	tt, viewContext := newUITesterWithContext(s.view, 1280, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	viewContext.Post(func() { s.setComposerSpeedMenuOpen(true) })
	tt.Frame()
	if !tt.HasText("快速") || !tt.HasText("超快") {
		t.Fatalf("expected Pi openai-codex/gpt-6.2-sol speed popover to offer Fast and Ultrafast; texts=%v", tt.Texts())
	}
	mustClick(t, tt, "超快")
	if cur, ok := s.current(); !ok || cur.ServiceTier != domain.TierUltrafast {
		t.Fatalf("expected Pi thread ServiceTier updated to ultrafast, got %+v", cur)
	}

	viewContext.Post(func() { s.setComposerSpeedMenuOpen(true) })
	tt.Frame()
	mustClick(t, tt, "快速")
	if cur, ok := s.current(); !ok || cur.ServiceTier != domain.TierFast {
		t.Fatalf("expected Pi thread ServiceTier updated to fast, got %+v", cur)
	}

	// 2. Switching to Pi openai-codex/gpt-6.2-astra only offers Standard + Fast (no Ultrafast).
	mAstra := "openai-codex/gpt-6.2-astra"
	viewContext.Post(func() {
		s.updateThreadConfig(s.selected, &rtPi, &mAstra, nil, nil, nil)
		s.setComposerSpeedMenuOpen(true)
	})
	tt.Frame()
	if !tt.HasText("快速") || tt.HasText("超快") {
		t.Fatalf("expected Pi openai-codex/gpt-6.2-astra to offer Fast without Ultrafast")
	}
	viewContext.Post(func() { s.setComposerSpeedMenuOpen(false) })

	// 3. Switching to non-ChatGPT Pi model (ollama/glm-5.2:cloud) disables speed popover cleanly.
	mOllama := "ollama/glm-5.2:cloud"
	viewContext.Post(func() {
		s.updateThreadConfig(s.selected, &rtPi, &mOllama, nil, nil, nil)
		s.setComposerSpeedMenuOpen(true)
	})
	tt.Frame()
	if s.composerSpeedMenuOpen {
		t.Fatalf("expected speed menu closed/disabled on non-speed-tier Ollama Pi model")
	}

	// 4. Settings -> Agent Providers -> Pi exposes Speed Tier selector and marks settings dirty on change.
	viewContext.Post(func() { s.openSettings(1, "pi") })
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

	// 1. In Cindy v2 Model Picker under OpenAI (Codex) tab, model rows stay uncluttered
	// (NO "切换到 Pi" text inside model rows) while clicking the row-end Quick Config pill cleanly offers Codex & Pi!
	s.modelPopOpen = true
	s.modelProviderTab = "codex"
	tt, viewContext := newUITesterWithContext(s.view, 1280, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	texts := tt.Texts()
	listStart := -1
	for i, txt := range texts {
		if txt == "OpenAI (Codex)" && i+1 < len(texts) && strings.HasPrefix(texts[i+1], "· ") {
			listStart = i + 2
			break
		}
	}
	if listStart < 0 {
		t.Fatalf("expected OpenAI (Codex) header in model list; texts=%v", texts)
	}
	for _, txt := range texts[listStart:] {
		if txt == "Pi" || txt == "DimAgent" || txt == "Claude Code" || txt == "AGY" || strings.Contains(txt, "切换到 Pi") {
			t.Fatalf("Model Picker model rows inside Codex must not display another agent pill (%q); rowTexts=%v", txt, texts[listStart:])
		}
	}
	cfgBtn, okCfg := tt.AccessByRole(ui.RoleButton, "配置模型: GPT-6.2-Sol")
	if !okCfg {
		t.Fatalf("expected Codex GPT-6.2-Sol row to expose Quick Config pill; texts=%v", texts)
	}
	tt.ClickAt(ui.Point{X: cfgBtn.Bounds.X + cfgBtn.Bounds.W/2, Y: cfgBtn.Bounds.Y + cfgBtn.Bounds.H/2})
	tt.Frame()
	if _, okPiDeck := tt.AccessByRole(ui.RoleButton, "执行 Agent · Pi"); !okPiDeck {
		t.Fatalf("expected Cindy Config Card to offer Pi switch for bridged GPT-6.2-Sol; texts=%v", tt.Texts())
	}
	viewContext.Post(func() {
		s.setModelPopOpen(false)
		s.setModelPickerConfig("")
	})

	// 2. DimAgent with Magpie Codex model supports Fast and Ultrafast switching.
	rtDim := "dim"
	mSol := "magpie/codex/gpt-6.2-sol"
	viewContext.Post(func() {
		s.updateThreadConfig(s.selected, &rtDim, &mSol, nil, nil, nil)
		s.setComposerSpeedMenuOpen(true)
	})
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
	viewContext.Post(func() {
		s.updateThreadConfig(s.selected, &rtDim, &mClaude, nil, nil, nil)
		s.setComposerSpeedMenuOpen(true)
	})
	tt.Frame()
	if s.composerSpeedMenuOpen {
		t.Fatalf("expected speed menu closed/disabled on non-tiered DimAgent Claude model")
	}

	// 4. Settings -> Agent Providers -> DimAgent exposes Speed Tier selector.
	viewContext.Post(func() { s.openSettings(1, "dim") })
	settleFrames(t, tt, 300*time.Millisecond)
	if !tt.HasText(s.tr("Speed tier")) {
		t.Fatalf("expected Settings -> Agent Providers -> DimAgent to show Speed tier row")
	}
	mustClick(t, tt, "快速")
	if s.settingsDraft.ConfigFor("dim").ServiceTier != domain.TierFast {
		t.Fatalf("expected DimAgent draft ServiceTier updated to fast, got %q", s.settingsDraft.ConfigFor("dim").ServiceTier)
	}
}

func TestModelProvidersTallViewportCatalogNoMidScreenTruncation(t *testing.T) {
	for _, appearance := range []string{"dark", "light"} {
		s := demoDesktop()
		s.prefs.Appearance = appearance
		s.prefs.Language = "zh-Hans"
		s.prefs.ReduceMotion = true
		s.openSettings(10, "")

		// Build 30 realistic models matching a large Magpie + DeepSeek setup on a tall monitor.
		magModels := make([]domain.CustomModelEntry, 0, 26)
		for i := 1; i <= 26; i++ {
			id := fmt.Sprintf("relay/model-%02d", i)
			name := fmt.Sprintf("Model Pro %02d", i)
			var native []string
			if i%3 == 0 {
				native = []string{"/v1/messages"}
				id = fmt.Sprintf("anthropic/claude-tier-%02d", i)
				name = fmt.Sprintf("Claude Tier %02d", i)
			} else if i%2 == 0 {
				native = []string{"/v1/responses"}
				id = fmt.Sprintf("openai/gpt-tier-%02d", i)
				name = fmt.Sprintf("GPT Tier %02d", i)
			}
			magModels = append(magModels, domain.CustomModelEntry{
				ID:              id,
				Name:            name,
				Enabled:         true,
				Reasoning:       i%2 == 1,
				InputImages:     i%3 != 0,
				ContextWindow:   200_000,
				MaxTokens:       32_768,
				NativeEndpoints: native,
			})
		}
		mag := domain.CustomModelProvider{
			ID:      "magpie",
			Name:    "Magpie (Local Gateway)",
			Enabled: true,
			BaseURL: "http://127.0.0.1:3425",
			API:     domain.ProviderAPIMagpie,
			Agents:  []string{"codex", "claude", "pi", "dim"},
			Models:  magModels,
		}
		ds := domain.CustomModelProvider{
			ID:      "deepseek",
			Name:    "DeepSeek",
			Enabled: true,
			BaseURL: "https://api.deepseek.com/v1",
			API:     domain.ProviderAPIOpenAICompletions,
			APIKey:  "sk-ds",
			Agents:  []string{"codex", "pi", "dim"},
			Models: []domain.CustomModelEntry{
				{ID: "deepseek-chat", Name: "DeepSeek V3", Enabled: true, ContextWindow: 128_000, MaxTokens: 8192},
				{ID: "deepseek-reasoner", Name: "DeepSeek R1", Enabled: true, Reasoning: true, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh}, ContextWindow: 128_000, MaxTokens: 32_768},
				{ID: "deepseek-vl2", Name: "DeepSeek VL2", Enabled: true, InputImages: true, ContextWindow: 128_000, MaxTokens: 8192},
				{ID: "deepseek-coder", Name: "DeepSeek Coder", Enabled: true, ContextWindow: 128_000, MaxTokens: 8192},
			},
		}
		s.runtimeSettings.ModelProviders = []domain.CustomModelProvider{mag, ds}
		s.settingsDraft.ModelProviders = []domain.CustomModelProvider{mag.Clone(), ds.Clone()}

		// Populate Codex with 2 native shareable models + 30 shared models (32 total) on a tall monitor.
		catalog := make([]domain.ModelInfo, 0, 32)
		catalog = append(catalog,
			domain.ModelInfo{
				ID:            "gpt-5.4",
				Name:          "GPT-5.4",
				IsDefault:     true,
				Efforts:       []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh},
				ContextWindow: &domain.ContextWindowInfo{Default: 400_000},
				MaxTokens:     32_768,
			},
			domain.ModelInfo{
				ID:            "gpt-5.3-codex",
				Name:          "GPT-5.3 Codex",
				Efforts:       []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh},
				ContextWindow: &domain.ContextWindowInfo{Default: 400_000},
				MaxTokens:     32_768,
			},
		)
		for _, m := range ds.Models {
			r, v := m.Reasoning, m.InputImages
			catalog = append(catalog, domain.ModelInfo{
				ID:               "deepseek/" + m.ID,
				Name:             m.Name,
				CustomProviderID: "deepseek",
				ResolvedID:       m.ID,
				ContextWindow:    &domain.ContextWindowInfo{Default: m.ContextWindow},
				MaxTokens:        m.MaxTokens,
				Reasoning:        &r,
				InputImages:      &v,
				Efforts:          m.Efforts,
			})
		}
		for _, m := range mag.Models {
			r, v := m.Reasoning, m.InputImages
			catalog = append(catalog, domain.ModelInfo{
				ID:               "magpie/" + m.ID,
				Name:             m.Name,
				CustomProviderID: "magpie",
				ResolvedID:       m.ID,
				ContextWindow:    &domain.ContextWindowInfo{Default: m.ContextWindow},
				MaxTokens:        m.MaxTokens,
				Reasoning:        &r,
				InputImages:      &v,
			})
		}
		s.probes["codex"] = agent.Info{
			Available: true,
			Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "chatgpt", Plan: "Pro", Email: "dev@example.com"},
			Models:    catalog,
		}
		s.probes["pi"] = agent.Info{Available: true, Models: catalog[2:]}
		s.probes["dim"] = agent.Info{Available: true, Models: catalog[2:]}
		s.probes["claude"] = agent.Info{
			Available: true,
			Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "oauth", Plan: "Max"},
			Models: []domain.ModelInfo{
				{ID: "claude-opus-4-6", Name: "Claude Opus 4.6", ContextWindow: &domain.ContextWindowInfo{Default: 200_000}, MaxTokens: 32_768},
			},
		}
		s.probes["agy"] = agent.Info{
			Available: true,
			Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "google", Email: "pilot@example.com"},
			Models: []domain.ModelInfo{
				{ID: "gemini-4-neon", Name: "Gemini 4 Neon", ContextWindow: &domain.ContextWindowInfo{Default: 1_000_000}, MaxTokens: 65_536},
			},
		}
		s.mp.magpieStatus = &app.MagpieStatus{
			Installed:  true,
			Running:    true,
			BaseURL:    "http://127.0.0.1:3425",
			Version:    "0.42.0",
			LatencyMs:  3,
			ModelCount: len(magModels),
		}

		// Tall desktop monitor viewport (1440x1160): must fill available height cleanly without 540px clipping.
		tt, viewContext := newUITesterWithContext(s.view, 1440, 1160)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})

		viewContext.Post(func() { s.selectModelProvider(builtinCodexProviderID) })
		settleFrames(t, tt, 300*time.Millisecond)
		for _, want := range []string{
			"OpenAI (Codex)",
			"GPT-5.4",
			"GPT-5.3 Codex",
			"订阅与登录",
			"自定义供应商 (2)",
		} {
			if !tt.HasText(want) {
				t.Fatalf("appearance=%s tall Codex provider view missing %q; got=%v", appearance, want, tt.Texts())
			}
		}
		saveShotIfRequested(t, "mp-tall-codex-"+appearance, tt.Image())

		// Also inspect 26-model custom provider detail view on tall monitor (proves zero mid-screen clipping!).
		viewContext.Post(func() { s.selectModelProvider("magpie") })
		settleFrames(t, tt, 250*time.Millisecond)
		for _, want := range []string{
			"Magpie (Local Gateway)",
			"Model Pro 01",
			"GPT Tier 08",
			"Model Pro 11",
		} {
			if !tt.HasText(want) {
				t.Fatalf("appearance=%s tall custom-provider view clipped/missing %q; got=%v", appearance, want, tt.Texts())
			}
		}
		if appearance == "dark" {
			saveShotIfRequested(t, "mp-tall-provider-dark", tt.Image())
		}
	}
}

func TestInAppNativeOAuthLoginAndAccountDisplayUI(t *testing.T) {
	for _, appearance := range []string{"dark", "light"} {
		t.Run(appearance, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Language = "zh-Hans"
			s.prefs.Appearance = appearance
			s.prefs.ReduceMotion = true
			s.connected = true

			s.probes["codex"] = agent.Info{
				Name:      "Codex",
				Available: true,
				Version:   "0.118.0",
				Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "chatgpt", Plan: "Pro", Email: "codex@example.com"},
				Models: []domain.ModelInfo{
					{ID: "gpt-6.2-sol", Name: "GPT-6.2-Sol", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortMax}},
				},
			}
			s.probes["pi"] = agent.Info{
				Name:      "Pi",
				Available: true,
				Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "codex_bridge", Email: "codex@example.com"},
				Models: []domain.ModelInfo{
					{ID: "openai-codex/gpt-6.2-sol", Name: "GPT-6.2-Sol (openai-codex)"},
				},
			}
			s.probes["dim"] = agent.Info{
				Name:      "DimAgent",
				Available: true,
				Version:   "0.22.0",
				Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "oauth", Plan: "Pro", Email: "dim@example.com"},
				Models: []domain.ModelInfo{
					{ID: "dim/dim-pro-1", Name: "Dim Pro 1", Efforts: []domain.EffortLevel{domain.EffortMedium, domain.EffortHigh}},
					{ID: "openai-codex/gpt-6.2-sol", Name: "GPT-6.2-Sol (openai-codex)"},
				},
			}
			s.probes["agy"] = agent.Info{
				Name:      "AGY",
				Available: true,
				Version:   "1.2.0",
				Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "google", Email: "pilot@gmail.com"},
				Models: []domain.ModelInfo{
					{ID: "gemini-4-neon", Name: "Gemini 4 Neon"},
				},
			}
			s.probes["claude"] = agent.Info{
				Name:      "Claude Code",
				Available: true,
				Version:   "2.1.0",
				Account:   &agent.AccountInfo{LoggedIn: false, AuthMethod: "none"},
			}

			tt, viewContext := newUITesterWithContext(s.view, 1360, 920)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})

			// DimAgent keeps its native account controls in provider settings.
			viewContext.Post(func() { s.openSettings(1, "dim") })
			settleFrames(t, tt, 250*time.Millisecond)
			for _, want := range []string{"dim@example.com", "Pro", "切换账号", "退出登录"} {
				if !tt.HasText(want) {
					t.Fatalf("Tab 1 DimAgent missing %q; texts=%v", want, tt.Texts())
				}
			}
			if tt.HasText("已接入来源") || tt.HasText("OpenAI (Codex) ·") || tt.HasText("已复用 Codex 认证与模型") {
				t.Fatal("agent provider settings display a model source or bridged account label")
			}
			saveShotIfRequested(t, "oauth-tab1-dim-"+appearance, tt.Image())

			// 2. Settings Tab 1 -> AGY shows Google account email + Switch account (no Logout button).
			viewContext.Post(func() { s.openSettings(1, "agy") })
			settleFrames(t, tt, 200*time.Millisecond)
			if !tt.HasText("pilot@gmail.com") || !tt.HasText("切换账号") {
				t.Fatalf("Tab 1 AGY missing email or Switch account; texts=%v", tt.Texts())
			}
			if _, hasLogout := tt.AccessByRole(ui.RoleButton, "退出登录"); hasLogout {
				t.Fatal("AGY must not show standalone Logout button")
			}

			// 3. Settings Tab 1 -> unlogged-in Claude Code shows OAuth Login button + live URL/code banner when running.
			viewContext.Post(func() { s.openSettings(1, "claude") })
			settleFrames(t, tt, 200*time.Millisecond)
			if !tt.HasText("未登录") || !tt.HasText("OAuth 登录") {
				t.Fatalf("Tab 1 unlogged Claude missing Not signed in / OAuth login; texts=%v", tt.Texts())
			}
			viewContext.Post(func() {
				s.authJobs = map[string]app.AuthJob{
					"claude": {
						Runtime:  "claude",
						Action:   "login",
						State:    app.AuthRunning,
						Message:  "等待在浏览器中完成 Claude Code OAuth 登录…",
						AuthURL:  "https://claude.ai/oauth/authorize?code=test",
						UserCode: "ABCD-1234",
					},
				}
				s.bumpSettings()
			})
			tt.Frame()
			for _, want := range []string{"打开登录页", "ABCD-1234", "取消"} {
				if !tt.HasText(want) {
					t.Fatalf("Tab 1 running Claude OAuth banner missing %q; texts=%v", want, tt.Texts())
				}
			}
			saveShotIfRequested(t, "oauth-tab1-claude-running-"+appearance, tt.Image())
			viewContext.Post(func() {
				delete(s.authJobs, "claude")
				s.bumpSettings()
			})

			// 4. Settings Tab 10 (Model Providers): connected logins show emails (Codex is shared by default
			//    without a sync toggle or verbose description), while OAuth login / switch-account / logout
			//    buttons are shown ONLY in Tab 1 (Agent Providers).
			viewContext.Post(func() { s.openSettings(10, "") })
			viewContext.Post(func() { s.selectModelProvider(builtinCodexProviderID) })
			settleFrames(t, tt, 250*time.Millisecond)
			for _, want := range []string{"codex@example.com", "pilot@gmail.com", "dim@example.com"} {
				if !tt.HasText(want) {
					t.Fatalf("Tab 10 OpenAI (Codex) missing %q; texts=%v", want, tt.Texts())
				}
			}
			for _, forbidden := range []string{"同步 Codex 至 Pi", "同步 Codex 至 Pi / DimAgent", "以严格只读方式读取 ~/.codex/auth.json"} {
				if tt.HasText(forbidden) {
					t.Fatalf("Tab 10 OpenAI (Codex) must NOT show removed sync toggle/description %q; texts=%v", forbidden, tt.Texts())
				}
			}
			for _, forbidden := range []string{"OAuth 登录", "切换账号", "退出登录"} {
				if _, ok := tt.AccessByRole(ui.RoleButton, forbidden); ok {
					t.Fatalf("Tab 10 OpenAI (Codex) must NOT show OAuth auth button %q (login lives in Agent Providers only)", forbidden)
				}
			}
			if _, hasClaude := tt.AccessByRole(ui.RoleButton, "Claude Code"); hasClaude {
				t.Fatal("unlogged-in Claude Code must NOT appear in Tab 10 connected sidebar")
			}
			saveShotIfRequested(t, "oauth-tab10-codex-"+appearance, tt.Image())

			// 5. Settings Tab 10 -> DimAgent exclusive OAuth view shows Dim-only note + Dim Pro 1
			//    without OAuth login/switch/logout buttons (and never leaks bridged Codex model!).
			viewContext.Post(func() { s.selectModelProvider(builtinDimProviderID) })
			settleFrames(t, tt, 200*time.Millisecond)
			for _, want := range []string{"dim@example.com", "Dim Pro 1", "模型列表 (1)", "OAuth 登录模型仅在 DimAgent 会话内生效。"} {
				if !tt.HasText(want) {
					t.Fatalf("Tab 10 DimAgent exclusive view missing %q; texts=%v", want, tt.Texts())
				}
			}
			for _, forbidden := range []string{"OAuth 登录", "切换账号", "退出登录"} {
				if _, ok := tt.AccessByRole(ui.RoleButton, forbidden); ok {
					t.Fatalf("Tab 10 DimAgent detail must NOT show OAuth auth button %q", forbidden)
				}
			}
			if tt.HasText("openai-codex/gpt-6.2-sol") {
				t.Fatalf("Tab 10 DimAgent OAuth view must NOT leak bridged Codex model openai-codex/gpt-6.2-sol; texts=%v", tt.Texts())
			}
			saveShotIfRequested(t, "oauth-tab10-dim-"+appearance, tt.Image())

			// 6. Settings Tab 10 -> + Add provider Step 1 must NOT show official CLI OAuth login cards.
			viewContext.Post(func() { s.openAddProviderWizard() })
			settleFrames(t, tt, 200*time.Millisecond)
			for _, forbidden := range []string{"官方 CLI 原生 OAuth 登录", "OAuth 登录"} {
				if tt.HasText(forbidden) {
					t.Fatalf("Tab 10 Wizard Step 1 must NOT show %q; texts=%v", forbidden, tt.Texts())
				}
			}
			saveShotIfRequested(t, "oauth-tab10-wizard-"+appearance, tt.Image())
		})
	}
}

func TestOpenCodeGoPresetSelectionAndProtocolSwitch(t *testing.T) {
	if got := aiBrandSlug("opencode-go"); got != "opencode" {
		t.Fatalf("aiBrandSlug(opencode-go) = %q, want opencode", got)
	}
	if got := aiBrandSlug("opencode-go-anthropic"); got != "opencode" {
		t.Fatalf("aiBrandSlug(opencode-go-anthropic) = %q, want opencode", got)
	}
	if !hasBrandLogo("opencode-go") {
		t.Fatalf("expected opencode-go to resolve an official brand logo")
	}

	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.ReduceMotion = true
	s.writes = nil
	s.openSettings(10, "")
	s.openAddProviderWizard()

	tt, viewContext := newUITesterWithContext(s.view, 1360, 880)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	settleFrames(t, tt, 200*time.Millisecond)

	if !tt.HasText("OpenCode Go") || !tt.HasText("DeepSeek") || !tt.HasText("Anthropic") {
		t.Fatalf("expected unified presets in Add Provider wizard step 1; texts=%v", tt.Texts())
	}
	for _, forbidden := range []string{"OpenCode Go (Anthropic 协议)", "DeepSeek (Anthropic 协议)", "Anthropic 协议供应商", "主流云端供应商", "网关与本地模型"} {
		if tt.HasText(forbidden) {
			t.Fatalf("expected all presets merged into one unified grid without %q; texts=%v", forbidden, tt.Texts())
		}
	}
	mustClick(t, tt, "OpenCode Go")
	settleFrames(t, tt, 200*time.Millisecond)
	if !s.mp.wizardOpen || s.mp.wizardStep != 2 {
		t.Fatalf("expected clicking OpenCode Go preset to enter step 2, got open=%v step=%d", s.mp.wizardOpen, s.mp.wizardStep)
	}
	if s.mp.wizDraft.ID != "opencode-go" || s.mp.wizDraft.API != domain.ProviderAPIMulti || s.mp.wizDraft.BaseURL != "https://opencode.ai/inference/go" {
		t.Fatalf("unexpected OpenCode Go draft: %+v", s.mp.wizDraft)
	}
	if len(s.mp.wizDraft.Agents) != 4 {
		t.Fatalf("expected unified OpenCode Go to target all 4 compatible agents, got %v", s.mp.wizDraft.Agents)
	}
	if ph := s.apiKeyPlaceholderFor(s.mp.wizDraft); ph != "oc_sk_... or $OPENCODE_API_KEY" {
		t.Fatalf("unexpected OpenCode Go API key placeholder: %q", ph)
	}
	saveShotIfRequested(t, "mp-opencode-step2", tt.Image())

	// Switching protocol to Anthropic in Step 2 automatically updates BaseURL to OpenCode Go's Anthropic endpoint,
	// and switching back to Multi-API restores the multi-protocol root and all 4 agents.
	mustClick(t, tt, "Anthropic")
	settleFrames(t, tt, 400*time.Millisecond)
	if s.mp.wizDraft.API != domain.ProviderAPIAnthropic || s.mp.wizDraft.BaseURL != "https://opencode.ai/inference/go/anthropic" {
		t.Fatalf("expected OpenCode Go protocol switch to adapt BaseURL, got api=%q url=%q", s.mp.wizDraft.API, s.mp.wizDraft.BaseURL)
	}
	multiProto, ok := tt.AccessByRole(ui.RoleRadio, s.tr("Multi-API"))
	if !ok {
		t.Fatalf("expected Multi-API protocol radio segment in Step 2")
	}
	tt.ClickAt(ui.Point{X: multiProto.Bounds.X + multiProto.Bounds.W/2, Y: multiProto.Bounds.Y + multiProto.Bounds.H/2})
	settleFrames(t, tt, 400*time.Millisecond)
	if s.mp.wizDraft.API != domain.ProviderAPIMulti || s.mp.wizDraft.BaseURL != "https://opencode.ai/inference/go" || len(s.mp.wizDraft.Agents) != 4 {
		t.Fatalf("expected switching back to Multi-API to restore root URL & all 4 agents, got api=%q url=%q agents=%v", s.mp.wizDraft.API, s.mp.wizDraft.BaseURL, s.mp.wizDraft.Agents)
	}

	// Verify DeepSeek unified dual-protocol preset opens with Multi-API & adapts to Anthropic / back cleanly.
	viewContext.Post(func() { s.openAddProviderWizard() })
	settleFrames(t, tt, 200*time.Millisecond)
	mustClick(t, tt, "DeepSeek")
	settleFrames(t, tt, 200*time.Millisecond)
	if s.mp.wizDraft.API != domain.ProviderAPIMulti || s.mp.wizDraft.BaseURL != "https://api.deepseek.com/v1" || len(s.mp.wizDraft.Agents) != 4 {
		t.Fatalf("unexpected unified DeepSeek draft: %+v", s.mp.wizDraft)
	}
	saveShotIfRequested(t, "mp-deepseek-step2", tt.Image())
	mustClick(t, tt, "Anthropic")
	settleFrames(t, tt, 400*time.Millisecond)
	if s.mp.wizDraft.API != domain.ProviderAPIAnthropic || s.mp.wizDraft.BaseURL != "https://api.deepseek.com/anthropic" {
		t.Fatalf("expected DeepSeek protocol switch to Anthropic endpoint, got api=%q url=%q", s.mp.wizDraft.API, s.mp.wizDraft.BaseURL)
	}
}

func TestCodexToolImageCompatSettingsControl(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.ReduceMotion = true
	s.writes = nil

	oc := (domain.CustomModelProvider{
		ID:      "opencode-go",
		Name:    "OpenCode Go",
		API:     domain.ProviderAPIMulti,
		BaseURL: "https://opencode.ai/inference/go",
		APIKey:  "oc_sk_test",
		Enabled: true,
		Agents:  []string{"codex", "pi"},
		Models: []domain.CustomModelEntry{
			{ID: "subq-savant-1.4-free", Name: "SubQ Savant 1.4 Free", Enabled: true, InputImages: true},
		},
	}).Clone()
	s.runtimeSettings.ModelProviders = []domain.CustomModelProvider{oc}
	s.settingsDraft = s.runtimeSettings.Clone()
	s.mp.selectedID = oc.ID
	s.mp.configOpen = true
	s.openSettings(10, "")

	tt, _ := newUITesterWithContext(s.view, 1360, 880)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	settleFrames(t, tt, 250*time.Millisecond)

	if !tt.HasText("Codex 图片工具输出兼容") {
		t.Fatalf("expected Codex image tool output compat control visible for OpenCode Go; texts=%v", tt.Texts())
	}
	mustClick(t, tt, "转为消息图片")
	settleFrames(t, tt, 200*time.Millisecond)
	if got := s.settingsDraft.ModelProviders[0].CodexToolImageCompat; got != domain.CodexToolImageCompatUserMessage {
		t.Fatalf("expected CodexToolImageCompat=user_message, got %q", got)
	}
	mustClick(t, tt, "原生")
	settleFrames(t, tt, 200*time.Millisecond)
	if got := s.settingsDraft.ModelProviders[0].CodexToolImageCompat; got != domain.CodexToolImageCompatNative {
		t.Fatalf("expected CodexToolImageCompat=native, got %q", got)
	}
}

func TestOpenCodeGoDualAuthAPIKeyAndOAuthUI(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.ReduceMotion = true
	s.writes = nil
	s.mp.openURLFn = func(string) {}
	s.openSettings(10, "")
	s.openAddProviderWizard()

	tt, viewContext := newUITesterWithContext(s.view, 1360, 900)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	settleFrames(t, tt, 250*time.Millisecond)

	// 1. OpenCode Go preset in Wizard Step 2 defaults to API key mode and offers API key | OAuth switcher.
	mustClick(t, tt, "OpenCode Go")
	settleFrames(t, tt, 250*time.Millisecond)
	if s.mp.wizDraft.UsesOAuth() {
		t.Fatalf("expected OpenCode Go preset default auth mode to be API key, got %q", s.mp.wizDraft.AuthMode)
	}
	for _, want := range []string{"认证方式", "API 密钥", "OAuth"} {
		if !tt.HasText(want) {
			t.Fatalf("OpenCode Go wizard Step 2 missing %q; texts=%v", want, tt.Texts())
		}
	}

	// 2. Switch to OAuth in Wizard Step 2 -> shows OpenCode sign-in panel without API key requirement.
	mustClick(t, tt, "OAuth")
	settleFrames(t, tt, 250*time.Millisecond)
	if !s.mp.wizDraft.UsesOAuth() {
		t.Fatalf("expected clicking OAuth to switch wizard draft auth mode to oauth, got %q", s.mp.wizDraft.AuthMode)
	}
	for _, want := range []string{"OpenCode 账号", "未登录", "使用 OpenCode 登录"} {
		if !tt.HasText(want) {
			t.Fatalf("OpenCode Go OAuth panel missing %q; texts=%v", want, tt.Texts())
		}
	}

	// 3. Running device authorization banner renders verification code, login link button, and cancel.
	viewContext.Post(func() {
		s.mp.oauthStatus = map[string]app.ProviderOAuthStatus{
			"opencode-go": {
				ProviderID: "opencode-go",
				State:      app.AuthRunning,
				AuthURL:    "https://opencode.ai/console/device?user_code=WXYZ-1234&client_id=kephal",
				UserCode:   "WXYZ-1234",
				Message:    "Open the OpenCode Console link, confirm the code, and select a workspace with Go.",
			},
		}
		s.bumpMP()
	})
	settleFrames(t, tt, 250*time.Millisecond)
	for _, want := range []string{"等待浏览器授权…", "打开登录页", "WXYZ-1234", "取消"} {
		if !tt.HasText(want) {
			t.Fatalf("OpenCode Go running OAuth banner missing %q; texts=%v", want, tt.Texts())
		}
	}

	// 4. Connected OAuth state shows email, workspace, reconnect, and sign-out controls.
	viewContext.Post(func() {
		s.mp.oauthStatus = map[string]app.ProviderOAuthStatus{
			"opencode-go": {
				ProviderID: "opencode-go",
				Connected:  true,
				Email:      "dev@opencode.ai",
				OrgID:      "wrk_go",
				OrgName:    "Go Team",
				State:      app.AuthSucceeded,
				Message:    "Signed in to OpenCode.",
			},
		}
		s.bumpMP()
	})
	settleFrames(t, tt, 250*time.Millisecond)
	for _, want := range []string{"已登录", "dev@opencode.ai", "Go Team", "重新连接", "退出登录"} {
		if !tt.HasText(want) {
			t.Fatalf("OpenCode Go signed-in OAuth panel missing %q; texts=%v", want, tt.Texts())
		}
	}

	// 5. Configured OpenCode Go detail view supports switching between OAuth and API key cleanly.
	viewContext.Post(func() {
		s.closeAddProviderWizard()
		oc := (domain.CustomModelProvider{
			ID:       "opencode-go",
			Name:     "OpenCode Go",
			API:      domain.ProviderAPIMulti,
			BaseURL:  "https://opencode.ai/inference/go",
			AuthMode: domain.ProviderAuthOAuth,
			Enabled:  true,
			Agents:   []string{"codex", "claude", "pi", "dim"},
			Models:   []domain.CustomModelEntry{{ID: "kimi-k3.1-pro", Name: "Kimi K3.1 Pro", Enabled: true}},
		}).Clone()
		s.runtimeSettings.ModelProviders = []domain.CustomModelProvider{oc}
		s.settingsDraft = s.runtimeSettings.Clone()
		s.mp.selectedID = oc.ID
		s.mp.configOpen = true
		s.bumpMP()
		s.bumpSettings()
	})
	settleFrames(t, tt, 250*time.Millisecond)
	for _, want := range []string{"认证方式", "dev@opencode.ai", "Go Team"} {
		if !tt.HasText(want) {
			t.Fatalf("OpenCode Go detail view in OAuth mode missing %q; texts=%v", want, tt.Texts())
		}
	}
	mustClick(t, tt, "API 密钥")
	settleFrames(t, tt, 250*time.Millisecond)
	if s.settingsDraft.ModelProviders[0].UsesOAuth() {
		t.Fatalf("expected switching back to API key in detail view to clear OAuth mode, got %q", s.settingsDraft.ModelProviders[0].AuthMode)
	}
}

func TestModelProvidersNoNestedScrollbars(t *testing.T) {
	makeModels := func(n int) []domain.CustomModelEntry {
		out := make([]domain.CustomModelEntry, 0, n)
		for i := 1; i <= n; i++ {
			out = append(out, domain.CustomModelEntry{
				ID:            fmt.Sprintf("model-%02d", i),
				Name:          fmt.Sprintf("Model %02d", i),
				Enabled:       true,
				ContextWindow: 128_000,
				MaxTokens:     16_384,
			})
		}
		return out
	}

	// 1. Desktop Wizard Step 3 uses bounded full-height stage (no outer settings-scroll) with pinned Finish footer.
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.ReduceMotion = true
	s.openSettings(10, "")
	s.mp.wizardOpen = true
	s.mp.wizardStep = 3
	s.mp.wizDraft = domain.CustomModelProvider{
		ID:       "acme",
		Name:     "Acme Models",
		API:      domain.ProviderAPIOpenAIResponses,
		BaseURL:  "https://api.acme.example/v1",
		Enabled:  true,
		Agents:   []string{"codex", "dim"},
		Models:   makeModels(30),
	}

	tt, viewContext := newUITesterWithContext(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	settleFrames(t, tt, 300*time.Millisecond)

	finishBefore, ok := tt.Find("完成并保存")
	if !ok {
		t.Fatalf("expected Finish & save button visible on desktop Wizard Step 3; texts=%v", tt.Texts())
	}
	if finishBefore.Y+finishBefore.H > 860 {
		t.Fatalf("expected Finish & save button pinned within modal height, got rect=%+v", finishBefore)
	}
	if s.mp.wizModelList.boundsFn == nil || s.mp.wizModelList.boundsFn().H < 180 {
		t.Fatalf("expected desktop Wizard Step 3 virtualized model list to fill remaining height, bounds=%+v", func() ui.Rect {
			if s.mp.wizModelList.boundsFn == nil {
				return ui.Rect{}
			}
			return s.mp.wizModelList.boundsFn()
		}())
	}
	// Attempting to scroll on the outer glass margin must not shift the pinned footer (no outer settings-scroll).
	tt.Scroll(ui.Point{X: 1320, Y: 400}, 0, 400)
	settleFrames(t, tt, 100*time.Millisecond)
	finishAfter, ok := tt.Find("完成并保存")
	if !ok || finishAfter.Y != finishBefore.Y {
		t.Fatalf("outer settings-scroll should not be active on desktop Wizard Step 3: before=%+v after=%+v", finishBefore, finishAfter)
	}

	// 2. Narrow Wizard Step 3 uses outer settings-scroll and must NOT mount a nested virtualized list.
	sNarrow := demoDesktop()
	sNarrow.prefs.Language = "zh-Hans"
	sNarrow.prefs.ReduceMotion = true
	sNarrow.openSettings(10, "")
	sNarrow.mp.wizardOpen = true
	sNarrow.mp.wizardStep = 3
	sNarrow.mp.wizDraft = s.mp.wizDraft.Clone()

	ttNarrow, _ := newUITesterWithContext(sNarrow.view, 700, 820)
	ttNarrow.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	settleFrames(t, ttNarrow, 300*time.Millisecond)
	if sNarrow.mp.wizModelList.boundsFn != nil {
		t.Fatalf("narrow Wizard Step 3 must render inline inside settings-scroll instead of nesting a second virtualized list")
	}
	if !ttNarrow.HasText("Model 01") {
		t.Fatalf("narrow Wizard Step 3 should render models inline; texts=%v", ttNarrow.Texts())
	}

	// 3. Fetched models drawer inside provider detail renders inline (no nested mp-fetched-scroll) with expand toggle.
	viewContext.Post(func() {
		s.closeAddProviderWizard()
		prov := s.mp.wizDraft.Clone()
		prov.Models = makeModels(3)
		s.runtimeSettings.ModelProviders = []domain.CustomModelProvider{prov}
		s.settingsDraft = s.runtimeSettings.Clone()
		s.mp.selectedID = prov.ID
		s.mp.fetched = makeModels(25)
		s.mp.fetchedShowAll = false
		s.mp.fetchedList.boundsFn = nil
		s.bumpMP()
		s.bumpSettings()
	})
	settleFrames(t, tt, 250*time.Millisecond)
	if s.mp.fetchedList.boundsFn != nil {
		t.Fatalf("fetched models drawer must not mount a nested scrollable ui.List inside provider detail")
	}
	if !tt.HasText("显示全部 (25)") {
		t.Fatalf("expected inline fetched drawer to show expand button for 25 models; texts=%v", tt.Texts())
	}
	if tt.HasText("Model 25") {
		t.Fatalf("expected fetched drawer collapsed to first 8 models by default")
	}
	// Scroll the single provider-detail list to bring the inline expand button into view and click it.
	if s.mp.providerModels.boundsFn != nil {
		b := s.mp.providerModels.boundsFn()
		tt.Scroll(ui.Point{X: b.X + b.W*0.5, Y: b.Y + b.H*0.5}, 0, 500)
		settleFrames(t, tt, 150*time.Millisecond)
	}
	mustClick(t, tt, "显示全部 (25)")
	settleFrames(t, tt, 200*time.Millisecond)
	if !tt.HasText("收起更多") {
		t.Fatalf("expected fetched drawer to switch to collapse button after expanding; texts=%v", tt.Texts())
	}
}
