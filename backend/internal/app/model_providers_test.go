package app

import (
	"context"
	"encoding/base64"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
)

func TestEnrichRuntimeCatalogCodexBridgeAndCustomProviders(t *testing.T) {
	home := t.TempDir()
	codexDir := filepath.Join(home, ".codex")
	if err := os.MkdirAll(codexDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(codexDir, "auth.json"), []byte(`{"auth_mode":"chatgpt","tokens":{"access_token":"tok_abc","refresh_token":"ref_abc"}}`), 0o600); err != nil {
		t.Fatal(err)
	}

	settings := domain.DefaultRuntimeSettings()
	settings.Runtimes["codex"] = domain.RuntimeConfig{Env: []domain.EnvVar{{Key: "CODEX_HOME", Value: codexDir}}}
	settings.ModelProviders = []domain.CustomModelProvider{
		{
			ID:      "deepseek",
			Name:    "DeepSeek",
			API:     domain.ProviderAPIOpenAICompletions,
			BaseURL: "https://api.deepseek.com/v1",
			APIKey:  "sk-ds",
			Enabled: true,
			Agents:  []string{"pi", "codex"},
			Models: []domain.CustomModelEntry{
				{ID: "deepseek-chat", Name: "DeepSeek V3", Enabled: true},
				{ID: "deepseek-reasoner", Name: "DeepSeek R1", Enabled: true, Reasoning: true, Agents: []string{"pi"}},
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

	codexModels := []domain.ModelInfo{
		{ID: "gpt-5.4", Name: "GPT-5.4", Efforts: []domain.EffortLevel{domain.EffortMedium, domain.EffortHigh}},
	}

	// Pi receives: host anthropic model (now allowed!) + bridged openai-codex/gpt-5.4 + deepseek/* + google/gemini-2.5-pro.
	piInfo := enrichRuntimeCatalog("pi", agent.Info{
		Name:      "pi",
		Available: true,
		Models:    []domain.ModelInfo{{ID: "anthropic/claude-sonnet-4-5", Name: "Claude"}},
	}, settings, codexModels, home, "")
	hasModel := func(models []domain.ModelInfo, id string) bool {
		for _, m := range models {
			if strings.EqualFold(m.ID, id) {
				return true
			}
		}
		return false
	}
	for _, want := range []string{"anthropic/claude-sonnet-4-5", "openai-codex/gpt-5.4", "deepseek/deepseek-chat", "deepseek/deepseek-reasoner", "google/gemini-2.5-pro"} {
		if !hasModel(piInfo.Models, want) {
			t.Fatalf("expected Pi catalog to include %q, got %+v", want, piInfo.Models)
		}
	}
	if piInfo.Account == nil || !piInfo.Account.LoggedIn || piInfo.Account.AuthMethod != "codex_bridge" {
		t.Fatalf("expected Pi account enriched with codex_bridge OpenAI identity, got %+v", piInfo.Account)
	}

	// Codex receives: native gpt-5.4 + deepseek/deepseek-chat ONLY (no pi-only deepseek-reasoner, no Google Gemini).
	codexInfo := enrichRuntimeCatalog("codex", agent.Info{Name: "Codex", Available: true, Models: codexModels}, settings, codexModels, home, "")
	if !hasModel(codexInfo.Models, "gpt-5.4") || !hasModel(codexInfo.Models, "deepseek/deepseek-chat") {
		t.Fatalf("expected Codex catalog to include gpt-5.4 and deepseek/deepseek-chat, got %+v", codexInfo.Models)
	}
	if hasModel(codexInfo.Models, "deepseek/deepseek-reasoner") || hasModel(codexInfo.Models, "google/gemini-2.5-pro") {
		t.Fatalf("unexpected pi-only model leaked into Codex catalog: %+v", codexInfo.Models)
	}

	// Add an Anthropic-compatible provider and test Pi, DimAgent, Claude Code, and AGY filtering.
	settings.ModelProviders = append(settings.ModelProviders, domain.CustomModelProvider{
		ID:      "anthropic-proxy",
		Name:    "Anthropic Proxy",
		API:     domain.ProviderAPIAnthropic,
		BaseURL: "https://anthropic-proxy.example.com",
		APIKey:  "sk-ant-test",
		Enabled: true,
		Agents:  []string{"claude", "pi", "dim"},
		Models: []domain.CustomModelEntry{
			{ID: "claude-sonnet-4-6", Name: "Claude Sonnet 4.6", Enabled: true, Reasoning: true},
		},
	})
	settings.ModelProviders[0].Agents = []string{"pi", "codex", "dim"}
	settings.ModelProviders[0].Models[1].Agents = []string{"pi", "dim"}
	settings.ModelProviders[1].Agents = []string{"pi", "dim"}

	// Pi supports Anthropic, OpenAI Responses/Chat, and Gemini custom models dynamically.
	piWithAnth := enrichRuntimeCatalog("pi", agent.Info{Name: "pi", Available: true}, settings, codexModels, home, "")
	for _, want := range []string{"openai-codex/gpt-5.4", "deepseek/deepseek-chat", "deepseek/deepseek-reasoner", "google/gemini-2.5-pro", "anthropic-proxy/claude-sonnet-4-6"} {
		if !hasModel(piWithAnth.Models, want) {
			t.Fatalf("expected Pi catalog to include %q, got %+v", want, piWithAnth.Models)
		}
	}

	// DimAgent supports OpenAI, Gemini, and Anthropic custom models dynamically.
	dimInfo := enrichRuntimeCatalog("dim", agent.Info{Name: "DimAgent", Available: true}, settings, codexModels, home, "")
	for _, want := range []string{"deepseek/deepseek-chat", "deepseek/deepseek-reasoner", "google/gemini-2.5-pro", "anthropic-proxy/claude-sonnet-4-6"} {
		if !hasModel(dimInfo.Models, want) {
			t.Fatalf("expected DimAgent catalog to include %q, got %+v", want, dimInfo.Models)
		}
	}
	if dimInfo.Account == nil || !dimInfo.Account.LoggedIn || dimInfo.Account.AuthMethod != "custom_providers" {
		t.Fatalf("expected DimAgent custom_providers account status when no OAuth is active, got %+v", dimInfo.Account)
	}

	// Claude Code receives Anthropic custom models only (never OpenAI/Gemini).
	claudeInfo := enrichRuntimeCatalog("claude", agent.Info{Name: "Claude", Available: true}, settings, codexModels, home, "")
	if !hasModel(claudeInfo.Models, "anthropic-proxy/claude-sonnet-4-6") {
		t.Fatalf("expected Claude catalog to include Anthropic custom model, got %+v", claudeInfo.Models)
	}
	if hasModel(claudeInfo.Models, "deepseek/deepseek-chat") || hasModel(claudeInfo.Models, "google/gemini-2.5-pro") {
		t.Fatalf("unexpected non-Anthropic custom model leaked into Claude catalog: %+v", claudeInfo.Models)
	}

	// AGY does not declare custom provider support and remains untouched.
	agyInfo := enrichRuntimeCatalog("agy", agent.Info{Name: "AGY", Available: true}, settings, codexModels, home, "")
	if len(agyInfo.Models) != 0 {
		t.Fatalf("expected agy catalog untouched, got agy=%d", len(agyInfo.Models))
	}

	// Disabling BridgeCodexToPi removes openai-codex/* from Pi while keeping custom providers.
	off := false
	settings.BridgeCodexToPi = &off
	piNoBridge := enrichRuntimeCatalog("pi", agent.Info{Name: "pi", Available: true}, settings, codexModels, home, "")
	if hasModel(piNoBridge.Models, "openai-codex/gpt-5.4") {
		t.Fatalf("expected openai-codex/gpt-5.4 omitted when BridgeCodexToPi=false")
	}
	if !hasModel(piNoBridge.Models, "deepseek/deepseek-chat") {
		t.Fatalf("expected custom providers preserved when BridgeCodexToPi=false")
	}
}

func TestValidateRuntimeSettingsModelProviders(t *testing.T) {
	s := domain.DefaultRuntimeSettings()
	s.ModelProviders = []domain.CustomModelProvider{
		{
			ID:      "deepseek",
			Name:    "DeepSeek",
			API:     domain.ProviderAPIOpenAICompletions,
			BaseURL: "https://api.deepseek.com/v1/",
			APIKey:  "sk-test",
			Enabled: true,
			Agents:  []string{"pi", "codex", "claude"},
			Models: []domain.CustomModelEntry{
				{ID: "deepseek-chat", Enabled: true},
			},
		},
	}
	clean, err := ValidateRuntimeSettings(s)
	if err != nil {
		t.Fatalf("ValidateRuntimeSettings failed: %v", err)
	}
	if len(clean.ModelProviders) != 1 || clean.ModelProviders[0].BaseURL != "https://api.deepseek.com/v1" {
		t.Fatalf("unexpected cleaned providers: %+v", clean.ModelProviders)
	}

	// Reject invalid BaseURL scheme.
	bad := s.Clone()
	bad.ModelProviders[0].BaseURL = "ftp://example.com"
	if _, err := ValidateRuntimeSettings(bad); err == nil {
		t.Fatalf("expected error for invalid base_url scheme")
	}

	// Reject duplicate provider IDs.
	dup := s.Clone()
	dup.ModelProviders = append(dup.ModelProviders, dup.ModelProviders[0])
	if _, err := ValidateRuntimeSettings(dup); err == nil {
		t.Fatalf("expected error for duplicate provider id")
	}

	// Accept Anthropic-compatible provider with valid BaseURL and normalize its agents.
	anth := s.Clone()
	anth.ModelProviders = []domain.CustomModelProvider{{
		ID:      "anthropic",
		Name:    "Anthropic",
		API:     "anthropic-messages",
		BaseURL: "https://api.anthropic.com",
		Enabled: true,
		Agents:  []string{"pi", "claude", "dim"},
	}}
	cleanAnth, err := ValidateRuntimeSettings(anth)
	if err != nil {
		t.Fatalf("expected anthropic-messages provider to validate cleanly, got %v", err)
	}
	if len(cleanAnth.ModelProviders) != 1 || strings.Join(cleanAnth.ModelProviders[0].Agents, ",") != "pi,claude,dim" {
		t.Fatalf("unexpected normalized anthropic provider agents: %+v", cleanAnth.ModelProviders)
	}
}

func TestFetchProviderModelsAllProtocols(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/openai/models" && r.Header.Get("Authorization") == "Bearer oa-key":
			_, _ = w.Write([]byte(`{"data":[{"id":"gpt-5.4"},{"id":"text-embedding-3-large"},{"id":"deepseek-reasoner"}]}`))
		case r.URL.Path == "/anthropic/v1/models" && r.Header.Get("x-api-key") == "ant-key" && r.Header.Get("anthropic-version") == "2023-06-01":
			_, _ = w.Write([]byte(`{"data":[{"id":"claude-sonnet-4-6","display_name":"Claude Sonnet 4.6"},{"id":"claude-opus-4-6","display_name":"Claude Opus 4.6"}]}`))
		case r.URL.Path == "/gemini/models" && r.URL.Query().Get("key") == "gem-key":
			_, _ = w.Write([]byte(`{"models":[{"name":"models/gemini-2.5-pro","displayName":"Gemini 2.5 Pro","inputTokenLimit":1048576,"supportedGenerationMethods":["generateContent"]},{"name":"models/embedding-001","supportedGenerationMethods":["embedContent"]}]}`))
		default:
			w.WriteHeader(http.StatusUnauthorized)
			_, _ = w.Write([]byte(`unauthorized`))
		}
	}))
	defer srv.Close()

	// 1. OpenAI-compatible fetch (filters out text-embedding-3-large and infers reasoning on gpt-5.4 & deepseek-reasoner).
	oa := FetchProviderModels(context.Background(), FetchProviderModelsParams{
		API:     domain.ProviderAPIOpenAICompletions,
		BaseURL: srv.URL + "/openai",
		APIKey:  "oa-key",
	})
	if oa.Error != "" || len(oa.Models) != 2 {
		t.Fatalf("unexpected OpenAI fetch result: %+v", oa)
	}
	if oa.Models[0].ID != "deepseek-reasoner" || !oa.Models[0].Reasoning || oa.Models[1].ID != "gpt-5.4" || !oa.Models[1].Reasoning {
		t.Fatalf("unexpected OpenAI fetched models: %+v", oa.Models)
	}

	// 2. Anthropic-compatible fetch appends /v1/models and sends x-api-key + anthropic-version.
	ant := FetchProviderModels(context.Background(), FetchProviderModelsParams{
		API:     domain.ProviderAPIAnthropic,
		BaseURL: srv.URL + "/anthropic",
		APIKey:  "ant-key",
	})
	if ant.Error != "" || len(ant.Models) != 2 || ant.Models[0].ID != "claude-opus-4-6" || ant.Models[1].ID != "claude-sonnet-4-6" {
		t.Fatalf("unexpected Anthropic fetch result: %+v", ant)
	}

	// 3. Google Gemini fetch
	gem := FetchProviderModels(context.Background(), FetchProviderModelsParams{
		API:     domain.ProviderAPIGoogle,
		BaseURL: srv.URL + "/gemini",
		APIKey:  "gem-key",
	})
	if gem.Error != "" || len(gem.Models) != 1 || gem.Models[0].ID != "gemini-2.5-pro" || gem.Models[0].ContextWindow != 1048576 {
		t.Fatalf("unexpected Gemini fetch result: %+v", gem)
	}
}

