package domain

import (
	"slices"
	"testing"
)

func TestCustomProviderAgentRestrictionsAndProtocols(t *testing.T) {
	// Eligible runtimes are driven dynamically by RuntimeRegistry CustomProviders capability.
	for _, rt := range []string{"pi", "codex", "dim", "claude", "PI", "Codex", "DIM", "Claude"} {
		if !IsCustomProviderEligibleRuntime(rt) {
			t.Fatalf("expected %q to be eligible", rt)
		}
	}
	for _, rt := range []string{"agy", "", "unknown"} {
		if IsCustomProviderEligibleRuntime(rt) {
			t.Fatalf("expected %q to be ineligible for custom providers", rt)
		}
	}

	// OpenAI-compatible protocols support codex, pi, and dim (not claude or agy).
	for _, api := range []ProviderAPI{ProviderAPIOpenAIResponses, ProviderAPIOpenAICompletions} {
		if !ProviderAPISupportsRuntime(api, "codex") || !ProviderAPISupportsRuntime(api, "pi") || !ProviderAPISupportsRuntime(api, "dim") {
			t.Fatalf("expected %s to support codex, pi, and dim", api)
		}
		if ProviderAPISupportsRuntime(api, "claude") || ProviderAPISupportsRuntime(api, "agy") {
			t.Fatalf("expected %s to reject claude and agy", api)
		}
	}

	// Google Gemini supports pi and dim (not codex or claude).
	if !ProviderAPISupportsRuntime(ProviderAPIGoogle, "pi") || !ProviderAPISupportsRuntime(ProviderAPIGoogle, "dim") {
		t.Fatalf("expected google-generative-ai to support pi and dim")
	}
	if ProviderAPISupportsRuntime(ProviderAPIGoogle, "codex") || ProviderAPISupportsRuntime(ProviderAPIGoogle, "claude") {
		t.Fatalf("expected google-generative-ai to reject codex and claude")
	}

	// Anthropic Messages supports claude, pi, and dim (not codex or agy).
	for _, api := range []ProviderAPI{"anthropic", "anthropic-messages"} {
		if IsUnsupportedProviderAPI(api) {
			t.Fatalf("expected %q to be supported by claude, pi, and dim", api)
		}
		if !ProviderAPISupportsRuntime(api, "claude") || !ProviderAPISupportsRuntime(api, "pi") || !ProviderAPISupportsRuntime(api, "dim") {
			t.Fatalf("expected %q to support claude, pi, and dim", api)
		}
		if ProviderAPISupportsRuntime(api, "codex") || ProviderAPISupportsRuntime(api, "agy") {
			t.Fatalf("expected %q to be rejected for codex and agy", api)
		}
	}
	hasAnthropicPreset := false
	for _, preset := range BuiltinProviderPresets() {
		wantAgents := RuntimeIDsSupportingProviderAPI(preset.API)
		if !slices.Equal(preset.DefaultAgents, wantAgents) {
			t.Fatalf("preset %s DefaultAgents = %v, want %v", preset.ID, preset.DefaultAgents, wantAgents)
		}
		if preset.ID == "anthropic-compat" && preset.API == ProviderAPIAnthropic {
			hasAnthropicPreset = true
		}
	}
	if !hasAnthropicPreset {
		t.Fatalf("expected BuiltinProviderPresets to include anthropic-compat preset")
	}

	// Normalization strips incompatible agents (claude for OpenAI, agy) and defaults dynamically.
	got := NormalizeCustomProviderAgents(ProviderAPIOpenAICompletions, []string{"claude", "agy", "codex", "pi", "dim", "pi"})
	if !slices.Equal(got, []string{"codex", "pi", "dim"}) {
		t.Fatalf("unexpected normalized OpenAI agents: %v", got)
	}
	gotGem := NormalizeCustomProviderAgents(ProviderAPIGoogle, []string{"codex", "claude"})
	if !slices.Equal(gotGem, []string{"pi", "dim"}) {
		t.Fatalf("expected Google Gemini provider to default to [pi dim], got %v", gotGem)
	}
	gotAnth := NormalizeCustomProviderAgents(ProviderAPIAnthropic, []string{"codex", "agy"})
	if !slices.Equal(gotAnth, []string{"claude", "pi", "dim"}) {
		t.Fatalf("expected Anthropic provider to default to [claude pi dim], got %v", gotAnth)
	}
}

