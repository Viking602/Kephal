package runtime

import (
	"encoding/base64"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

func makeTestJWT(t *testing.T, claims map[string]any) string {
	t.Helper()
	hdr := base64.RawURLEncoding.EncodeToString([]byte(`{"alg":"RS256","typ":"JWT"}`))
	body, err := json.Marshal(claims)
	if err != nil {
		t.Fatal(err)
	}
	pay := base64.RawURLEncoding.EncodeToString(body)
	return hdr + "." + pay + ".sig"
}

func TestReadCodexHostAuthAndStagePiBridge(t *testing.T) {
	home := t.TempDir()
	staged := t.TempDir()

	// Seed read-only host ~/.codex/auth.json with ChatGPT OAuth tokens + JWT claims.
	expSec := time.Now().Add(2 * time.Hour).Unix()
	idJWT := makeTestJWT(t, map[string]any{
		"email": "dev@example.com",
		"exp":   expSec,
		"https://api.openai.com/auth": map[string]any{
			"chatgpt_account_id": "acct_jwt_123",
			"chatgpt_plan_type":  "plus",
		},
	})
	accJWT := makeTestJWT(t, map[string]any{
		"exp": expSec,
		"https://api.openai.com/auth": map[string]any{
			"chatgpt_account_id": "acct_jwt_123",
		},
	})
	codexDir := filepath.Join(home, ".codex")
	if err := os.MkdirAll(codexDir, 0o700); err != nil {
		t.Fatal(err)
	}
	codexAuthPath := filepath.Join(codexDir, "auth.json")
	codexRaw := `{"auth_mode":"chatgpt","tokens":{"id_token":"` + idJWT + `","access_token":"` + accJWT + `","refresh_token":"rt_codex_xyz"}}`
	if err := os.WriteFile(codexAuthPath, []byte(codexRaw), 0o600); err != nil {
		t.Fatal(err)
	}

	// Seed read-only host ~/.pi/agent/auth.json with a Google key (kept) and an Anthropic key (stripped)
	// to verify host preservation, non-mutation, and Anthropic exclusion.
	hostPiDir := filepath.Join(home, ".pi", "agent")
	if err := os.MkdirAll(hostPiDir, 0o700); err != nil {
		t.Fatal(err)
	}
	hostPiAuthPath := filepath.Join(hostPiDir, "auth.json")
	hostPiAuthOrig := `{"google":{"type":"api_key","key":"AIza-host"},"anthropic":{"type":"api_key","key":"sk-ant-host"}}`
	if err := os.WriteFile(hostPiAuthPath, []byte(hostPiAuthOrig), 0o600); err != nil {
		t.Fatal(err)
	}

	// 1. Verify ReadCodexHostAuth extracts OAuth, accountId, expires, email, plan.
	auth := ReadCodexHostAuth(home, []string{"HOME=" + home, "USERPROFILE=" + home})
	if !auth.HasOAuth || auth.AccessToken != accJWT || auth.RefreshToken != "rt_codex_xyz" {
		t.Fatalf("unexpected parsed Codex OAuth: %+v", auth)
	}
	if auth.AccountID != "acct_jwt_123" || auth.Email != "dev@example.com" || auth.Plan != "Plus" {
		t.Fatalf("unexpected JWT claims: %+v", auth)
	}
	if auth.ExpiresMs != expSec*1000 {
		t.Fatalf("expected expires %d, got %d", expSec*1000, auth.ExpiresMs)
	}

	// 2. Verify StagePiAuthAndModels bridges Codex auth + Codex models + custom Pi provider into staged dir ONLY.
	codexModels := []domain.ModelInfo{
		{
			ID:            "gpt-5.4",
			Name:          "GPT-5.4",
			Description:   "Latest Codex model",
			Efforts:       []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh},
			DefaultEffort: domain.EffortMedium,
			ContextWindow: &domain.ContextWindowInfo{Default: 400_000, Max: 400_000},
		},
		// Custom Codex model with slash must NOT be re-bridged under openai-codex.
		{ID: "deepseek/deepseek-chat", Name: "DeepSeek V3"},
	}
	customProviders := []domain.CustomModelProvider{
		{
			ID:      "deepseek",
			Name:    "DeepSeek",
			API:     domain.ProviderAPIOpenAICompletions,
			BaseURL: "https://api.deepseek.com/v1",
			APIKey:  "$TEST_DS_KEY",
			Enabled: true,
			Agents:  []string{"pi", "codex"},
			Models: []domain.CustomModelEntry{
				{ID: "deepseek-chat", Name: "DeepSeek V3", Enabled: true, ContextWindow: 128_000},
				{ID: "codex-only-model", Name: "Codex Only", Enabled: true, Agents: []string{"codex"}},
			},
		},
	}

	env := []string{"HOME=" + home, "USERPROFILE=" + home, "TEST_DS_KEY=sk-ds-resolved"}
	if err := StagePiAuthAndModels(staged, home, env, true, codexModels, customProviders); err != nil {
		t.Fatalf("StagePiAuthAndModels failed: %v", err)
	}

	// Check staged auth.json preserves both host google & anthropic keys and bridges openai-codex OAuth.
	stagedAuthRaw, err := os.ReadFile(filepath.Join(staged, "auth.json"))
	if err != nil {
		t.Fatalf("read staged auth.json: %v", err)
	}
	var stagedAuth map[string]map[string]any
	if err := json.Unmarshal(stagedAuthRaw, &stagedAuth); err != nil {
		t.Fatalf("parse staged auth.json: %v", err)
	}
	if stagedAuth["google"]["key"] != "AIza-host" {
		t.Fatalf("host google key lost: %+v", stagedAuth["google"])
	}
	if stagedAuth["anthropic"]["key"] != "sk-ant-host" {
		t.Fatalf("expected host anthropic key preserved in staged Pi auth.json: %+v", stagedAuth)
	}
	codexCred := stagedAuth["openai-codex"]
	if codexCred["type"] != "oauth" || codexCred["access"] != accJWT || codexCred["refresh"] != "rt_codex_xyz" || codexCred["accountId"] != "acct_jwt_123" {
		t.Fatalf("unexpected bridged openai-codex auth entry: %+v", codexCred)
	}

	// Check staged models.json contains openai-codex (gpt-5.4 only, not deepseek/deepseek-chat) AND deepseek (deepseek-chat only, not codex-only-model).
	stagedModelsRaw, err := os.ReadFile(filepath.Join(staged, "models.json"))
	if err != nil {
		t.Fatalf("read staged models.json: %v", err)
	}
	var stagedModels struct {
		Providers map[string]struct {
			BaseURL string           `json:"baseUrl"`
			API     string           `json:"api"`
			APIKey  string           `json:"apiKey"`
			Models  []map[string]any `json:"models"`
		} `json:"providers"`
	}
	if err := json.Unmarshal(stagedModelsRaw, &stagedModels); err != nil {
		t.Fatalf("parse staged models.json: %v", err)
	}
	ocProv, ok := stagedModels.Providers["openai-codex"]
	if !ok || ocProv.API != "openai-codex-responses" || !strings.Contains(ocProv.BaseURL, "chatgpt.com/backend-api") {
		t.Fatalf("unexpected bridged openai-codex provider: %+v", ocProv)
	}
	if len(ocProv.Models) != 1 || ocProv.Models[0]["id"] != "gpt-5.4" {
		t.Fatalf("expected only native gpt-5.4 under openai-codex, got %+v", ocProv.Models)
	}
	dsProv, ok := stagedModels.Providers["deepseek"]
	if !ok || dsProv.API != "openai-completions" || dsProv.APIKey != "sk-ds-resolved" {
		t.Fatalf("unexpected deepseek provider in Pi models.json: %+v", dsProv)
	}
	if len(dsProv.Models) != 1 || dsProv.Models[0]["id"] != "deepseek-chat" {
		t.Fatalf("expected only pi-eligible deepseek-chat under deepseek, got %+v", dsProv.Models)
	}

	// CRITICAL ZERO-INTRUSION CHECK: host ~/.pi/agent/auth.json and ~/.codex/auth.json must be byte-for-byte untouched!
	gotHostPi, _ := os.ReadFile(hostPiAuthPath)
	if string(gotHostPi) != hostPiAuthOrig {
		t.Fatalf("host ~/.pi/agent/auth.json was mutated!")
	}
	gotHostCodex, _ := os.ReadFile(codexAuthPath)
	if string(gotHostCodex) != codexRaw {
		t.Fatalf("host ~/.codex/auth.json was mutated!")
	}
	if _, err := os.Stat(filepath.Join(hostPiDir, "models.json")); !os.IsNotExist(err) {
		t.Fatalf("host ~/.pi/agent/models.json should not have been created")
	}
}