func TestFetchProviderModelsFollowsCatalogPages(t *testing.T) {
	for _, tc := range []struct {
		api                  domain.ProviderAPI
		cursor, page1, page2 string
	}{
		{
			domain.ProviderAPIAnthropic, "after_id",
			`{"data":[{"id":"first"}],"has_more":true,"last_id":"cursor"}`,
			`{"data":[{"id":"first"},{"id":"last"}],"has_more":false}`,
		},
		{
			domain.ProviderAPIGoogle, "pageToken",
			`{"models":[{"name":"models/first"}],"nextPageToken":"cursor"}`,
			`{"models":[{"name":"models/first"},{"name":"models/last"}]}`,
		},
	} {
		t.Run(string(tc.api), func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				switch r.URL.Query().Get(tc.cursor) {
				case "":
					_, _ = w.Write([]byte(tc.page1))
				case "cursor":
					_, _ = w.Write([]byte(tc.page2))
				default:
					http.Error(w, "unexpected page cursor", http.StatusBadRequest)
				}
			}))
			defer srv.Close()
			got := FetchProviderModels(t.Context(), FetchProviderModelsParams{API: tc.api, BaseURL: srv.URL})
			if got.Error != "" || len(got.Models) != 2 || got.Models[0].ID != "first" || got.Models[1].ID != "last" {
				t.Fatalf("expected both pages with overlapping rows deduplicated, got %+v", got)
			}
		})
	}
}