func TestCustomModelResolveAndEffectiveAgents(t *testing.T) {
	providers := []CustomModelProvider{
		(CustomModelProvider{
			ID:      "DeepSeek Prod",
			Name:    "DeepSeek",
			API:     ProviderAPIOpenAICompletions,
			BaseURL: "https://api.deepseek.com/v1/",
			APIKey:  "sk-ds",
			Enabled: true,
			Agents:  []string{"pi", "codex", "dim", "claude"},
			Models: []CustomModelEntry{
				{ID: "deepseek-chat", Name: "DeepSeek V3", Enabled: true, ContextWindow: 128_000},
				{ID: "deepseek-reasoner", Name: "DeepSeek R1", Enabled: true, Reasoning: true, Agents: []string{"pi", "dim"}},
				{ID: "disabled-model", Enabled: false},
			},
		}).Clone(),
		(CustomModelProvider{
			ID:      "google",
			Name:    "Google Gemini",
			API:     ProviderAPIGoogle,
			BaseURL: "https://generativelanguage.googleapis.com/v1beta",
			APIKey:  "AIza-test",
			Enabled: true,
			Agents:  []string{"pi", "dim", "codex"},
			Models: []CustomModelEntry{
				{ID: "gemini-2.5-pro", Name: "Gemini 2.5 Pro", Enabled: true, Reasoning: true},
			},
		}).Clone(),
		(CustomModelProvider{
			ID:      "anthropic-compat",
			Name:    "Anthropic Compatible",
			API:     ProviderAPIAnthropic,
			BaseURL: "https://api.anthropic.com",
			APIKey:  "sk-ant-test",
			Enabled: true,
			Agents:  []string{"claude", "dim", "pi"},
			Models: []CustomModelEntry{
				{ID: "claude-sonnet-4-6", Name: "Claude Sonnet 4.6", Enabled: true, Reasoning: true},
			},
		}).Clone(),
	}

	if providers[0].ID != "deepseek-prod" || providers[0].BaseURL != "https://api.deepseek.com/v1" {
		t.Fatalf("unexpected cloned provider: %+v", providers[0])
	}
	if !slices.Equal(providers[0].Agents, []string{"pi", "codex", "dim"}) {
		t.Fatalf("expected claude stripped from OpenAI agents, got %v", providers[0].Agents)
	}
	if !slices.Equal(providers[1].Agents, []string{"pi", "dim"}) {
		t.Fatalf("expected codex stripped from Google Gemini provider, got %v", providers[1].Agents)
	}
	if !slices.Equal(providers[2].Agents, []string{"claude", "dim", "pi"}) {
		t.Fatalf("expected Anthropic provider to keep claude, dim, and pi, got %v", providers[2].Agents)
	}

	// deepseek-chat targets pi/codex/dim; deepseek-reasoner targets pi/dim only.
	if got := providers[0].EnabledModelsForRuntime("codex"); len(got) != 1 || got[0].ID != "deepseek-chat" {
		t.Fatalf("unexpected codex enabled models: %+v", got)
	}
	if got := providers[0].EnabledModelsForRuntime("pi"); len(got) != 2 {
		t.Fatalf("unexpected pi enabled models: %+v", got)
	}
	if got := providers[0].EnabledModelsForRuntime("dim"); len(got) != 2 {
		t.Fatalf("unexpected dim enabled models: %+v", got)
	}
	if got := providers[2].EnabledModelsForRuntime("claude"); len(got) != 1 || got[0].ID != "claude-sonnet-4-6" {
		t.Fatalf("unexpected claude enabled models: %+v", got)
	}
	if got := providers[2].EnabledModelsForRuntime("pi"); len(got) != 1 || got[0].ID != "claude-sonnet-4-6" {
		t.Fatalf("unexpected pi Anthropic enabled models: %+v", got)
	}

	// ResolveCustomModel routes qualified IDs accurately per runtime.
	p, m, ok := ResolveCustomModel(providers, "codex", "deepseek-prod/deepseek-chat")
	if !ok || p.ID != "deepseek-prod" || m.ID != "deepseek-chat" {
		t.Fatalf("expected codex to resolve deepseek-prod/deepseek-chat, got ok=%v p=%+v m=%+v", ok, p, m)
	}
	if _, m, ok := ResolveCustomModel(providers, "dim", "deepseek-prod/deepseek-reasoner"); !ok || m.ID != "deepseek-reasoner" {
		t.Fatalf("expected dim to resolve deepseek-prod/deepseek-reasoner")
	}
	if _, _, ok := ResolveCustomModel(providers, "codex", "deepseek-prod/deepseek-reasoner"); ok {
		t.Fatalf("expected codex NOT to resolve pi/dim-only deepseek-reasoner")
	}
	if _, _, ok := ResolveCustomModel(providers, "claude", "deepseek-prod/deepseek-chat"); ok {
		t.Fatalf("expected claude NOT to resolve OpenAI custom provider model")
	}
	if _, m, ok := ResolveCustomModel(providers, "claude", "anthropic-compat/claude-sonnet-4-6"); !ok || m.ID != "claude-sonnet-4-6" {
		t.Fatalf("expected claude to resolve anthropic-compat/claude-sonnet-4-6")
	}
	if _, m, ok := ResolveCustomModel(providers, "pi", "anthropic-compat/claude-sonnet-4-6"); !ok || m.ID != "claude-sonnet-4-6" {
		t.Fatalf("expected pi to resolve anthropic-compat/claude-sonnet-4-6")
	}
	if _, m, ok := ResolveCustomModel(providers, "dim", "anthropic-compat/claude-sonnet-4-6"); !ok || m.ID != "claude-sonnet-4-6" {
		t.Fatalf("expected dim to resolve anthropic-compat/claude-sonnet-4-6")
	}
	if _, _, ok := ResolveCustomModel(providers, "codex", "anthropic-compat/claude-sonnet-4-6"); ok {
		t.Fatalf("expected codex NOT to resolve Anthropic custom provider model")
	}
	if _, _, ok := ResolveCustomModel(providers, "agy", "deepseek-prod/deepseek-chat"); ok {
		t.Fatalf("expected agy NOT to resolve any custom provider model")
	}

	cfgKey, envVar := CodexProviderConfigKey("deepseek-prod")
	if cfgKey != "kephal_deepseek_prod" || envVar != "KEPHAL_PROVIDER_DEEPSEEK_PROD_API_KEY" {
		t.Fatalf("unexpected codex config key/env: %q / %q", cfgKey, envVar)
	}

	// Verify RuntimeSettings.Clone preserves ModelProviders & BridgeCodexToPi.
	f := false
	rs := DefaultRuntimeSettings()
	rs.BridgeCodexToPi = &f
	rs.ModelProviders = providers
	cloned := rs.Clone()
	if cloned.IsCodexPiBridgeEnabled() {
		t.Fatalf("expected cloned BridgeCodexToPi=false")
	}
	if len(cloned.ModelProviders) != 3 || len(cloned.ModelProviders[0].Models) != 3 {
		t.Fatalf("expected cloned ModelProviders preserved, got %+v", cloned.ModelProviders)
	}
}