func TestStagePiAuthAndModelsWithProxyUsesPlaceholderJWT(t *testing.T) {
	home := t.TempDir()
	staged := t.TempDir()

	codexDir := filepath.Join(home, ".codex")
	if err := os.MkdirAll(codexDir, 0o700); err != nil {
		t.Fatal(err)
	}
	accJWT := makeTestJWT(t, map[string]any{
		"exp": time.Now().Add(time.Hour).Unix(),
		"https://api.openai.com/auth": map[string]any{
			"chatgpt_account_id": "acct_proxy_99",
		},
	})
	if err := os.WriteFile(filepath.Join(codexDir, "auth.json"),
		[]byte(`{"auth_mode":"chatgpt","tokens":{"access_token":"`+accJWT+`","refresh_token":"rt_real_secret"}}`), 0o600); err != nil {
		t.Fatal(err)
	}

	env := []string{"HOME=" + home, "USERPROFILE=" + home}
	err := StagePiAuthAndModelsWithProxy(
		staged,
		home,
		env,
		true,
		[]domain.ModelInfo{{ID: "gpt-5.4", Name: "GPT-5.4"}},
		nil,
		PiProxyOptions{
			CodexProxyURL: "http://127.0.0.1:43210/_kephal/pi-codex",
			ProxyToken:    "vtx_proxy_tok_123",
		},
	)
	if err != nil {
		t.Fatalf("StagePiAuthAndModelsWithProxy failed: %v", err)
	}

	authRaw, err := os.ReadFile(filepath.Join(staged, "auth.json"))
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(authRaw), accJWT) || strings.Contains(string(authRaw), "rt_real_secret") {
		t.Fatalf("real host OAuth tokens must NOT be written into staged Pi auth.json when proxy is active:\n%s", authRaw)
	}
	var authMap map[string]map[string]any
	if err := json.Unmarshal(authRaw, &authMap); err != nil {
		t.Fatal(err)
	}
	oc := authMap["openai-codex"]
	if oc["accountId"] != "acct_proxy_99" || oc["refresh"] != "kephal-proxy-managed" {
		t.Fatalf("unexpected placeholder openai-codex auth entry: %+v", oc)
	}
	claims := parseOpenAIJWTClaims(oc["access"].(string))
	if claims.AccountID != "acct_proxy_99" {
		t.Fatalf("expected placeholder JWT to carry chatgpt_account_id=acct_proxy_99, got %+v", claims)
	}

	modelsRaw, err := os.ReadFile(filepath.Join(staged, "models.json"))
	if err != nil {
		t.Fatal(err)
	}
	var modelsDoc struct {
		Providers map[string]struct {
			BaseURL string            `json:"baseUrl"`
			Headers map[string]string `json:"headers"`
		} `json:"providers"`
	}
	if err := json.Unmarshal(modelsRaw, &modelsDoc); err != nil {
		t.Fatal(err)
	}
	ocProv := modelsDoc.Providers["openai-codex"]
	if ocProv.BaseURL != "http://127.0.0.1:43210/_kephal/pi-codex" || ocProv.Headers["X-Kephal-Proxy-Token"] != "vtx_proxy_tok_123" {
		t.Fatalf("expected openai-codex routed via local loopback proxy, got %+v", ocProv)
	}
}