func TestTestProviderConnection(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/v1/models" && r.Header.Get("Authorization") == "Bearer valid-key" {
			_, _ = w.Write([]byte(`{"data":[{"id":"deepseek-chat"},{"id":"deepseek-reasoner"}]}`))
			return
		}
		if r.URL.Path == "/v1/models" && r.Header.Get("x-api-key") == "valid-ant-key" {
			_, _ = w.Write([]byte(`{"data":[{"id":"claude-sonnet-4-6","display_name":"Claude Sonnet 4.6"}]}`))
			return
		}
		w.WriteHeader(http.StatusUnauthorized)
		_, _ = w.Write([]byte(`invalid api key`))
	}))
	defer srv.Close()

	okRes := TestProviderConnection(context.Background(), TestProviderConnectionParams{
		API:     domain.ProviderAPIOpenAICompletions,
		BaseURL: srv.URL + "/v1",
		APIKey:  "valid-key",
	})
	if !okRes.OK || okRes.ModelCount != 2 || okRes.LatencyMs < 1 || okRes.SampleModel == "" {
		t.Fatalf("expected successful connection test, got %+v", okRes)
	}

	failRes := TestProviderConnection(context.Background(), TestProviderConnectionParams{
		API:     domain.ProviderAPIOpenAICompletions,
		BaseURL: srv.URL + "/v1",
		APIKey:  "wrong-key",
	})
	if failRes.OK || failRes.Error == "" {
		t.Fatalf("expected failed connection test on 401, got %+v", failRes)
	}

	antRes := TestProviderConnection(context.Background(), TestProviderConnectionParams{
		API:     domain.ProviderAPIAnthropic,
		BaseURL: srv.URL,
		APIKey:  "valid-ant-key",
	})
	if !antRes.OK || antRes.ModelCount != 1 || antRes.SampleModel != "claude-sonnet-4-6" {
		t.Fatalf("expected successful Anthropic connection test, got %+v", antRes)
	}
}