func TestMagpieMultiProtocolGatewayResolution(t *testing.T) {
	if got := NormalizeProviderAPI("magpie"); got != ProviderAPIMagpie {
		t.Fatalf("expected NormalizeProviderAPI(magpie) = %q, got %q", ProviderAPIMagpie, got)
	}
	if IsUnsupportedProviderAPI(ProviderAPIMagpie) {
		t.Fatalf("expected ProviderAPIMagpie to be supported dynamically across runtimes")
	}

	// Register a synthetic Gemini-only future runtime to verify zero-hardcoding protocol selection.
	RegisterRuntime(RuntimeDescriptor{
		ID:    "gemini-cli",
		Name:  "Gemini CLI",
		Short: "Gemini",
		Capabilities: RuntimeCapabilities{
			CustomProviders: &CustomProviderCapability{
				SupportedAPIs: []ProviderAPI{ProviderAPIGoogle},
				ConfigMode:    ProviderConfigEnvOverride,
			},
		},
	})
	defer UnregisterRuntime("gemini-cli")

	if root := MagpieBaseRootURL("http://127.0.0.1:3425/v1/"); root != "http://127.0.0.1:3425" {
		t.Fatalf("MagpieBaseRootURL(/v1/) = %q, want http://127.0.0.1:3425", root)
	}
	if root := MagpieBaseRootURL("http://127.0.0.1:3425/v1beta"); root != "http://127.0.0.1:3425" {
		t.Fatalf("MagpieBaseRootURL(/v1beta) = %q, want http://127.0.0.1:3425", root)
	}

	magpie := (CustomModelProvider{
		ID:      "magpie",
		Name:    "Magpie (Local Gateway)",
		API:     ProviderAPIMagpie,
		BaseURL: "http://127.0.0.1:3425/v1/",
		Enabled: true,
		Models: []CustomModelEntry{
			{ID: "deepseek/deepseek-v4-pro", Name: "DeepSeek V4 Pro", Enabled: true, Reasoning: true},
			{ID: "group/daily-coding", Name: "Daily Coding", Enabled: true, Reasoning: true},
		},
	}).Clone()
	if magpie.BaseURL != "http://127.0.0.1:3425" {
		t.Fatalf("expected Clone() to canonicalize Magpie root URL, got %q", magpie.BaseURL)
	}
	for _, wantRT := range []string{"codex", "claude", "pi", "dim", "gemini-cli"} {
		if !slices.Contains(magpie.Agents, wantRT) {
			t.Fatalf("expected Magpie default agents to include %q dynamically, got %v", wantRT, magpie.Agents)
		}
	}
	if slices.Contains(magpie.Agents, "agy") {
		t.Fatalf("unexpected ineligible runtime agy in Magpie agents: %v", magpie.Agents)
	}

	cases := []struct {
		rt      string
		wantAPI ProviderAPI
		wantURL string
	}{
		{"codex", ProviderAPIOpenAIResponses, "http://127.0.0.1:3425/v1"},
		{"claude", ProviderAPIAnthropic, "http://127.0.0.1:3425"},
		{"pi", ProviderAPIOpenAIResponses, "http://127.0.0.1:3425/v1"},
		{"dim", ProviderAPIOpenAIResponses, "http://127.0.0.1:3425/v1"},
		{"gemini-cli", ProviderAPIGoogle, "http://127.0.0.1:3425/v1beta"},
	}
	for _, tc := range cases {
		effAPI, effURL, ok := ResolveProviderEndpointForRuntime(magpie, tc.rt)
		if !ok || effAPI != tc.wantAPI || effURL != tc.wantURL {
			t.Fatalf("ResolveProviderEndpointForRuntime(%q) = (%q, %q, %v), want (%q, %q, true)", tc.rt, effAPI, effURL, ok, tc.wantAPI, tc.wantURL)
		}
		if _, m, ok := ResolveCustomModel([]CustomModelProvider{magpie}, tc.rt, "magpie/deepseek/deepseek-v4-pro"); !ok || m.ID != "deepseek/deepseek-v4-pro" {
			t.Fatalf("expected nested slash model magpie/deepseek/deepseek-v4-pro resolved for %q", tc.rt)
		}
		if _, m, ok := ResolveCustomModel([]CustomModelProvider{magpie}, tc.rt, "magpie/group/daily-coding"); !ok || m.ID != "group/daily-coding" {
			t.Fatalf("expected routing group model magpie/group/daily-coding resolved for %q", tc.rt)
		}
	}

	if RuntimeNeedsProviderBridge("codex", ProviderAPIMagpie) {
		t.Fatalf("expected Codex over Magpie to use native Responses without local Chat bridge")
	}
	if got := ResolveMagpieAuthToken("", "claude"); got != "magpie-claude" {
		t.Fatalf("ResolveMagpieAuthToken('', 'claude') = %q, want magpie-claude", got)
	}
	if got := ResolveMagpieAuthToken("magpie", "codex"); got != "magpie-codex" {
		t.Fatalf("ResolveMagpieAuthToken('magpie', 'codex') = %q, want magpie-codex", got)
	}
	if got := ResolveMagpieAuthToken("sk-magpie-secret", "claude"); got != "sk-magpie-secret" {
		t.Fatalf("expected explicit gateway key preserved, got %q", got)
	}

	var hasMagpiePreset bool
	for _, pre := range BuiltinProviderPresets() {
		if pre.ID == "magpie" && pre.API == ProviderAPIMagpie && pre.BaseURL == "http://127.0.0.1:3425" {
			hasMagpiePreset = true
		}
	}
	if !hasMagpiePreset {
		t.Fatalf("expected BuiltinProviderPresets to include magpie")
	}

	// Verify per-model Magpie native_endpoints routing & rich efforts preservation.
	claudeNative := (CustomModelEntry{
		ID:              "claude/claude-opus-4-6",
		Name:            "Claude Opus 4.6",
		Enabled:         true,
		Efforts:         []EffortLevel{EffortMax, EffortLow, EffortHigh, EffortXHigh},
		OwnedBy:         "claude",
		NativeEndpoints: []string{"/v1/messages"},
	}).Clone(ProviderAPIMagpie)
	if !claudeNative.Reasoning || !slices.Equal(claudeNative.EffectiveEfforts(), []EffortLevel{EffortLow, EffortHigh, EffortXHigh, EffortMax}) {
		t.Fatalf("unexpected normalized efforts: reasoning=%v efforts=%v", claudeNative.Reasoning, claudeNative.EffectiveEfforts())
	}
	mi := claudeNative.ToModelInfo(magpie, "pi")
	if !slices.Equal(mi.Efforts, []EffortLevel{EffortLow, EffortHigh, EffortXHigh, EffortMax}) || mi.DefaultEffort != EffortHigh {
		t.Fatalf("unexpected ModelInfo efforts/default: %+v", mi)
	}
	// Pi and DimAgent route Anthropic-native Magpie models over Anthropic Messages at root; Codex stays on Responses.
	for _, rt := range []string{"pi", "dim", "claude"} {
		api, u, ok := ResolveMagpieModelEndpointForRuntime(magpie, claudeNative, rt)
		if !ok || api != ProviderAPIAnthropic || u != "http://127.0.0.1:3425" {
			t.Fatalf("ResolveMagpieModelEndpointForRuntime(%q, claudeNative) = (%q, %q, %v), want (anthropic-messages, root, true)", rt, api, u, ok)
		}
	}
	if api, u, ok := ResolveMagpieModelEndpointForRuntime(magpie, claudeNative, "codex"); !ok || api != ProviderAPIOpenAIResponses || u != "http://127.0.0.1:3425/v1" {
		t.Fatalf("ResolveMagpieModelEndpointForRuntime(codex, claudeNative) = (%q, %q, %v), want (openai-responses, /v1, true)", api, u, ok)
	}

	// NormalizeAnthropicSDKBaseURL strips trailing /v1 and /v1/messages cleanly.
	for _, tc := range [][2]string{
		{"https://api.anthropic.com/v1/", "https://api.anthropic.com"},
		{"https://api.anthropic.com/v1/messages", "https://api.anthropic.com"},
		{"https://open.bigmodel.cn/api/anthropic/", "https://open.bigmodel.cn/api/anthropic"},
		{"http://127.0.0.1:3425/v1", "http://127.0.0.1:3425"},
	} {
		if got := NormalizeAnthropicSDKBaseURL(tc[0]); got != tc[1] {
			t.Fatalf("NormalizeAnthropicSDKBaseURL(%q) = %q, want %q", tc[0], got, tc[1])
		}
	}
}