func TestStagePiAuthAndModelsOpenCodeGoOAuthProxy(t *testing.T) {
	home := t.TempDir()
	staged := t.TempDir()
	providers := []domain.CustomModelProvider{
		(domain.CustomModelProvider{
			ID:       "opencode-go",
			Name:     "OpenCode Go",
			API:      domain.ProviderAPIMulti,
			BaseURL:  "https://opencode.ai/inference/go",
			AuthMode: domain.ProviderAuthOAuth,
			Enabled:  true,
			Agents:   []string{"pi"},
			Models: []domain.CustomModelEntry{
				{ID: "kimi-k3.1-pro", Name: "Kimi K3.1 Pro", Enabled: true, NativeEndpoints: []string{"/v1/chat/completions"}},
				{ID: "claude-haiku-5-5", Name: "Claude Haiku 5.5", Enabled: true, NativeEndpoints: []string{"/v1/messages"}},
				{ID: "gpt-6-luna", Name: "GPT-6 Luna", Enabled: true, NativeEndpoints: []string{"/v1/responses"}},
			},
		}).Clone(),
	}
	err := StagePiAuthAndModelsWithProxy(
		staged, home, nil, false, nil, providers,
		PiProxyOptions{
			BaseURL:       "http://127.0.0.1:54321",
			CodexProxyURL: "http://127.0.0.1:54321/_kephal/pi-codex",
			ProxyToken:    "tok_pi_oauth_1",
		},
	)
	if err != nil {
		t.Fatalf("StagePiAuthAndModelsWithProxy failed: %v", err)
	}
	raw, err := os.ReadFile(filepath.Join(staged, "models.json"))
	if err != nil {
		t.Fatal(err)
	}
	var doc struct {
		Providers map[string]struct {
			BaseURL string            `json:"baseUrl"`
			API     string            `json:"api"`
			APIKey  string            `json:"apiKey"`
			Headers map[string]string `json:"headers"`
			Models  []struct {
				ID      string `json:"id"`
				API     string `json:"api"`
				BaseURL string `json:"baseUrl"`
			} `json:"models"`
		} `json:"providers"`
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatal(err)
	}
	p := doc.Providers["opencode-go"]
	if p.BaseURL != "http://127.0.0.1:54321/_kephal/provider/opencode-go/openai-responses" {
		t.Fatalf("unexpected Pi provider baseUrl: %+v", p)
	}
	if p.APIKey != "tok_pi_oauth_1" || p.Headers["X-Kephal-Proxy-Token"] != "tok_pi_oauth_1" {
		t.Fatalf("expected Pi OAuth provider to use proxy token, got %+v", p)
	}
	byID := map[string]struct{ api, url string }{}
	for _, m := range p.Models {
		byID[m.ID] = struct{ api, url string }{m.API, m.BaseURL}
	}
	if byID["kimi-k3.1-pro"].api != "openai-completions" || byID["kimi-k3.1-pro"].url != "http://127.0.0.1:54321/_kephal/provider/opencode-go/openai-completions" {
		t.Fatalf("expected kimi-k3.1-pro routed via openai-completions proxy, got %+v", byID["kimi-k3.1-pro"])
	}
	if byID["claude-haiku-5-5"].api != "anthropic-messages" || byID["claude-haiku-5-5"].url != "http://127.0.0.1:54321/_kephal/provider/opencode-go/anthropic-messages" {
		t.Fatalf("expected claude-haiku-5-5 routed via anthropic-messages proxy, got %+v", byID["claude-haiku-5-5"])
	}
}