func TestMagpieDetectionAndModelDiscovery(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/hello":
			_, _ = w.Write([]byte(`{"name":"magpie","version":"0.42.0"}`))
			return
		case "/v1/magpie/quotas":
			_, _ = w.Write([]byte(`{"object":"list","data":[{"provider":"claude"},{"provider":"codex"}]}`))
			return
		case "/v1/models":
			if r.Header.Get("Authorization") != "Bearer magpie-kephal" && r.Header.Get("Authorization") != "Bearer sk-magpie-lan" {
				w.WriteHeader(http.StatusUnauthorized)
				return
			}
			_, _ = w.Write([]byte(`{
				"object":"list",
				"data":[
					{"id":"deepseek/deepseek-v4-pro","object":"model","owned_by":"deepseek","magpie_label":"DeepSeek V4 Pro · DeepSeek","context_length":128000,"max_output_tokens":16384,"reasoning":true,"modalities":{"input":["text"],"output":["text"]}},
					{"id":"group/daily-coding","object":"model","owned_by":"group","magpie_label":"Daily Coding Group","context_window":200000,"reasoning_levels":["low","high","xhigh"],"modalities":{"input":["text","image"],"output":["text"]}},
					{"id":"claude/claude-opus-4-6","object":"model","owned_by":"claude","display_name":"Claude Opus 4.6","context_window":200000,"reasoning":true,"supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"},{"effort":"high"},{"effort":"max"}],"native_endpoints":["/v1/messages"],"modalities":{"input":["text","image"]}},
					{"id":"openai/gpt-image-1","object":"model","kind":"image","display_name":"GPT Image 1"}
				]
			}`))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	// 1. FetchProviderModels for Magpie canonicalizes /v1, skips non-chat kinds, parses rich metadata, and sorts groups first.
	fetched := FetchProviderModels(context.Background(), FetchProviderModelsParams{
		API:     domain.ProviderAPIMagpie,
		BaseURL: srv.URL + "/v1/",
	})
	if fetched.Error != "" || len(fetched.Models) != 3 || fetched.GroupCount != 1 {
		t.Fatalf("unexpected Magpie fetch result: %+v", fetched)
	}
	if fetched.Models[0].ID != "group/daily-coding" || !fetched.Models[0].IsGroup || fetched.Models[0].Name != "Daily Coding Group" || !fetched.Models[0].Reasoning || !fetched.Models[0].InputImages || fetched.Models[0].ContextWindow != 200000 {
		t.Fatalf("unexpected first Magpie model (expected group sorted first): %+v", fetched.Models[0])
	}
	if len(fetched.Models[0].Efforts) != 3 || fetched.Models[0].Efforts[2] != domain.EffortXHigh {
		t.Fatalf("expected Magpie group efforts [low high xhigh], got %+v", fetched.Models[0].Efforts)
	}
	if fetched.Models[1].ID != "claude/claude-opus-4-6" || !fetched.Models[1].PrefersAnthropicNative() || len(fetched.Models[1].Efforts) != 4 {
		t.Fatalf("expected Claude Magpie model native_endpoints & supported_reasoning_levels preserved: %+v", fetched.Models[1])
	}
	if fetched.Models[2].ID != "deepseek/deepseek-v4-pro" || fetched.Models[2].InputImages || !fetched.Models[2].Reasoning {
		t.Fatalf("expected Magpie modalities/reasoning preserved without false vision inference: %+v", fetched.Models[2])
	}

	// 2. TestProviderConnection verifies /api/hello version, group count, and explicit remote gateway key.
	connRes := TestProviderConnection(context.Background(), TestProviderConnectionParams{
		API:     domain.ProviderAPIMagpie,
		BaseURL: srv.URL,
		APIKey:  "sk-magpie-lan",
	})
	if !connRes.OK || connRes.Version != "0.42.0" || connRes.ModelCount != 3 || connRes.GroupCount != 1 || connRes.SampleModel != "group/daily-coding" {
		t.Fatalf("unexpected Magpie connection test result: %+v", connRes)
	}

	// 3. ResolveLocalMagpieConfig respects ~/.config/magpie/settings.json port and MAGPIE_ADDR override read-only.
	home := t.TempDir()
	magDir := filepath.Join(home, ".config", "magpie")
	if err := os.MkdirAll(magDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(magDir, "settings.json"), []byte(`{"port":4425}`), 0o600); err != nil {
		t.Fatal(err)
	}
	addr, src, found := ResolveLocalMagpieConfig(home, nil)
	if !found || src != "config" || addr != "http://127.0.0.1:4425" {
		t.Fatalf("unexpected ResolveLocalMagpieConfig result: addr=%q src=%q found=%v", addr, src, found)
	}
	envAddr, envSrc, envFound := ResolveLocalMagpieConfig(home, []string{"MAGPIE_ADDR=" + srv.URL})
	if !envFound || envSrc != "env" || envAddr != srv.URL {
		t.Fatalf("unexpected MAGPIE_ADDR resolution: addr=%q src=%q found=%v", envAddr, envSrc, envFound)
	}

	// 4. DetectLocalMagpie returns version, running status, model count, group count, and cached quota count.
	st := DetectLocalMagpie(context.Background(), home, []string{"MAGPIE_ADDR=" + srv.URL})
	if !st.Installed || !st.Running || st.Version != "0.42.0" || st.ModelCount != 3 || st.GroupCount != 1 || st.QuotaCount != 2 {
		t.Fatalf("unexpected DetectLocalMagpie status: %+v", st)
	}
}

func TestEnrichRuntimeCatalogPiStripsSubscriptionPlan(t *testing.T) {
	home := t.TempDir()
	codexDir := filepath.Join(home, ".codex")
	if err := os.MkdirAll(codexDir, 0o700); err != nil {
		t.Fatal(err)
	}
	hdr := base64.RawURLEncoding.EncodeToString([]byte(`{"alg":"RS256","typ":"JWT"}`))
	pay := base64.RawURLEncoding.EncodeToString([]byte(`{"email":"pro@example.com","https://api.openai.com/auth":{"chatgpt_plan_type":"pro","chatgpt_account_id":"acct_pro"}}`))
	idJWT := hdr + "." + pay + ".sig"
	if err := os.WriteFile(filepath.Join(codexDir, "auth.json"),
		[]byte(`{"auth_mode":"chatgpt","tokens":{"id_token":"`+idJWT+`","access_token":"tok_abc","refresh_token":"ref_abc"}}`), 0o600); err != nil {
		t.Fatal(err)
	}

	settings := domain.DefaultRuntimeSettings()
	settings.Runtimes["codex"] = domain.RuntimeConfig{Env: []domain.EnvVar{{Key: "CODEX_HOME", Value: codexDir}}}
	codexModels := []domain.ModelInfo{{ID: "gpt-5.4", Name: "GPT-5.4"}}
	piInfo := enrichRuntimeCatalog("pi", agent.Info{
		Name:      "pi",
		Available: true,
		Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "oauth", Plan: "Pro"},
	}, settings, codexModels, home, "")

	if piInfo.Account == nil || !piInfo.Account.LoggedIn || piInfo.Account.AuthMethod != "codex_bridge" {
		t.Fatalf("expected Pi codex_bridge account, got %+v", piInfo.Account)
	}
	if piInfo.Account.Email != "pro@example.com" {
		t.Fatal("expected the fixture Codex email to be preserved")
	}
	if piInfo.Account.Plan != "" {
		t.Fatalf("expected Pi Account.Plan stripped because Pi has no subscription quota capability, got %q", piInfo.Account.Plan)
	}
}