func TestModelCapabilitiesAndSuggestProviderSlug(t *testing.T) {
	noTools := false
	entry := (CustomModelEntry{
		ID:              "claude/claude-opus-4-6",
		Name:            "Claude Opus 4.6",
		Enabled:         true,
		Reasoning:       true,
		Efforts:         []EffortLevel{EffortLow, EffortMedium, EffortHigh, EffortMax},
		InputImages:     true,
		ToolCalling:     &noTools,
		ContextWindow:   200_000,
		MaxTokens:       32_768,
		NativeEndpoints: []string{"/v1/messages"},
		ServiceTiers: []ServiceTierOption{
			{Tier: TierStandard, Name: "Standard"},
			{Tier: TierFast, Name: "Fast"},
		},
	}).Clone(ProviderAPIMagpie)

	caps := entry.ResolveCapabilities(ProviderAPIMagpie)
	if !caps.Reasoning || len(caps.Efforts) != 4 || !caps.Vision || caps.ToolCalling || caps.ContextWindow != 200_000 || caps.MaxOutputTokens != 32_768 || !caps.HasFastTier || caps.NativeProtocol != "Anthropic" {
		t.Fatalf("unexpected resolved custom model capabilities: %+v", caps)
	}

	mi := entry.ToModelInfo(CustomModelProvider{ID: "magpie", Name: "Magpie", API: ProviderAPIMagpie}, "pi")
	miCaps := mi.ResolveCapabilities("pi")
	if !miCaps.Reasoning || !miCaps.Vision || miCaps.ToolCalling || miCaps.MaxOutputTokens != 32_768 || !miCaps.HasFastTier {
		t.Fatalf("unexpected resolved ModelInfo capabilities: %+v", miCaps)
	}

	for _, tc := range []struct {
		name, url, want string
	}{
		{"DeepSeek Prod", "https://api.deepseek.com/v1", "deepseek-prod"},
		{"火山方舟", "https://ark.cn-beijing.volces.com/api/v3", "ark"},
		{"公司私有中转", "http://127.0.0.1:8080/v1", "local-8080"},
		{"本地网关", "", "custom"},
	} {
		if got := SuggestProviderSlug(tc.name, tc.url); got != tc.want {
			t.Fatalf("SuggestProviderSlug(%q, %q) = %q, want %q", tc.name, tc.url, got, tc.want)
		}
	}

	// Non-ASCII custom provider name still gets a valid ID on Clone().
	zhProv := (CustomModelProvider{
		Name:    "我的中转站",
		API:     ProviderAPIOpenAICompletions,
		BaseURL: "https://relay.example.org/v1",
		Enabled: true,
	}).Clone()
	if zhProv.ID != "relay" {
		t.Fatalf("expected non-ASCII provider to derive host slug 'relay', got %q", zhProv.ID)
	}
}