func TestStagePiAuthAndModelsMagpieProvider(t *testing.T) {
	home := t.TempDir()
	staged := t.TempDir()
	providers := []domain.CustomModelProvider{
		{
			ID:      "magpie",
			Name:    "Magpie (Local Gateway)",
			API:     domain.ProviderAPIMagpie,
			BaseURL: "http://127.0.0.1:3425",
			Enabled: true,
			Models: []domain.CustomModelEntry{
				{ID: "deepseek/deepseek-v4-pro", Name: "DeepSeek V4 Pro", Enabled: true, Reasoning: true},
				{ID: "group/daily-coding", Name: "Daily Coding", Enabled: true, Reasoning: true, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortHigh, domain.EffortXHigh}},
				{ID: "claude/claude-opus-4-6", Name: "Claude Opus 4.6", Enabled: true, Reasoning: true, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortHigh, domain.EffortMax}, NativeEndpoints: []string{"/v1/messages"}},
			},
		},
		{
			ID:      "zhipu",
			Name:    "Zhipu GLM",
			API:     domain.ProviderAPIAnthropic,
			BaseURL: "https://open.bigmodel.cn/api/anthropic/v1",
			APIKey:  "sk-zhipu-test",
			Enabled: true,
			Agents:  []string{"claude", "pi", "dim"},
			Models: []domain.CustomModelEntry{
				{ID: "glm-4.7", Name: "GLM-4.7", Enabled: true, Reasoning: true, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortMax}},
			},
		},
	}
	if err := StagePiAuthAndModels(staged, home, nil, false, nil, providers); err != nil {
		t.Fatalf("StagePiAuthAndModels failed: %v", err)
	}
	modelsRaw, err := os.ReadFile(filepath.Join(staged, "models.json"))
	if err != nil {
		t.Fatal(err)
	}
	var doc struct {
		Providers map[string]struct {
			BaseURL string `json:"baseUrl"`
			API     string `json:"api"`
			APIKey  string `json:"apiKey"`
			Models  []struct {
				ID               string            `json:"id"`
				API              string            `json:"api"`
				BaseURL          string            `json:"baseUrl"`
				ThinkingLevelMap map[string]string `json:"thinkingLevelMap"`
				Compat           map[string]any    `json:"compat"`
			} `json:"models"`
		} `json:"providers"`
	}
	if err := json.Unmarshal(modelsRaw, &doc); err != nil {
		t.Fatal(err)
	}
	mp, ok := doc.Providers["magpie"]
	if !ok {
		t.Fatalf("expected magpie provider in staged models.json: %s", modelsRaw)
	}
	if mp.BaseURL != "http://127.0.0.1:3425/v1" || mp.API != string(domain.ProviderAPIOpenAIResponses) || mp.APIKey != "magpie-pi" {
		t.Fatalf("unexpected magpie staged Pi config: %+v", mp)
	}
	if len(mp.Models) != 3 || mp.Models[0].ID != "deepseek/deepseek-v4-pro" || mp.Models[1].ID != "group/daily-coding" || mp.Models[2].ID != "claude/claude-opus-4-6" {
		t.Fatalf("unexpected magpie models in staged Pi models.json: %+v", mp.Models)
	}
	if mp.Models[1].ThinkingLevelMap["xhigh"] != "xhigh" || mp.Models[1].Compat["supportsStrictMode"] != true {
		t.Fatalf("expected xhigh thinkingLevelMap and strict compat on Responses model: %+v", mp.Models[1])
	}
	if mp.Models[2].API != string(domain.ProviderAPIAnthropic) || mp.Models[2].BaseURL != "http://127.0.0.1:3425" || mp.Models[2].ThinkingLevelMap["max"] != "max" {
		t.Fatalf("expected Anthropic-native Magpie model override in Pi models.json: %+v", mp.Models[2])
	}

	// Custom Anthropic provider is materialized cleanly for Pi with /v1 stripped for @anthropic-ai/sdk.
	zp, ok := doc.Providers["zhipu"]
	if !ok {
		t.Fatalf("expected zhipu Anthropic provider in staged Pi models.json: %s", modelsRaw)
	}
	if zp.API != string(domain.ProviderAPIAnthropic) || zp.BaseURL != "https://open.bigmodel.cn/api/anthropic" || zp.APIKey != "sk-zhipu-test" {
		t.Fatalf("unexpected zhipu staged Pi Anthropic config: %+v", zp)
	}
	if len(zp.Models) != 1 || zp.Models[0].ID != "glm-4.7" || zp.Models[0].ThinkingLevelMap["max"] != "max" {
		t.Fatalf("unexpected zhipu staged Pi models: %+v", zp.Models)
	}
}