func TestEnrichRuntimeCatalogOverlaysPiCodexServiceTiers(t *testing.T) {
	home := t.TempDir()
	codexDir := filepath.Join(home, ".codex")
	if err := os.MkdirAll(codexDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(codexDir, "auth.json"), []byte(`{"auth_mode":"chatgpt","tokens":{"access_token":"tok_abc","refresh_token":"ref_abc"}}`), 0o600); err != nil {
		t.Fatal(err)
	}

	settings := domain.DefaultRuntimeSettings()
	settings.Runtimes["codex"] = domain.RuntimeConfig{Env: []domain.EnvVar{{Key: "CODEX_HOME", Value: codexDir}}}

	codexModels := []domain.ModelInfo{
		{
			ID:                 "gpt-6.2-sol",
			Name:               "GPT-6.2-Sol",
			Efforts:            []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortMax},
			DefaultEffort:      domain.EffortHigh,
			DefaultServiceTier: domain.TierUltrafast,
			ServiceTiers: []domain.ServiceTierOption{
				{Tier: domain.TierStandard, Name: "Standard"},
				{Tier: domain.TierFast, Name: "Fast"},
				{Tier: domain.TierUltrafast, Name: "Ultrafast"},
			},
		},
		{
			ID:                 "gpt-6.2-astra",
			Name:               "GPT-6.2-Astra",
			Efforts:            []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh},
			DefaultEffort:      domain.EffortMedium,
			DefaultServiceTier: domain.TierStandard,
			ServiceTiers: []domain.ServiceTierOption{
				{Tier: domain.TierStandard, Name: "Standard"},
				{Tier: domain.TierFast, Name: "Fast"},
			},
		},
	}

	// Simulate probePiRPC returning openai-codex/* models WITHOUT ServiceTiers plus an unrelated Ollama model.
	piInfo := enrichRuntimeCatalog("pi", agent.Info{
		Name:      "pi",
		Available: true,
		Models: []domain.ModelInfo{
			{ID: "openai-codex/gpt-6.2-sol", Name: "GPT-6.2-Sol (openai-codex)"},
			{ID: "openai-codex/gpt-6.2-astra", Name: "GPT-6.2-Astra (openai-codex)"},
			{ID: "ollama/glm-5.2:cloud", Name: "glm-5.2:cloud (ollama)"},
		},
	}, settings, codexModels, home, "")

	find := func(id string) (domain.ModelInfo, bool) {
		for _, m := range piInfo.Models {
			if strings.EqualFold(m.ID, id) {
				return m, true
			}
		}
		return domain.ModelInfo{}, false
	}

	sol, ok := find("openai-codex/gpt-6.2-sol")
	if !ok || !sol.SupportsServiceTier(domain.TierFast) || !sol.SupportsServiceTier(domain.TierUltrafast) || sol.DefaultServiceTier != domain.TierUltrafast {
		t.Fatalf("expected Pi openai-codex/gpt-6.2-sol enriched with fast+ultrafast tiers, got %+v", sol)
	}
	astra, ok := find("openai-codex/gpt-6.2-astra")
	if !ok || !astra.SupportsServiceTier(domain.TierFast) || astra.SupportsServiceTier(domain.TierUltrafast) {
		t.Fatalf("expected Pi openai-codex/gpt-6.2-astra enriched with fast only, got %+v", astra)
	}
	ollama, ok := find("ollama/glm-5.2:cloud")
	if !ok || len(ollama.ServiceTiers) != 0 {
		t.Fatalf("expected non-Codex Pi model to remain without ServiceTiers, got %+v", ollama)
	}
}

type staticProbeAdapter struct {
	info agent.Info
}

func (s staticProbeAdapter) Probe(context.Context) agent.Info { return s.info }
func (s staticProbeAdapter) Preview(domain.Thread, domain.RuntimeConfig) agent.LaunchPreview {
	return agent.LaunchPreview{Executable: s.info.Name}
}
func (s staticProbeAdapter) Execute(context.Context, agent.Spec, agent.Sink, <-chan agent.Control) agent.Outcome {
	return agent.Result(domain.Completed, "")
}

