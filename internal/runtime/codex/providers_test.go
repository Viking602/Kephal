package codex

import (
	"slices"
	"testing"

	"kephal/internal/domain"
)

func TestBuildArgsWithCustomModelProviders(t *testing.T) {
	providers := []domain.CustomModelProvider{
		{
			ID:      "deepseek",
			Name:    "DeepSeek",
			API:     domain.ProviderAPIOpenAICompletions,
			BaseURL: "https://api.deepseek.com/v1",
			APIKey:  "sk-ds",
			Enabled: true,
			Agents:  []string{"pi", "codex"},
			Models: []domain.CustomModelEntry{
				{ID: "deepseek-chat", Name: "DeepSeek V3", Enabled: true, ContextWindow: 128_000},
				{ID: "pi-only-model", Name: "Pi Only", Enabled: true, Agents: []string{"pi"}},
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
				{ID: "gemini-2.5-pro", Name: "Gemini 2.5 Pro", Enabled: true},
			},
		},
	}

	// 1. Custom Codex-enabled model routes via -c model_provider=vortex_deepseek and strips provider prefix in params["model"].
	args, params, err := BuildArgsWithProviders(
		domain.Thread{Runtime: "codex", Model: "deepseek/deepseek-chat"},
		domain.RuntimeConfig{},
		nil,
		providers,
	)
	if err != nil {
		t.Fatalf("BuildArgsWithProviders failed: %v", err)
	}
	if !slices.Contains(args, "model_provider=vortex_deepseek") {
		t.Fatalf("expected -c model_provider=vortex_deepseek in args, got %v", args)
	}
	if params["model"] != "deepseek-chat" {
		t.Fatalf("expected stripped upstream model 'deepseek-chat', got %v", params["model"])
	}
	if cfgMap, ok := params["config"].(map[string]any); !ok || cfgMap["model_context_window"] != int64(128_000) {
		t.Fatalf("expected custom context window 128000, got %+v", params["config"])
	}

	// 2. Native Codex model leaves model_provider unset and passes model directly.
	nativeArgs, nativeParams, err := BuildArgsWithProviders(
		domain.Thread{Runtime: "codex", Model: "gpt-5.4"},
		domain.RuntimeConfig{},
		nil,
		providers,
	)
	if err != nil {
		t.Fatalf("BuildArgsWithProviders native failed: %v", err)
	}
	for _, a := range nativeArgs {
		if a == "model_provider=vortex_deepseek" {
			t.Fatalf("unexpected model_provider override for native Codex model: %v", nativeArgs)
		}
	}
	if nativeParams["model"] != "gpt-5.4" {
		t.Fatalf("expected native model gpt-5.4, got %v", nativeParams["model"])
	}

	// 3. Pi-only model or Anthropic provider model must NOT trigger Codex model_provider override.
	piOnlyArgs, _, err := BuildArgsWithProviders(
		domain.Thread{Runtime: "codex", Model: "deepseek/pi-only-model"},
		domain.RuntimeConfig{},
		nil,
		providers,
	)
	if err != nil {
		t.Fatalf("BuildArgsWithProviders pi-only failed: %v", err)
	}
	for _, a := range piOnlyArgs {
		if a == "model_provider=vortex_deepseek" {
			t.Fatalf("expected no model_provider override for pi-only model, got %v", piOnlyArgs)
		}
	}

	// 4. Magpie nested-slash and group routing models resolve cleanly for Codex.
	magpie := (domain.CustomModelProvider{
		ID:      "magpie",
		Name:    "Magpie (Local Gateway)",
		API:     domain.ProviderAPIMagpie,
		BaseURL: "http://127.0.0.1:3425",
		Enabled: true,
		Models: []domain.CustomModelEntry{
			{ID: "deepseek/deepseek-v4-pro", Name: "DeepSeek V4 Pro", Enabled: true, ContextWindow: 256_000},
			{ID: "group/daily-coding", Name: "Daily Coding", Enabled: true},
		},
	}).Clone()
	magArgs, magParams, err := BuildArgsWithProviders(
		domain.Thread{Runtime: "codex", Model: "magpie/group/daily-coding"},
		domain.RuntimeConfig{},
		nil,
		[]domain.CustomModelProvider{magpie},
	)
	if err != nil {
		t.Fatalf("BuildArgsWithProviders magpie failed: %v", err)
	}
	if !slices.Contains(magArgs, "model_provider=vortex_magpie") || magParams["model"] != "group/daily-coding" {
		t.Fatalf("unexpected Codex Magpie args/params: args=%v params=%+v", magArgs, magParams)
	}
}