func TestOpenCodeGoPresetsAndURLHelpers(t *testing.T) {
	byID := map[string]CustomProviderPreset{}
	for _, pre := range BuiltinProviderPresets() {
		byID[pre.ID] = pre
	}

	oc, ok := byID["opencode-go"]
	if !ok {
		t.Fatalf("expected BuiltinProviderPresets to include opencode-go")
	}
	for _, splitID := range []string{"opencode-go-anthropic", "deepseek-anthropic"} {
		if _, splitExists := byID[splitID]; splitExists {
			t.Fatalf("expected dual-protocol preset %q to be unified, not duplicated", splitID)
		}
	}
	wantAgents := []string{"codex", "claude", "pi", "dim"}
	if oc.Name != "OpenCode Go" || oc.API != ProviderAPIMulti || oc.BaseURL != "https://opencode.ai/inference/go" || oc.KeyPlaceholder != "oc_sk_..." || len(oc.DefaultModels) == 0 || !slices.Equal(oc.DefaultAgents, wantAgents) {
		t.Fatalf("unexpected unified opencode-go preset: %+v", oc)
	}

	// All dual-protocol presets use ProviderAPIMulti and support all 4 compatible agents.
	for _, multiID := range []string{"opencode-go", "deepseek", "openrouter", "zhipu", "kimi", "minimax", "qwen", "siliconflow", "newapi"} {
		pre, exists := byID[multiID]
		if !exists {
			t.Fatalf("expected BuiltinProviderPresets to include %q", multiID)
		}
		if pre.API != ProviderAPIMulti || !slices.Equal(pre.DefaultAgents, wantAgents) {
			t.Fatalf("expected %q to be unified multi-protocol with all 4 agents, got api=%q agents=%v", multiID, pre.API, pre.DefaultAgents)
		}
	}

	// URL root normalization handles all official OpenCode Go endpoints and legacy /zen/go.
	for _, tc := range [][2]string{
		{"https://opencode.ai/inference/go", "https://opencode.ai/inference/go"},
		{"https://opencode.ai/inference/go/openai/v1", "https://opencode.ai/inference/go"},
		{"https://opencode.ai/inference/go/anthropic", "https://opencode.ai/inference/go"},
		{"https://opencode.ai/inference/go/anthropic/v1/messages", "https://opencode.ai/inference/go"},
		{"https://opencode.ai/inference/go/google/v1beta", "https://opencode.ai/inference/go"},
		{"https://opencode.ai/zen/go/v1", "https://opencode.ai/inference/go"},
	} {
		if got := OpenCodeGoRootURL(tc[0]); got != tc[1] {
			t.Fatalf("OpenCodeGoRootURL(%q) = %q, want %q", tc[0], got, tc[1])
		}
	}

	// Verify dual-protocol endpoint derivation for major vendors (CN & Global variants).
	for _, tc := range []struct {
		base    string
		wantOAI string
		wantAnt string
	}{
		{"https://api.deepseek.com/v1", "https://api.deepseek.com/v1", "https://api.deepseek.com/anthropic"},
		{"https://openrouter.ai/api/v1", "https://openrouter.ai/api/v1", "https://openrouter.ai/api"},
		{"https://open.bigmodel.cn/api/paas/v4", "https://open.bigmodel.cn/api/paas/v4", "https://open.bigmodel.cn/api/anthropic"},
		{"https://open.bigmodel.cn/api/coding/paas/v4", "https://open.bigmodel.cn/api/coding/paas/v4", "https://open.bigmodel.cn/api/anthropic"},
		{"https://api.kimi.com/coding/v1", "https://api.kimi.com/coding/v1", "https://api.kimi.com/coding"},
		{"https://api.minimaxi.com/v1", "https://api.minimaxi.com/v1", "https://api.minimaxi.com/anthropic"},
		{"https://api.minimax.io/v1", "https://api.minimax.io/v1", "https://api.minimax.io/anthropic"},
		{"https://api.siliconflow.cn/v1", "https://api.siliconflow.cn/v1", "https://api.siliconflow.cn"},
		{"https://dashscope.aliyuncs.com/compatible-mode/v1", "https://dashscope.aliyuncs.com/compatible-mode/v1", "https://dashscope.aliyuncs.com/apps/anthropic"},
		{"https://relay.example.com/v1", "https://relay.example.com/v1", "https://relay.example.com"},
	} {
		eps := DeriveMultiProtocolURLs(tc.base)
		if eps[ProviderAPIOpenAICompletions] != tc.wantOAI || eps[ProviderAPIAnthropic] != tc.wantAnt {
			t.Fatalf("DeriveMultiProtocolURLs(%q) = %+v, want OAI=%q Ant=%q", tc.base, eps, tc.wantOAI, tc.wantAnt)
		}
	}

	// Verify DeepSeek multi-protocol routing: Codex -> Chat /v1, Claude -> Anthropic /anthropic.
	ds := (CustomModelProvider{
		ID:      "deepseek",
		Name:    "DeepSeek",
		API:     ProviderAPIMulti,
		BaseURL: "https://api.deepseek.com/v1",
		APIKey:  "sk-ds",
		Enabled: true,
		Agents:  wantAgents,
		Models:  []CustomModelEntry{{ID: "deepseek-chat", Enabled: true}},
	}).Clone()
	if api, u, ok := ResolveProviderEndpointForRuntime(ds, "codex"); !ok || api != ProviderAPIOpenAICompletions || u != "https://api.deepseek.com/v1" {
		t.Fatalf("DeepSeek codex endpoint = (%q, %q, %v)", api, u, ok)
	}
	if api, u, ok := ResolveProviderEndpointForRuntime(ds, "claude"); !ok || api != ProviderAPIAnthropic || u != "https://api.deepseek.com/anthropic" {
		t.Fatalf("DeepSeek claude endpoint = (%q, %q, %v)", api, u, ok)
	}

	// OpenRouter multi-protocol routes Claude models over native Anthropic in Pi & DimAgent.
	orProv := (CustomModelProvider{
		ID:      "openrouter",
		Name:    "OpenRouter",
		API:     ProviderAPIMulti,
		BaseURL: "https://openrouter.ai/api/v1",
		APIKey:  "sk-or",
		Enabled: true,
		Agents:  wantAgents,
		Models: []CustomModelEntry{
			{ID: "anthropic/claude-sonnet-4-6", Enabled: true},
			{ID: "deepseek/deepseek-r1", Enabled: true},
		},
	}).Clone()
	if api, u, ok := ResolveMagpieModelEndpointForRuntime(orProv, orProv.Models[0], "pi"); !ok || api != ProviderAPIAnthropic || u != "https://openrouter.ai/api" {
		t.Fatalf("OpenRouter Claude model on Pi = (%q, %q, %v)", api, u, ok)
	}
	if api, u, ok := ResolveMagpieModelEndpointForRuntime(orProv, orProv.Models[1], "pi"); !ok || api != ProviderAPIOpenAICompletions || u != "https://openrouter.ai/api/v1" {
		t.Fatalf("OpenRouter DeepSeek model on Pi = (%q, %q, %v)", api, u, ok)
	}

	// Verify automatic per-runtime & per-model routing for OpenCode Go across Codex, Claude Code, Pi, and DimAgent.
	prov := (CustomModelProvider{
		ID:      "opencode-go",
		Name:    "OpenCode Go",
		API:     ProviderAPIMulti,
		BaseURL: "https://opencode.ai/inference/go/openai/v1",
		APIKey:  "oc_sk_test",
		Enabled: true,
		Agents:  wantAgents,
		Models: []CustomModelEntry{
			{ID: "kimi-k3.1-pro", Enabled: true, NativeEndpoints: []string{"/v1/chat/completions"}},
			{ID: "gpt-6-luna", Enabled: true, NativeEndpoints: []string{"/v1/responses"}},
			{ID: "claude-haiku-5-5", Enabled: true, NativeEndpoints: []string{"/v1/messages"}},
			{ID: "gemini-4-argon", Enabled: true, NativeEndpoints: []string{"/v1beta/generateContent"}},
		},
	}).Clone()
	if prov.BaseURL != "https://opencode.ai/inference/go" {
		t.Fatalf("expected Clone() to canonicalize OpenCode Go BaseURL to root, got %q", prov.BaseURL)
	}

	// Codex always routes over Responses at /openai/v1; Claude Code always routes over Anthropic at /anthropic.
	if api, u, ok := ResolveProviderEndpointForRuntime(prov, "codex"); !ok || api != ProviderAPIOpenAIResponses || u != "https://opencode.ai/inference/go/openai/v1" {
		t.Fatalf("ResolveProviderEndpointForRuntime(codex) = (%q, %q, %v)", api, u, ok)
	}
	if api, u, ok := ResolveProviderEndpointForRuntime(prov, "claude"); !ok || api != ProviderAPIAnthropic || u != "https://opencode.ai/inference/go/anthropic" {
		t.Fatalf("ResolveProviderEndpointForRuntime(claude) = (%q, %q, %v)", api, u, ok)
	}

	// Multi-protocol runtimes (Pi, DimAgent) automatically pick each model's native protocol & endpoint.
	for _, rt := range []string{"pi", "dim"} {
		if api, u, ok := ResolveMagpieModelEndpointForRuntime(prov, prov.Models[0], rt); !ok || api != ProviderAPIOpenAICompletions || u != "https://opencode.ai/inference/go/openai/v1" {
			t.Fatalf("kimi-k3.1-pro on %s = (%q, %q, %v)", rt, api, u, ok)
		}
		if api, u, ok := ResolveMagpieModelEndpointForRuntime(prov, prov.Models[1], rt); !ok || api != ProviderAPIOpenAIResponses || u != "https://opencode.ai/inference/go/openai/v1" {
			t.Fatalf("gpt-6-luna on %s = (%q, %q, %v)", rt, api, u, ok)
		}
		if api, u, ok := ResolveMagpieModelEndpointForRuntime(prov, prov.Models[2], rt); !ok || api != ProviderAPIAnthropic || u != "https://opencode.ai/inference/go/anthropic" {
			t.Fatalf("claude-haiku-5-5 on %s = (%q, %q, %v)", rt, api, u, ok)
		}
		if api, u, ok := ResolveMagpieModelEndpointForRuntime(prov, prov.Models[3], rt); !ok || api != ProviderAPIGoogle || u != "https://opencode.ai/inference/go/google/v1beta" {
			t.Fatalf("gemini-4-argon on %s = (%q, %q, %v)", rt, api, u, ok)
		}
	}

	// Capabilities surface each model's native protocol label cleanly.
	if got := prov.Models[0].ResolveCapabilities(ProviderAPIMulti).NativeProtocol; got != "OpenAI Chat" {
		t.Fatalf("expected OpenAI Chat native protocol, got %q", got)
	}
	if got := prov.Models[1].ResolveCapabilities(ProviderAPIMulti).NativeProtocol; got != "Responses" {
		t.Fatalf("expected Responses native protocol, got %q", got)
	}
	if got := prov.Models[2].ResolveCapabilities(ProviderAPIMulti).NativeProtocol; got != "Anthropic" {
		t.Fatalf("expected Anthropic native protocol, got %q", got)
	}
	if got := prov.Models[3].ResolveCapabilities(ProviderAPIMulti).NativeProtocol; got != "Gemini" {
		t.Fatalf("expected Gemini native protocol, got %q", got)
	}
}