func TestAutoSyncLocalMagpieSyncsAcrossAllEligibleAgents(t *testing.T) {
	phase := 1
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/api/hello":
			_, _ = w.Write([]byte(`{"name":"magpie","version":"0.1.5235"}`))
		case "/v1/models":
			if phase == 1 {
				_, _ = w.Write([]byte(`{
					"object": "list",
					"data": [
						{"id":"group/smart-split","magpie_label":"智能分组 · routing group","owned_by":"yylx","reasoning":true,"reasoning_levels":["low","high","max"],"service_tiers":[{"id":"priority","name":"Fast"}]},
						{"id":"auto/claude-opus-5-5","magpie_label":"Claude Opus 5.5 · routing group","owned_by":"yylx","reasoning":true,"reasoning_levels":["low","high","max"]},
						{"id":"yylx/claude-opus-5-5","magpie_label":"Claude Opus 5.5 · 鱼鱼连线","owned_by":"yylx","reasoning":true,"native_endpoints":["/v1/messages"]},
						{"id":"codex/gpt-6.2-sol","magpie_label":"GPT-6.2-Sol · ChatGPT","owned_by":"codex","reasoning":true,"native_endpoints":["/v1/responses"],"service_tiers":[{"id":"priority","name":"Fast"},{"id":"ultrafast","name":"Ultrafast"}]}
					]
				}`))
				return
			}
			// Phase 2: remove auto/claude-opus-5-5 and add codex/gpt-6.2-astra
			_, _ = w.Write([]byte(`{
				"object": "list",
				"data": [
					{"id":"group/smart-split","magpie_label":"智能分组 v2 · routing group","owned_by":"yylx","reasoning":true,"reasoning_levels":["low","high","max"]},
					{"id":"yylx/claude-opus-5-5","magpie_label":"Claude Opus 5.5 · 鱼鱼连线","owned_by":"yylx","reasoning":true,"native_endpoints":["/v1/messages"]},
					{"id":"codex/gpt-6.2-sol","magpie_label":"GPT-6.2-Sol · ChatGPT","owned_by":"codex","reasoning":true,"native_endpoints":["/v1/responses"],"service_tiers":[{"id":"priority","name":"Fast"},{"id":"ultrafast","name":"Ultrafast"}]},
					{"id":"codex/gpt-6.2-astra","magpie_label":"GPT-6.2-Astra · ChatGPT","owned_by":"codex","reasoning":true,"native_endpoints":["/v1/responses"],"service_tiers":[{"id":"priority","name":"Fast"}]}
				]
			}`))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	dir := t.TempDir()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	db, err := store.Open(ctx, dir)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	adapters := map[string]agent.Adapter{
		"codex":  staticProbeAdapter{info: agent.Info{Name: "Codex", Available: true, Models: []domain.ModelInfo{{ID: "gpt-6.2-sol", Name: "GPT-6.2-Sol"}}}},
		"claude": staticProbeAdapter{info: agent.Info{Name: "Claude", Available: true, Models: []domain.ModelInfo{{ID: "opus", Name: "Claude Opus 5.5"}}}},
		"agy":    staticProbeAdapter{info: agent.Info{Name: "AGY", Available: true, Models: []domain.ModelInfo{{ID: "gemini-4-neon", Name: "Gemini 4 Neon"}}}},
		"pi":     staticProbeAdapter{info: agent.Info{Name: "pi", Available: true}},
		"dim":    staticProbeAdapter{info: agent.Info{Name: "DimAgent", Available: true}},
	}
	a, err := New(ctx, dir, db, adapters, cancel)
	if err != nil {
		t.Fatal(err)
	}
	a.EnableAutoMagpieSync()
	a.magpieDetector = func(ctx context.Context, homeDir string, env []string) MagpieStatus {
		return DetectLocalMagpie(ctx, homeDir, []string{"MAGPIE_ADDR=" + srv.URL})
	}

	// 1. WarmProbes automatically discovers local Magpie and syncs into Codex, Claude Code, Pi, and DimAgent.
	a.WarmProbes(ctx)
	probed := a.probeRuntimes(ctx, ProbeParams{CachedOnly: true})

	hasModel := func(models []domain.ModelInfo, id string) (domain.ModelInfo, bool) {
		for _, m := range models {
			if strings.EqualFold(m.ID, id) {
				return m, true
			}
		}
		return domain.ModelInfo{}, false
	}

	for _, rt := range []string{"codex", "claude", "pi", "dim"} {
		for _, want := range []string{"magpie/group/smart-split", "magpie/auto/claude-opus-5-5", "magpie/yylx/claude-opus-5-5", "magpie/codex/gpt-6.2-sol"} {
			if _, ok := hasModel(probed[rt].Models, want); !ok {
				t.Fatalf("expected auto-synced Magpie model %q in %s catalog, got %+v", want, rt, probed[rt].Models)
			}
		}
	}
	if _, ok := hasModel(probed["agy"].Models, "magpie/group/smart-split"); ok {
		t.Fatalf("AGY must remain unaffected by Magpie custom provider auto-sync")
	}

	// Verify service_tiers parsed from Magpie are projected to speed-capable agents (Codex & Pi) only.
	if m, ok := hasModel(probed["pi"].Models, "magpie/codex/gpt-6.2-sol"); !ok || !m.SupportsServiceTier(domain.TierFast) || !m.SupportsServiceTier(domain.TierUltrafast) {
		t.Fatalf("expected Pi Magpie Codex model to advertise fast+ultrafast, got %+v", m)
	}
	if m, ok := hasModel(probed["claude"].Models, "magpie/codex/gpt-6.2-sol"); !ok || len(m.ServiceTiers) != 0 {
		t.Fatalf("expected Claude Magpie model not to advertise speed tiers, got %+v", m)
	}

	// 2. Customize per-model toggle & agent scope, then force re-sync on phase 2:
	// user overrides must survive while removed models are pruned and new models are added.
	st := a.runtimeSettings()
	for i := range st.ModelProviders[0].Models {
		if st.ModelProviders[0].Models[i].ID == "yylx/claude-opus-5-5" {
			st.ModelProviders[0].Models[i].Enabled = false
		}
		if st.ModelProviders[0].Models[i].ID == "codex/gpt-6.2-sol" {
			st.ModelProviders[0].Models[i].Agents = []string{"pi"}
		}
	}
	if _, err := a.saveSettings(st); err != nil {
		t.Fatal(err)
	}

	phase = 2
	if !a.syncLocalMagpie(ctx, true) {
		t.Fatalf("expected phase 2 forced Magpie sync to apply catalog updates")
	}
	probed2 := a.probeRuntimes(ctx, ProbeParams{CachedOnly: true})
	if _, ok := hasModel(probed2["dim"].Models, "magpie/codex/gpt-6.2-astra"); !ok {
		t.Fatalf("expected new phase 2 Magpie model synced into DimAgent")
	}
	if _, ok := hasModel(probed2["dim"].Models, "magpie/auto/claude-opus-5-5"); ok {
		t.Fatalf("expected removed Magpie model pruned from DimAgent")
	}
	if _, ok := hasModel(probed2["claude"].Models, "magpie/yylx/claude-opus-5-5"); ok {
		t.Fatalf("expected user-disabled model to remain disabled after auto-sync")
	}
	if _, ok := hasModel(probed2["codex"].Models, "magpie/codex/gpt-6.2-sol"); ok {
		t.Fatalf("expected user per-model agent scope (pi-only) preserved after auto-sync")
	}
	if _, ok := hasModel(probed2["pi"].Models, "magpie/codex/gpt-6.2-sol"); !ok {
		t.Fatalf("expected pi-only scoped model to remain in Pi after auto-sync")
	}

	// 3. Respect explicit user opt-out (removing local Magpie sets AutoSyncLocalMagpie=false).
	off := false
	optOut := a.runtimeSettings()
	optOut.ModelProviders = nil
	optOut.AutoSyncLocalMagpie = &off
	if _, err := a.saveSettings(optOut); err != nil {
		t.Fatal(err)
	}
	if a.syncLocalMagpie(ctx, true) {
		t.Fatalf("expected auto-sync to respect explicit AutoSyncLocalMagpie=false opt-out")
	}
	if len(a.runtimeSettings().ModelProviders) != 0 {
		t.Fatalf("expected ModelProviders to remain empty after opt-out")
	}
}