func TestCodexModelsCacheAndPiBridgePreserveServiceTiers(t *testing.T) {
	raw := []byte(`{
		"models": [
			{
				"slug": "gpt-6.2-sol",
				"display_name": "GPT-6.2-Sol",
				"visibility": "list",
				"context_window": 400000,
				"default_service_tier": "ultrafast",
				"service_tiers": [
					{"id": "priority", "name": "Fast", "description": "2x speed"},
					{"id": "ultrafast", "name": "Ultrafast", "description": "Fastest available"}
				]
			},
			{
				"slug": "gpt-6.2-astra",
				"display_name": "GPT-6.2-Astra",
				"visibility": "list",
				"service_tiers": [
					{"id": "priority", "name": "Fast"}
				]
			}
		]
	}`)
	cached := parseCodexModelsCacheJSON(raw)
	if len(cached) != 2 {
		t.Fatalf("expected 2 cached models, got %d", len(cached))
	}
	if !cached[0].SupportsServiceTier(domain.TierFast) || !cached[0].SupportsServiceTier(domain.TierUltrafast) || cached[0].DefaultServiceTier != domain.TierUltrafast {
		t.Fatalf("expected gpt-6.2-sol cache entry to preserve fast+ultrafast tiers, got %+v", cached[0])
	}
	bridged := CodexModelsForPiBridge(cached, CodexHostAuth{HasOAuth: true, AccessToken: "tok"})
	if len(bridged) != 2 {
		t.Fatalf("expected 2 bridged Pi models, got %d", len(bridged))
	}
	if bridged[0].ID != "openai-codex/gpt-6.2-sol" || !bridged[0].SupportsServiceTier(domain.TierFast) || !bridged[0].SupportsServiceTier(domain.TierUltrafast) || bridged[0].DefaultServiceTier != domain.TierUltrafast {
		t.Fatalf("expected bridged openai-codex/gpt-6.2-sol to preserve ServiceTiers, got %+v", bridged[0])
	}
	if bridged[1].ID != "openai-codex/gpt-6.2-astra" || !bridged[1].SupportsServiceTier(domain.TierFast) || bridged[1].SupportsServiceTier(domain.TierUltrafast) {
		t.Fatalf("expected bridged openai-codex/gpt-6.2-astra to support fast only, got %+v", bridged[1])
	}
}