func TestCodexResponsesCompatProxySelection(t *testing.T) {
	openCodeMulti := (CustomModelProvider{
		ID:      "opencode-go",
		Name:    "OpenCode Go",
		API:     ProviderAPIMulti,
		BaseURL: "https://opencode.ai/inference/go",
		Enabled: true,
		Agents:  []string{"codex"},
		Models:  []CustomModelEntry{{ID: "subq-savant-1.4-free", Enabled: true}},
	}).Clone()
	if !CodexProviderNeedsResponsesCompatProxy(openCodeMulti) {
		t.Fatal("expected OpenCode Go (multi) to route through Codex Responses compat proxy")
	}
	if !CodexProviderProactiveToolImageCompat(openCodeMulti, "https://opencode.ai/inference/go/openai/v1") {
		t.Fatal("expected OpenCode Go to enable proactive tool-image compatibility")
	}

	openCodeDirectResponses := (CustomModelProvider{
		ID:      "my-opencode",
		Name:    "OpenCode Custom",
		API:     ProviderAPIOpenAIResponses,
		BaseURL: "https://opencode.ai/inference/go/openai/v1",
		Enabled: true,
		Agents:  []string{"codex"},
		Models:  []CustomModelEntry{{ID: "subq-savant-1.4-free", Enabled: true}},
	}).Clone()
	if !CodexProviderNeedsResponsesCompatProxy(openCodeDirectResponses) ||
		!CodexProviderProactiveToolImageCompat(openCodeDirectResponses, openCodeDirectResponses.BaseURL) {
		t.Fatal("expected manual OpenCode Go openai-responses provider to use proactive compat proxy")
	}

	genericGateway := (CustomModelProvider{
		ID:      "acme-gw",
		Name:    "Acme Gateway",
		API:     ProviderAPIOpenAIResponses,
		BaseURL: "https://gateway.acme.example/v1",
		Enabled: true,
		Agents:  []string{"codex"},
		Models:  []CustomModelEntry{{ID: "gpt-5.4", Enabled: true}},
	}).Clone()
	if !CodexProviderNeedsResponsesCompatProxy(genericGateway) {
		t.Fatal("expected third-party Responses gateway to route through compat proxy for auto fallback")
	}
	if CodexProviderProactiveToolImageCompat(genericGateway, genericGateway.BaseURL) {
		t.Fatal("expected unknown third-party Responses gateway to try native payload first in auto mode")
	}

	openAIDirect := (CustomModelProvider{
		ID:      "openai-direct",
		Name:    "OpenAI",
		API:     ProviderAPIOpenAIResponses,
		BaseURL: "https://api.openai.com/v1",
		Enabled: true,
		Agents:  []string{"codex"},
		Models:  []CustomModelEntry{{ID: "gpt-5.4", Enabled: true}},
	}).Clone()
	if CodexProviderNeedsResponsesCompatProxy(openAIDirect) {
		t.Fatal("expected official api.openai.com to stay direct in default auto mode")
	}
	openAIDirect.CodexToolImageCompat = CodexToolImageCompatUserMessage
	if !CodexProviderNeedsResponsesCompatProxy(openAIDirect) || !CodexProviderProactiveToolImageCompat(openAIDirect, openAIDirect.BaseURL) {
		t.Fatal("expected explicit user_message mode to activate compat proxy even on api.openai.com")
	}

	magpie := (CustomModelProvider{
		ID:      "magpie",
		Name:    "Magpie",
		API:     ProviderAPIMagpie,
		BaseURL: "http://127.0.0.1:3425",
		Enabled: true,
		Agents:  []string{"codex"},
		Models:  []CustomModelEntry{{ID: "group/daily", Enabled: true}},
	}).Clone()
	if CodexProviderNeedsResponsesCompatProxy(magpie) {
		t.Fatal("expected local Magpie gateway to stay direct in default auto mode")
	}
}