func TestFetchProviderModelsExtractsRichCapabilities(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{
			"object": "list",
			"data": [
				{
					"id": "openrouter/vision-coder",
					"name": "Vision Coder",
					"context_length": 256000,
					"supported_parameters": ["tools", "reasoning"],
					"architecture": {"input_modalities": ["text", "image"]},
					"top_provider": {"max_completion_tokens": 32768}
				},
				{
					"id": "relay/text-only-basic",
					"name": "Text Only Basic",
					"context_window": 64000,
					"max_output_tokens": 4096,
					"capabilities": {"vision": false, "reasoning": false, "tools": false}
				}
			]
		}`))
	}))
	defer srv.Close()

	res := FetchProviderModels(context.Background(), FetchProviderModelsParams{
		API:     domain.ProviderAPIOpenAICompletions,
		BaseURL: srv.URL,
		APIKey:  "sk-test",
	})
	if res.Error != "" || len(res.Models) != 2 {
		t.Fatalf("unexpected fetch result: %+v", res)
	}
	byID := map[string]domain.CustomModelEntry{}
	for _, m := range res.Models {
		byID[m.ID] = m
	}

	vc := byID["openrouter/vision-coder"]
	if !vc.Reasoning || !vc.InputImages || !vc.SupportsToolCalling() || vc.ContextWindow != 256_000 || vc.MaxTokens != 32_768 {
		t.Fatalf("expected full capabilities extracted for openrouter/vision-coder, got %+v", vc)
	}
	tb := byID["relay/text-only-basic"]
	if tb.Reasoning || tb.InputImages || tb.SupportsToolCalling() || tb.ContextWindow != 64_000 || tb.MaxTokens != 4_096 {
		t.Fatalf("expected explicit false capabilities respected for relay/text-only-basic, got %+v", tb)
	}
}

func TestFetchProviderModelsOpenCodeGoSchema(t *testing.T) {
	var gotPath string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotPath = r.URL.Path
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{
			"object": "list",
			"data": [
				{
					"id": "minimax-m4",
					"object": "model",
					"owned_by": "opencode",
					"name": "MiniMax M4",
					"type": "chat",
					"modalities": {"input": ["text", "image/jpeg", "image/png"], "output": ["text"]},
					"capabilities": {
						"tools": {"supported": true},
						"reasoning": {"supported": true, "effort": ["low", "medium", "high", "xhigh", "max"]}
					},
					"limit": {"context": 1000000, "output": 262144},
					"api": {"chat-completions": {}, "messages": {}},
					"recommended_api": "chat-completions"
				},
				{
					"id": "claude-haiku-5-5",
					"object": "model",
					"owned_by": "opencode",
					"name": "Claude Haiku 5.5",
					"type": "chat",
					"modalities": {"input": ["text", "image/png"], "output": ["text"]},
					"capabilities": {
						"tools": {"supported": true},
						"reasoning": {"supported": true, "effort": ["low", "high", "max"]}
					},
					"limit": {"context": 1000000, "output": 128000},
					"api": {"messages": {}},
					"recommended_api": "messages"
				},
				{
					"id": "jev-1.14",
					"object": "model",
					"owned_by": "opencode",
					"name": "Jev 1.14",
					"type": "decision",
					"limit": {"context": 64000}
				},
				{
					"id": "text-embedding-3-small",
					"object": "model",
					"owned_by": "opencode",
					"name": "text-embedding-3-small",
					"type": "embedding",
					"limit": {"context": 8192, "output": 0}
				}
			]
		}`))
	}))
	defer srv.Close()

	res := FetchProviderModels(context.Background(), FetchProviderModelsParams{
		API:     domain.ProviderAPIMulti,
		BaseURL: srv.URL + "/inference/go",
		APIKey:  "oc_sk_test",
	})
	if res.Error != "" {
		t.Fatalf("expected OpenCode Go schema to parse cleanly, got err=%q", res.Error)
	}
	if gotPath != "/inference/go/v1/models" {
		t.Fatalf("expected OpenCode Go model fetch path /inference/go/v1/models, got %q", gotPath)
	}
	if len(res.Models) != 2 {
		t.Fatalf("expected decision and embedding models excluded leaving 2 chat models, got %d: %+v", len(res.Models), res.Models)
	}
	byID := map[string]domain.CustomModelEntry{}
	for _, m := range res.Models {
		byID[m.ID] = m
	}
	m4 := byID["minimax-m4"]
	if !m4.Reasoning || len(m4.Efforts) != 5 || !m4.InputImages || !m4.SupportsToolCalling() || m4.ContextWindow != 1_000_000 || m4.MaxTokens != 262_144 {
		t.Fatalf("unexpected minimax-m4 parsed entry: %+v", m4)
	}
	if pref, ok := m4.PreferredNativeAPI(); !ok || pref != domain.ProviderAPIOpenAICompletions || len(m4.NativeEndpoints) != 2 {
		t.Fatalf("expected minimax-m4 native endpoints [chat-completions, messages], got pref=%q eps=%v", pref, m4.NativeEndpoints)
	}
	haiku := byID["claude-haiku-5-5"]
	if pref, ok := haiku.PreferredNativeAPI(); !ok || pref != domain.ProviderAPIAnthropic {
		t.Fatalf("expected claude-haiku-5-5 native protocol anthropic-messages, got pref=%q eps=%v", pref, haiku.NativeEndpoints)
	}
}

func TestEnrichRuntimeCatalogHidesUnloggedInNativeModels(t *testing.T) {
	home := t.TempDir()
	data := t.TempDir()

	// 1. Unlogged-in Claude Code with stale/static native models + 1 custom Anthropic provider:
	//    native aliases MUST be stripped, while custom provider models remain attached.
	settings := domain.RuntimeSettings{
		ModelProviders: []domain.CustomModelProvider{
			{
				ID:      "anthropic-proxy",
				Name:    "Anthropic Proxy",
				API:     domain.ProviderAPIAnthropic,
				BaseURL: "https://proxy.example.com",
				APIKey:  "sk-proxy",
				Enabled: true,
				Agents:  []string{"claude"},
				Models: []domain.CustomModelEntry{
					{ID: "claude-sonnet-4-6", Name: "Claude Sonnet 4.6", Enabled: true},
				},
			},
		},
	}
	unloggedClaude := agent.Info{
		Name:      "Claude Code",
		Available: true,
		Account:   &agent.AccountInfo{LoggedIn: false, AuthMethod: "none"},
		Models: []domain.ModelInfo{
			{ID: "opus", Name: "Claude Opus"},
			{ID: "sonnet", Name: "Claude Sonnet"},
			{ID: "haiku", Name: "Claude Haiku"},
		},
	}
	gotClaude := enrichRuntimeCatalog("claude", unloggedClaude, settings, nil, home, data)
	if len(gotClaude.Models) != 1 || gotClaude.Models[0].CustomProviderID != "anthropic-proxy" {
		t.Fatalf("expected unlogged-in Claude native models stripped while keeping custom provider, got %+v", gotClaude.Models)
	}

	// 2. Unlogged-in Claude Code with NO custom providers -> 0 models!
	gotClaudeEmpty := enrichRuntimeCatalog("claude", unloggedClaude, domain.RuntimeSettings{}, nil, home, data)
	if len(gotClaudeEmpty.Models) != 0 {
		t.Fatalf("expected unlogged-in Claude with no custom providers to have 0 models, got %+v", gotClaudeEmpty.Models)
	}

	// 3. Unlogged-in AGY (not custom-provider-eligible) -> 0 models!
	unloggedAGY := agent.Info{
		Name:      "AGY",
		Available: true,
		Account:   &agent.AccountInfo{LoggedIn: false},
		Models: []domain.ModelInfo{
			{ID: "gemini-4-neon", Name: "Gemini 4 Neon"},
		},
	}
	gotAGY := enrichRuntimeCatalog("agy", unloggedAGY, settings, nil, home, data)
	if len(gotAGY.Models) != 0 {
		t.Fatalf("expected unlogged-in AGY to have 0 models, got %+v", gotAGY.Models)
	}

	// 4. Signed-in Claude Code & AGY keep their native models intact!
	loggedClaude := unloggedClaude
	loggedClaude.Account = &agent.AccountInfo{LoggedIn: true, AuthMethod: "oauth", Plan: "Max"}
	gotLoggedClaude := enrichRuntimeCatalog("claude", loggedClaude, domain.RuntimeSettings{}, nil, home, data)
	if len(gotLoggedClaude.Models) != 3 {
		t.Fatalf("expected logged-in Claude to keep all 3 native models, got %+v", gotLoggedClaude.Models)
	}
	loggedAGY := unloggedAGY
	loggedAGY.Account = &agent.AccountInfo{LoggedIn: true, AuthMethod: "google"}
	gotLoggedAGY := enrichRuntimeCatalog("agy", loggedAGY, settings, nil, home, data)
	if len(gotLoggedAGY.Models) != 1 {
		t.Fatalf("expected logged-in AGY to keep its native model, got %+v", gotLoggedAGY.Models)
	}

	// 5. Custom endpoint / Auth Token / API Key CLI accounts MUST NOT expose native OAuth models
	//    (explicitly configured Kephal custom providers remain intact).
	nonOAuthCases := []struct {
		name string
		acc  *agent.AccountInfo
	}{
		{name: "auth_token_custom_endpoint", acc: &agent.AccountInfo{LoggedIn: true, AuthMethod: "auth_token", Endpoint: "http://127.0.0.1:3425"}},
		{name: "oauth_with_custom_endpoint", acc: &agent.AccountInfo{LoggedIn: true, AuthMethod: "oauth_token", Endpoint: "http://127.0.0.1:3425"}},
		{name: "api_key_only", acc: &agent.AccountInfo{LoggedIn: true, AuthMethod: "api_key"}},
	}
	for _, tc := range nonOAuthCases {
		cl := unloggedClaude
		cl.Account = tc.acc
		gotEmpty := enrichRuntimeCatalog("claude", cl, domain.RuntimeSettings{}, nil, home, data)
		if len(gotEmpty.Models) != 0 {
			t.Fatalf("%s: expected 0 native models when not official OAuth, got %+v", tc.name, gotEmpty.Models)
		}
		gotWithProv := enrichRuntimeCatalog("claude", cl, settings, nil, home, data)
		if len(gotWithProv.Models) != 1 || gotWithProv.Models[0].CustomProviderID != "anthropic-proxy" {
			t.Fatalf("%s: expected only configured custom provider model, got %+v", tc.name, gotWithProv.Models)
		}
	}

	// 6. Codex with API key only (no ChatGPT OAuth) strips native Codex models and does not bridge to Pi/Dim.
	codexAPIKey := agent.Info{
		Name:      "Codex",
		Available: true,
		Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "api_key"},
		Models:    []domain.ModelInfo{{ID: "gpt-6.2-sol", Name: "GPT-6.2-Sol"}},
	}
	if gotCodex := enrichRuntimeCatalog("codex", codexAPIKey, domain.RuntimeSettings{}, nil, home, data); len(gotCodex.Models) != 0 {
		t.Fatalf("expected API-key-only Codex native models stripped, got %+v", gotCodex.Models)
	}
	apiHome := t.TempDir()
	t.Setenv("CODEX_HOME", filepath.Join(apiHome, ".codex"))
	_ = os.MkdirAll(filepath.Join(apiHome, ".codex"), 0o700)
	_ = os.WriteFile(filepath.Join(apiHome, ".codex", "auth.json"), []byte(`{"OPENAI_API_KEY":"sk-only"}`), 0o600)
	gotPiNoBridge := enrichRuntimeCatalog("pi", agent.Info{Name: "Pi", Available: true}, domain.DefaultRuntimeSettings(), codexAPIKey.Models, apiHome, data)
	if len(gotPiNoBridge.Models) != 0 {
		t.Fatalf("expected API-key-only Codex not to bridge into Pi, got %+v", gotPiNoBridge.Models)
	}
}

func TestEnrichRuntimeCatalogBridgesCodexToDimAndPreservesDimOAuth(t *testing.T) {
	home := t.TempDir()
	data := t.TempDir()
	codexDir := filepath.Join(home, ".codex")
	if err := os.MkdirAll(codexDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(codexDir, "auth.json"),
		[]byte(`{"auth_mode":"chatgpt","tokens":{"access_token":"tok_codex","refresh_token":"rt_codex","account_id":"acct_1"}}`), 0o600); err != nil {
		t.Fatal(err)
	}

	settings := domain.DefaultRuntimeSettings()
	codexModels := []domain.ModelInfo{
		{ID: "gpt-6.2-sol", Name: "GPT-6.2-Sol"},
	}
	hasModel := func(models []domain.ModelInfo, id string) bool {
		for _, m := range models {
			if m.ID == id {
				return true
			}
		}
		return false
	}

	// 1. Unlogged-in DimAgent strips stale Dim native models, still receives bridged openai-codex/*
	//    models, and does NOT falsely adopt Codex's codex_bridge Account identity.
	unloggedDim := agent.Info{
		Name:      "DimAgent",
		Available: true,
		Account:   &agent.AccountInfo{LoggedIn: false},
		Models: []domain.ModelInfo{
			{ID: "dim/dim-pro-1", Name: "Dim Pro 1"},
		},
	}
	gotUnlogged := enrichRuntimeCatalog("dim", unloggedDim, settings, codexModels, home, data)
	if hasModel(gotUnlogged.Models, "dim/dim-pro-1") {
		t.Fatalf("expected unlogged-in DimAgent stale native model stripped, got %+v", gotUnlogged.Models)
	}
	if !hasModel(gotUnlogged.Models, "openai-codex/gpt-6.2-sol") {
		t.Fatalf("expected DimAgent to receive bridged openai-codex/gpt-6.2-sol, got %+v", gotUnlogged.Models)
	}
	if gotUnlogged.Account != nil && gotUnlogged.Account.LoggedIn {
		t.Fatalf("expected unlogged-in DimAgent account to remain signed out (not impersonate codex_bridge), got %+v", gotUnlogged.Account)
	}

	// 2. Logged-in DimAgent OAuth preserves its own Dim OAuth account, keeps Dim native models,
	//    AND also receives bridged openai-codex/* models!
	loggedDim := agent.Info{
		Name:      "DimAgent",
		Available: true,
		Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "oauth", Email: "alice@dim.ai", Plan: "Pro"},
		Models: []domain.ModelInfo{
			{ID: "dim/dim-pro-1", Name: "Dim Pro 1"},
		},
	}
	gotLogged := enrichRuntimeCatalog("dim", loggedDim, settings, codexModels, home, data)
	if gotLogged.Account == nil || !gotLogged.Account.LoggedIn || gotLogged.Account.AuthMethod != "oauth" || gotLogged.Account.Email != "alice@dim.ai" || gotLogged.Account.Plan != "Pro" {
		t.Fatalf("expected DimAgent own OAuth account preserved intact, got %+v", gotLogged.Account)
	}
	if !hasModel(gotLogged.Models, "dim/dim-pro-1") || !hasModel(gotLogged.Models, "openai-codex/gpt-6.2-sol") {
		t.Fatalf("expected logged-in DimAgent to include both dim/dim-pro-1 and openai-codex/gpt-6.2-sol, got %+v", gotLogged.Models)
	}
}