func TestOpenCodeProviderAuthModeAndHelpers(t *testing.T) {
	if got := NormalizeProviderAuthMode(""); got != ProviderAuthAPIKey {
		t.Fatalf("expected blank auth mode -> api_key, got %q", got)
	}
	if got := NormalizeProviderAuthMode("api_key"); got != ProviderAuthAPIKey {
		t.Fatalf("expected api_key -> blank canonical api_key, got %q", got)
	}
	if got := NormalizeProviderAuthMode("OAUTH"); got != ProviderAuthOAuth {
		t.Fatalf("expected OAUTH -> oauth, got %q", got)
	}
	if got := NormalizeProviderAuthMode("device"); got != ProviderAuthOAuth {
		t.Fatalf("expected device -> oauth, got %q", got)
	}

	if got := OpenCodeConsoleBaseURL("https://opencode.ai/inference/go"); got != "https://opencode.ai/console" {
		t.Fatalf("OpenCodeConsoleBaseURL(prod) = %q", got)
	}
	if got := OpenCodeConsoleBaseURL("http://127.0.0.1:18080/inference/go"); got != "http://127.0.0.1:18080/console" {
		t.Fatalf("OpenCodeConsoleBaseURL(local) = %q", got)
	}
	if got := OpenCodeConsoleBaseURL("https://console.opencode.ai/v1"); got != "https://opencode.ai/console" {
		t.Fatalf("OpenCodeConsoleBaseURL(legacy console host) = %q", got)
	}
	if got := OpenCodeConsoleBaseURL(""); got != "https://opencode.ai/console" {
		t.Fatalf("OpenCodeConsoleBaseURL(empty) = %q", got)
	}

	oc := (CustomModelProvider{
		ID:       "opencode-go",
		Name:     "OpenCode Go",
		API:      ProviderAPIMulti,
		BaseURL:  "https://opencode.ai/inference/go",
		AuthMode: ProviderAuthOAuth,
		Enabled:  true,
		Models:   []CustomModelEntry{{ID: "kimi-k3.1-pro", Enabled: true}},
	}).Clone()
	if !oc.UsesOAuth() || !ProviderSupportsOAuth(oc) {
		t.Fatalf("expected cloned OpenCode Go OAuth provider to preserve OAuth support & mode: %+v", oc)
	}
	if !CodexProviderNeedsResponsesCompatProxy(oc) {
		t.Fatal("expected OAuth provider on Codex Responses to route through local proxy")
	}

	ocMirror := CustomModelProvider{ID: "custom", BaseURL: "http://127.0.0.1:9999/inference/go"}
	if !ProviderSupportsOAuth(ocMirror) {
		t.Fatal("expected /inference/go mirror to support OAuth")
	}
	ds := CustomModelProvider{ID: "deepseek", BaseURL: "https://api.deepseek.com/v1"}
	if ProviderSupportsOAuth(ds) {
		t.Fatal("expected DeepSeek NOT to advertise OpenCode OAuth")
	}
}
