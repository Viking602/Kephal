package runtime

import (
	"encoding/base64"
	"errors"
	"os"
	"path/filepath"
	goruntime "runtime"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

// CodexHostAuth holds read-only credentials discovered from ~/.codex/auth.json
// (or $CODEX_HOME/auth.json / OPENAI_API_KEY) so Kephal can display Codex auth status
// and seamlessly bridge Codex login & models into isolated Pi sessions.
type CodexHostAuth struct {
	HasOAuth     bool
	AccessToken  string
	RefreshToken string
	AccountID    string
	Email        string
	Plan         string
	Workspace    string
	ExpiresMs    int64
	APIKey       string
	SourcePath   string
}

// Authenticated reports whether usable ChatGPT OAuth or OpenAI API key credentials were found.
func (a CodexHostAuth) Authenticated() bool {
	return a.HasOAuth || strings.TrimSpace(a.APIKey) != ""
}

// ToAccountInfo converts CodexHostAuth into Kephal's standard AccountInfo summary.
func (a CodexHostAuth) ToAccountInfo() *AccountInfo {
	if a.HasOAuth {
		return &AccountInfo{
			LoggedIn:   true,
			AuthMethod: "chatgpt",
			Email:      a.Email,
			Plan:       a.Plan,
			Workspace:  a.Workspace,
		}
	}
	if strings.TrimSpace(a.APIKey) != "" {
		return &AccountInfo{
			LoggedIn:   true,
			AuthMethod: "api_key",
		}
	}
	return &AccountInfo{LoggedIn: false}
}

// PiOAuthEntry formats Codex ChatGPT OAuth tokens into Pi's upstream `auth.json`
// schema for the built-in `openai-codex` provider.
func (a CodexHostAuth) PiOAuthEntry() map[string]any {
	if !a.HasOAuth {
		return nil
	}
	expires := a.ExpiresMs
	if expires <= 0 {
		expires = time.Now().Add(time.Hour).UnixMilli()
	}
	entry := map[string]any{
		"type":    "oauth",
		"access":  a.AccessToken,
		"refresh": a.RefreshToken,
		"expires": expires,
	}
	if a.AccountID != "" {
		entry["accountId"] = a.AccountID
	}
	return entry
}

// ReadCodexHostAuth performs a strictly read-only lookup of Codex authentication
// from $CODEX_HOME/auth.json (or <homeDir>/.codex/auth.json) and OPENAI_API_KEY.
func ReadCodexHostAuth(homeDir string, env []string) CodexHostAuth {
	var out CodexHostAuth
	authPath := resolveCodexAuthPath(homeDir, env)
	if authPath != "" {
		if raw, err := os.ReadFile(authPath); err == nil {
			out = parseCodexHostAuthJSON(raw)
			out.SourcePath = authPath
		}
	}
	if strings.TrimSpace(out.APIKey) == "" {
		if key, ok := lookupEnvSlice(env, "OPENAI_API_KEY"); ok && strings.TrimSpace(key) != "" {
			out.APIKey = strings.TrimSpace(key)
		} else if len(env) == 0 {
			if key := strings.TrimSpace(os.Getenv("OPENAI_API_KEY")); key != "" {
				out.APIKey = key
			}
		}
	}
	return out
}

func resolveCodexAuthPath(homeDir string, env []string) string {
	if h, ok := lookupEnvSlice(env, "CODEX_HOME"); ok && strings.TrimSpace(h) != "" {
		return filepath.Join(strings.TrimSpace(h), "auth.json")
	}
	if len(env) == 0 {
		if h := strings.TrimSpace(os.Getenv("CODEX_HOME")); h != "" {
			return filepath.Join(h, "auth.json")
		}
	}
	home := strings.TrimSpace(homeDir)
	if home == "" {
		home = resolveHomeFromEnv(env)
	}
	if home == "" {
		return ""
	}
	return filepath.Join(home, ".codex", "auth.json")
}

func resolveHomeFromEnv(env []string) string {
	if goruntime.GOOS == "windows" {
		if h, ok := lookupEnvSlice(env, "USERPROFILE"); ok && strings.TrimSpace(h) != "" {
			return strings.TrimSpace(h)
		}
	}
	if h, ok := lookupEnvSlice(env, "HOME"); ok && strings.TrimSpace(h) != "" {
		return strings.TrimSpace(h)
	}
	if h, err := os.UserHomeDir(); err == nil {
		return strings.TrimSpace(h)
	}
	return ""
}

func lookupEnvSlice(env []string, key string) (string, bool) {
	for i := len(env) - 1; i >= 0; i-- {
		k, v, ok := strings.Cut(env[i], "=")
		if !ok {
			continue
		}
		if goruntime.GOOS == "windows" {
			if strings.EqualFold(k, key) {
				return v, true
			}
		} else if k == key {
			return v, true
		}
	}
	return "", false
}

func parseCodexHostAuthJSON(raw []byte) CodexHostAuth {
	var doc struct {
		AuthMode     string `json:"auth_mode"`
		OpenAIAPIKey string `json:"OPENAI_API_KEY"`
		Tokens       *struct {
			IDToken      string `json:"id_token"`
			AccessToken  string `json:"access_token"`
			RefreshToken string `json:"refresh_token"`
			AccountID    string `json:"account_id"`
		} `json:"tokens"`
	}
	if json.Unmarshal(raw, &doc) != nil {
		return CodexHostAuth{}
	}
	var out CodexHostAuth
	out.APIKey = strings.TrimSpace(doc.OpenAIAPIKey)
	if doc.Tokens != nil {
		out.AccessToken = strings.TrimSpace(doc.Tokens.AccessToken)
		out.RefreshToken = strings.TrimSpace(doc.Tokens.RefreshToken)
		out.AccountID = strings.TrimSpace(doc.Tokens.AccountID)
		if out.AccessToken != "" || out.RefreshToken != "" {
			out.HasOAuth = true
		}
		idClaims := parseOpenAIJWTClaims(doc.Tokens.IDToken)
		accClaims := parseOpenAIJWTClaims(doc.Tokens.AccessToken)
		if out.Email == "" {
			out.Email = firstNonEmptyStr(idClaims.Email, accClaims.Email)
		}
		if out.Plan == "" {
			out.Plan = firstNonEmptyStr(idClaims.Plan, accClaims.Plan)
		}
		if out.Workspace == "" {
			out.Workspace = firstNonEmptyStr(idClaims.Workspace, accClaims.Workspace)
		}
		if out.AccountID == "" {
			out.AccountID = firstNonEmptyStr(accClaims.AccountID, idClaims.AccountID)
		}
		if accClaims.ExpiresMs > 0 {
			out.ExpiresMs = accClaims.ExpiresMs
		} else if idClaims.ExpiresMs > 0 {
			out.ExpiresMs = idClaims.ExpiresMs
		}
	}
	return out
}

type openAIJWTClaims struct {
	Email     string
	Plan      string
	Workspace string
	AccountID string
	ExpiresMs int64
}

func parseOpenAIJWTClaims(token string) openAIJWTClaims {
	parts := strings.Split(strings.TrimSpace(token), ".")
	if len(parts) < 2 {
		return openAIJWTClaims{}
	}
	payload, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return openAIJWTClaims{}
	}
	var claims struct {
		Email string  `json:"email"`
		Exp   float64 `json:"exp"`
		Auth  *struct {
			AccountID     string `json:"chatgpt_account_id"`
			PlanType      string `json:"chatgpt_plan_type"`
			Organizations []struct {
				Title     string `json:"title"`
				IsDefault bool   `json:"is_default"`
			} `json:"organizations"`
		} `json:"https://api.openai.com/auth"`
	}
	if json.Unmarshal(payload, &claims) != nil {
		return openAIJWTClaims{}
	}
	var out openAIJWTClaims
	email := strings.TrimSpace(claims.Email)
	if len(email) > 200 {
		email = email[:200]
	}
	out.Email = email
	if claims.Exp > 0 {
		out.ExpiresMs = int64(claims.Exp) * 1000
	}
	if claims.Auth != nil {
		out.AccountID = strings.TrimSpace(claims.Auth.AccountID)
		out.Plan = formatCodexPlanTitle(claims.Auth.PlanType)
		for _, org := range claims.Auth.Organizations {
			title := strings.TrimSpace(org.Title)
			if org.IsDefault && title != "" && !strings.EqualFold(title, "personal") {
				out.Workspace = title
				break
			}
		}
	}
	return out
}

func formatCodexPlanTitle(raw string) string {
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

func firstNonEmptyStr(vals ...string) string {
	for _, v := range vals {
		if s := strings.TrimSpace(v); s != "" {
			return s
		}
	}
	return ""
}

// ResolveAPIKeyRef resolves an optional `$ENV_VAR` or `${ENV_VAR}` reference against
// env (falling back to the host process environment), or returns the literal key.
func ResolveAPIKeyRef(raw string, env []string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	if strings.HasPrefix(s, "$") {
		name := strings.TrimSpace(strings.TrimPrefix(s, "$"))
		if strings.HasPrefix(name, "{") && strings.HasSuffix(name, "}") {
			name = strings.TrimSpace(name[1 : len(name)-1])
		}
		if name == "" {
			return ""
		}
		if v, ok := lookupEnvSlice(env, name); ok && strings.TrimSpace(v) != "" {
			return strings.TrimSpace(v)
		}
		if v := strings.TrimSpace(os.Getenv(name)); v != "" {
			return v
		}
		return ""
	}
	return s
}

// ReadCodexCachedModels performs a lightweight read-only scan of Codex's cached model
// catalog (`models_cache.json`) from Kephal's isolated Codex profile or ~/.codex.
func ReadCodexCachedModels(homeDir, dataDir string) []domain.ModelInfo {
	var candidates []string
	if d := strings.TrimSpace(dataDir); d != "" {
		candidates = append(candidates,
			filepath.Join(d, "runtime-profiles", "codex", "probe", "models_cache.json"),
			filepath.Join(d, "runtime-profiles", "codex", "home", "models_cache.json"),
		)
	}
	if h := strings.TrimSpace(homeDir); h != "" {
		candidates = append(candidates, filepath.Join(h, ".codex", "models_cache.json"))
	}
	for _, path := range candidates {
		raw, err := os.ReadFile(path)
		if err != nil {
			continue
		}
		if models := parseCodexModelsCacheJSON(raw); len(models) > 0 {
			return models
		}
	}
	return nil
}

func parseCodexModelsCacheJSON(raw []byte) []domain.ModelInfo {
	var doc struct {
		Models []struct {
			Slug                     string `json:"slug"`
			DisplayName              string `json:"display_name"`
			Description              string `json:"description"`
			Visibility               string `json:"visibility"`
			ContextWindow            int64  `json:"context_window"`
			MaxContextWindow         int64  `json:"max_context_window"`
			EffectivePercent         int64  `json:"effective_context_window_percent"`
			DefaultReasoningLevel    string `json:"default_reasoning_level"`
			SupportedReasoningLevels []struct {
				Effort string `json:"effort"`
			} `json:"supported_reasoning_levels"`
			ServiceTiers []struct {
				ID          string `json:"id"`
				Name        string `json:"name"`
				Description string `json:"description"`
			} `json:"service_tiers"`
			AdditionalSpeedTiers []string `json:"additional_speed_tiers"`
			DefaultServiceTier   string   `json:"default_service_tier"`
		} `json:"models"`
	}
	if json.Unmarshal(raw, &doc) != nil || len(doc.Models) == 0 {
		return nil
	}
	out := make([]domain.ModelInfo, 0, len(doc.Models))
	seen := make(map[string]bool, len(doc.Models))
	for _, m := range doc.Models {
		if strings.EqualFold(strings.TrimSpace(m.Visibility), "hide") {
			continue
		}
		slug := strings.TrimSpace(m.Slug)
		if slug == "" || strings.Contains(slug, "/") {
			continue
		}
		low := strings.ToLower(slug)
		if seen[low] {
			continue
		}
		seen[low] = true
		name := strings.TrimSpace(m.DisplayName)
		if name == "" {
			name = slug
		}
		var efforts []domain.EffortLevel
		seenEff := make(map[domain.EffortLevel]bool, len(m.SupportedReasoningLevels))
		for _, r := range m.SupportedReasoningLevels {
			lvl := domain.NormalizeEffortLevel(domain.EffortLevel(r.Effort))
			if lvl != domain.EffortDefault && !seenEff[lvl] {
				seenEff[lvl] = true
				efforts = append(efforts, lvl)
			}
		}
		var serviceTiers []domain.ServiceTierOption
		seenTiers := make(map[domain.ServiceTier]bool, 4)
		addTier := func(rawID, tierName, desc string) {
			t := domain.NormalizeServiceTier(domain.ServiceTier(rawID))
			if t == domain.TierDefault || t == domain.TierStandard || seenTiers[t] {
				return
			}
			seenTiers[t] = true
			if strings.TrimSpace(tierName) == "" {
				switch t {
				case domain.TierFast:
					tierName = "Fast"
				case domain.TierUltrafast:
					tierName = "Ultrafast"
				}
			}
			serviceTiers = append(serviceTiers, domain.ServiceTierOption{
				Tier:        t,
				Name:        strings.TrimSpace(tierName),
				Description: strings.TrimSpace(desc),
			})
		}
		if len(m.ServiceTiers) > 0 {
			for _, st := range m.ServiceTiers {
				addTier(st.ID, st.Name, st.Description)
			}
		} else {
			for _, rawTier := range m.AdditionalSpeedTiers {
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
		if normDef := domain.NormalizeServiceTier(domain.ServiceTier(m.DefaultServiceTier)); normDef != domain.TierDefault {
			for _, st := range serviceTiers {
				if st.Tier == normDef {
					defTier = normDef
					break
				}
			}
		}
		var cw *domain.ContextWindowInfo
		nominal := m.ContextWindow
		if nominal <= 0 {
			nominal = m.MaxContextWindow
		}
		if nominal > 0 {
			cw = &domain.ContextWindowInfo{
				Default:          nominal,
				Max:              m.MaxContextWindow,
				EffectivePercent: m.EffectivePercent,
			}
		}
		out = append(out, domain.ModelInfo{
			ID:                 slug,
			Name:               name,
			Description:        strings.TrimSpace(m.Description),
			Efforts:            efforts,
			DefaultEffort:      domain.NormalizeEffortLevel(domain.EffortLevel(m.DefaultReasoningLevel)),
			ServiceTiers:       serviceTiers,
			DefaultServiceTier: defTier,
			ContextWindow:      cw,
		})
	}
	return out
}

// FallbackCodexModelsForPi returns a small baseline set of native Codex models used ONLY
// when Codex is authenticated on the host but neither live probe nor models_cache.json
// has populated a model catalog yet.
func FallbackCodexModelsForPi() []domain.ModelInfo {
	defaultEfforts := []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh}
	defaultTiers := []domain.ServiceTierOption{
		{Tier: domain.TierStandard, Name: "Standard"},
		{Tier: domain.TierFast, Name: "Fast"},
	}
	return []domain.ModelInfo{
		{
			ID:                 "gpt-5.4",
			Name:               "GPT-5.4",
			Description:        "Codex flagship coding model",
			Efforts:            defaultEfforts,
			DefaultEffort:      domain.EffortMedium,
			ServiceTiers:       append([]domain.ServiceTierOption(nil), defaultTiers...),
			DefaultServiceTier: domain.TierStandard,
			ContextWindow:      &domain.ContextWindowInfo{Default: 400_000, Max: 400_000},
		},
		{
			ID:                 "gpt-5.3-codex",
			Name:               "GPT-5.3 Codex",
			Description:        "Codex agentic coding model",
			Efforts:            defaultEfforts,
			DefaultEffort:      domain.EffortMedium,
			ServiceTiers:       append([]domain.ServiceTierOption(nil), defaultTiers...),
			DefaultServiceTier: domain.TierStandard,
			ContextWindow:      &domain.ContextWindowInfo{Default: 400_000, Max: 400_000},
		},
		{
			ID:                 "gpt-5.2-codex",
			Name:               "GPT-5.2 Codex",
			Description:        "Codex coding model",
			Efforts:            defaultEfforts,
			DefaultEffort:      domain.EffortMedium,
			ServiceTiers:       append([]domain.ServiceTierOption(nil), defaultTiers...),
			DefaultServiceTier: domain.TierStandard,
			ContextWindow:      &domain.ContextWindowInfo{Default: 400_000, Max: 400_000},
		},
	}
}

// FilterNativeCodexModels returns only native Codex models (excluding custom `<provider>/<model>` entries).
func FilterNativeCodexModels(models []domain.ModelInfo) []domain.ModelInfo {
	var out []domain.ModelInfo
	seen := make(map[string]bool, len(models))
	for _, m := range models {
		id := strings.TrimSpace(m.ID)
		if id == "" || strings.Contains(id, "/") {
			continue
		}
		low := strings.ToLower(id)
		if seen[low] {
			continue
		}
		seen[low] = true
		out = append(out, m)
	}
	return out
}

// CodexModelsForPiBridge converts native Codex models into Pi-qualified models
// (`openai-codex/<slug>` for ChatGPT OAuth, or `openai/<slug>` for API key auth).
func CodexModelsForPiBridge(codexModels []domain.ModelInfo, auth CodexHostAuth) []domain.ModelInfo {
	if !auth.Authenticated() {
		return nil
	}
	providerKey := "openai"
	sourceLabel := "Codex API"
	if auth.HasOAuth {
		providerKey = "openai-codex"
		sourceLabel = "Codex"
	}
	native := FilterNativeCodexModels(codexModels)
	if len(native) == 0 {
		return nil
	}
	out := make([]domain.ModelInfo, 0, len(native))
	for _, m := range native {
		name := strings.TrimSpace(m.Name)
		if name == "" {
			name = m.ID
		}
		desc := sourceLabel
		if d := strings.TrimSpace(m.Description); d != "" {
			desc = sourceLabel + " · " + d
		}
		efforts := append([]domain.EffortLevel(nil), m.Efforts...)
		defEff := m.DefaultEffort
		if len(efforts) == 0 {
			efforts = []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh}
			if defEff == "" {
				defEff = domain.EffortMedium
			}
		}
		var cw *domain.ContextWindowInfo
		if m.ContextWindow != nil {
			cp := *m.ContextWindow
			cw = &cp
		} else if w := domain.InferModelContextWindow("codex", m.ID); w > 0 {
			cw = &domain.ContextWindowInfo{Default: w, Max: w}
		}
		var serviceTiers []domain.ServiceTierOption
		if len(m.ServiceTiers) > 0 {
			serviceTiers = append([]domain.ServiceTierOption(nil), m.ServiceTiers...)
		}
		defTier := domain.NormalizeServiceTier(m.DefaultServiceTier)
		if defTier == domain.TierDefault && len(serviceTiers) > 0 {
			defTier = domain.TierStandard
		}
		out = append(out, domain.ModelInfo{
			ID:                 providerKey + "/" + m.ID,
			Name:               name,
			ResolvedID:         m.ID,
			Description:        desc,
			Efforts:            efforts,
			DefaultEffort:      defEff,
			ServiceTiers:       serviceTiers,
			DefaultServiceTier: defTier,
			ContextWindow:      cw,
		})
	}
	return out
}

// PiProxyOptions optionally configures Kephal's local loopback proxy for dynamic
// Codex OAuth forwarding and OAuth-authenticated custom providers in Pi.
type PiProxyOptions struct {
	BaseURL       string // e.g. http://127.0.0.1:54321
	CodexProxyURL string // e.g. http://127.0.0.1:54321/_kephal/pi-codex
	ProxyToken    string
}

// PiCodexPlaceholderJWT produces an unsigned JWT carrying `chatgpt_account_id` and
// Kephal's local proxy auth token so Pi's `openai-codex` adapter extracts account_id
// without ever writing real host OAuth tokens into staged Pi files.
func PiCodexPlaceholderJWT(proxyToken, accountID string) string {
	acct := strings.TrimSpace(accountID)
	if acct == "" {
		acct = "kephal-pi-proxy"
	}
	hdr := base64.RawURLEncoding.EncodeToString([]byte(`{"alg":"none","typ":"JWT"}`))
	body, _ := json.Marshal(map[string]any{
		"https://api.openai.com/auth": map[string]any{
			"chatgpt_account_id": acct,
		},
		"kephal_proxy_token": strings.TrimSpace(proxyToken),
	})
	pay := base64.RawURLEncoding.EncodeToString(body)
	return hdr + "." + pay + "."
}

// StagePiAuthAndModels writes Kephal-managed merged `auth.json` and `models.json`
// strictly inside `stagedDir` (NEVER touching host `~/.pi/agent` or `~/.codex`).
func StagePiAuthAndModels(stagedDir, homeDir string, env []string, bridgeCodex bool, codexModels []domain.ModelInfo, customProviders []domain.CustomModelProvider) error {
	return StagePiAuthAndModelsWithProxy(stagedDir, homeDir, env, bridgeCodex, codexModels, customProviders, PiProxyOptions{})
}

// StagePiAuthAndModelsWithProxy extends StagePiAuthAndModels with optional dynamic
// loopback proxy routing for Codex-to-Pi OAuth bridging.
func StagePiAuthAndModelsWithProxy(stagedDir, homeDir string, env []string, bridgeCodex bool, codexModels []domain.ModelInfo, customProviders []domain.CustomModelProvider, proxy PiProxyOptions) error {
	if strings.TrimSpace(stagedDir) == "" {
		return nil
	}
	if err := os.MkdirAll(stagedDir, 0o700); err != nil {
		return err
	}

	realPiAgent := resolveRealPiAgentDir(homeDir, env)
	if realPiAgent != "" && sameCleanPath(realPiAgent, stagedDir) {
		return nil
	}

	codexAuth := CodexHostAuth{}
	if bridgeCodex {
		codexAuth = ReadCodexHostAuth(homeDir, env)
	}
	useCodexProxy := strings.TrimSpace(proxy.CodexProxyURL) != "" && strings.TrimSpace(proxy.ProxyToken) != ""

	// --- 1. Stage merged auth.json ---
	authDoc := readJSONObjectMap(filepath.Join(realPiAgent, "auth.json"))
	authModified := false
	if bridgeCodex && codexAuth.Authenticated() {
		if authDoc == nil {
			authDoc = make(map[string]any)
		}
		if codexAuth.HasOAuth {
			if useCodexProxy {
				acct := strings.TrimSpace(codexAuth.AccountID)
				if acct == "" {
					acct = "kephal-pi-proxy"
				}
				authDoc["openai-codex"] = map[string]any{
					"type":      "oauth",
					"access":    PiCodexPlaceholderJWT(proxy.ProxyToken, acct),
					"refresh":   "kephal-proxy-managed",
					"expires":   time.Now().Add(365 * 24 * time.Hour).UnixMilli(),
					"accountId": acct,
				}
				authModified = true
			} else if shouldBridgeCodexOAuth(authDoc["openai-codex"], codexAuth.ExpiresMs) {
				authDoc["openai-codex"] = codexAuth.PiOAuthEntry()
				authModified = true
			}
		}
		if codexAuth.APIKey != "" {
			if useCodexProxy && !codexAuth.HasOAuth {
				authDoc["openai"] = map[string]any{
					"type": "api_key",
					"key":  proxy.ProxyToken,
				}
				authModified = true
			} else if !hasValidPiAuthEntry(authDoc["openai"]) {
				authDoc["openai"] = map[string]any{
					"type": "api_key",
					"key":  codexAuth.APIKey,
				}
				authModified = true
			}
		}
	}
	authDst := filepath.Join(stagedDir, "auth.json")
	if len(authDoc) > 0 || authModified {
		if err := writeJSONFileNoFollow(authDst, authDoc); err != nil {
			return err
		}
	} else {
		_ = os.Remove(authDst)
	}

	// --- 2. Stage merged models.json ---
	modelsDoc := readJSONObjectMap(filepath.Join(realPiAgent, "models.json"))
	providersMap := map[string]any{}
	if modelsDoc != nil {
		if existing, ok := modelsDoc["providers"].(map[string]any); ok {
			for k, v := range existing {
				providersMap[k] = v
			}
		}
	} else {
		modelsDoc = map[string]any{}
	}

	modelsModified := false

	// 2a. Bridge native Codex models into Pi's models.json so even brand-new Codex models
	// (not yet in Pi's bundled pi-ai registry) execute cleanly through Pi.
	if bridgeCodex && codexAuth.Authenticated() {
		nativeCodex := FilterNativeCodexModels(codexModels)
		if len(nativeCodex) == 0 {
			nativeCodex = ReadCodexCachedModels(homeDir, "")
		}
		if len(nativeCodex) == 0 {
			nativeCodex = FallbackCodexModelsForPi()
		}
		if len(nativeCodex) > 0 {
			provKey := "openai"
			baseURL := "https://api.openai.com/v1"
			apiProto := "openai-responses"
			if codexAuth.HasOAuth {
				provKey = "openai-codex"
				baseURL = "https://chatgpt.com/backend-api"
				apiProto = "openai-codex-responses"
			}
			provEntry := cloneStringAnyMap(providersMap[provKey])
			if useCodexProxy {
				provEntry["baseUrl"] = strings.TrimRight(strings.TrimSpace(proxy.CodexProxyURL), "/")
				provEntry["api"] = apiProto
				hdrs := cloneStringMap(provEntry["headers"])
				hdrs["X-Kephal-Proxy-Token"] = proxy.ProxyToken
				provEntry["headers"] = hdrs
			} else {
				if _, ok := provEntry["baseUrl"]; !ok {
					provEntry["baseUrl"] = baseURL
				}
				if _, ok := provEntry["api"]; !ok {
					provEntry["api"] = apiProto
				}
			}
			provEntry["models"] = mergePiModelSpecs(provEntry["models"], buildPiCodexModelSpecs(nativeCodex))
			providersMap[provKey] = provEntry
			modelsModified = true
		}
	}

	// 2b. Materialize all enabled user-configured custom providers targeting "pi".
	proxyBase := strings.TrimRight(strings.TrimSpace(proxy.BaseURL), "/")
	if proxyBase == "" && strings.TrimSpace(proxy.CodexProxyURL) != "" {
		proxyBase = strings.TrimRight(strings.TrimSuffix(strings.TrimSpace(proxy.CodexProxyURL), "/_kephal/pi-codex"), "/")
	}
	proxyToken := strings.TrimSpace(proxy.ProxyToken)
	for _, p := range customProviders {
		if domain.IsUnsupportedProviderAPI(p.API) {
			continue
		}
		norm := p.Clone()
		if !norm.SupportsRuntime("pi") || norm.ID == "" {
			continue
		}
		effAPI, effURL, ok := domain.ResolveProviderEndpointForRuntime(norm, "pi")
		if !ok || effURL == "" {
			continue
		}
		if effAPI == domain.ProviderAPIAnthropic {
			effURL = domain.NormalizeAnthropicSDKBaseURL(effURL)
		}
		enabledModels := norm.EnabledModelsForRuntime("pi")
		if len(enabledModels) == 0 {
			continue
		}
		provEntry := cloneStringAnyMap(providersMap[norm.ID])
		useOAuthProxy := norm.UsesOAuth() && proxyBase != "" && proxyToken != ""
		stageURL := effURL
		if useOAuthProxy {
			stageURL = proxyBase + "/_kephal/provider/" + norm.ID + "/" + string(effAPI)
		}
		provEntry["baseUrl"] = stageURL
		provEntry["api"] = string(effAPI)
		if useOAuthProxy {
			provEntry["apiKey"] = proxyToken
		} else if domain.NormalizeProviderAPI(norm.API) == domain.ProviderAPIMagpie {
			if trimmed := strings.TrimSpace(norm.APIKey); strings.HasPrefix(trimmed, "$") {
				if resolved := ResolveAPIKeyRef(norm.APIKey, env); resolved != "" {
					provEntry["apiKey"] = domain.ResolveMagpieAuthToken(resolved, "pi")
				} else {
					provEntry["apiKey"] = resolvePiProviderAPIKey(norm.APIKey, env)
				}
			} else {
				provEntry["apiKey"] = domain.ResolveMagpieAuthToken(ResolveAPIKeyRef(norm.APIKey, env), "pi")
			}
		} else {
			provEntry["apiKey"] = resolvePiProviderAPIKey(norm.APIKey, env)
		}
		if len(norm.Headers) > 0 || useOAuthProxy {
			headers := make(map[string]string, len(norm.Headers)+1)
			for hk, hv := range norm.Headers {
				headers[hk] = hv
			}
			if useOAuthProxy {
				headers["X-Kephal-Proxy-Token"] = proxyToken
			}
			provEntry["headers"] = headers
		}
		oauthProxyRoot := ""
		if useOAuthProxy {
			oauthProxyRoot = proxyBase
		}
		provEntry["models"] = mergePiModelSpecs(provEntry["models"], buildPiCustomModelSpecs(norm, effAPI, stageURL, enabledModels, oauthProxyRoot))
		providersMap[norm.ID] = provEntry
		modelsModified = true
	}

	modelsDst := filepath.Join(stagedDir, "models.json")
	if len(providersMap) > 0 || modelsModified {
		modelsDoc["providers"] = providersMap
		if err := writeJSONFileNoFollow(modelsDst, modelsDoc); err != nil {
			return err
		}
	} else {
		_ = os.Remove(modelsDst)
	}
	return nil
}

func resolveRealPiAgentDir(homeDir string, env []string) string {
	home := strings.TrimSpace(homeDir)
	if home == "" {
		home = resolveHomeFromEnv(env)
	}
	if home == "" {
		return ""
	}
	return filepath.Join(home, ".pi", "agent")
}

func sameCleanPath(a, b string) bool {
	ca := filepath.Clean(a)
	cb := filepath.Clean(b)
	if goruntime.GOOS == "windows" {
		return strings.EqualFold(ca, cb)
	}
	return ca == cb
}

func readJSONObjectMap(path string) map[string]any {
	if strings.TrimSpace(path) == "" {
		return nil
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	var m map[string]any
	if json.Unmarshal(raw, &m) != nil {
		return nil
	}
	return m
}

func shouldBridgeCodexOAuth(existing any, codexExpiresMs int64) bool {
	m, ok := existing.(map[string]any)
	if !ok || m == nil {
		return true
	}
	access, _ := m["access"].(string)
	if strings.TrimSpace(access) == "" {
		return true
	}
	var existingExp int64
	switch v := m["expires"].(type) {
	case float64:
		existingExp = int64(v)
	case int64:
		existingExp = v
	}
	if codexExpiresMs > 0 && codexExpiresMs > existingExp {
		return true
	}
	return false
}

func hasValidPiAuthEntry(existing any) bool {
	m, ok := existing.(map[string]any)
	if !ok || m == nil {
		return false
	}
	if k, _ := m["key"].(string); strings.TrimSpace(k) != "" {
		return true
	}
	if a, _ := m["access"].(string); strings.TrimSpace(a) != "" {
		return true
	}
	return false
}

func resolvePiProviderAPIKey(rawKey string, env []string) string {
	if resolved := ResolveAPIKeyRef(rawKey, env); resolved != "" {
		return resolved
	}
	trimmed := strings.TrimSpace(rawKey)
	if strings.HasPrefix(trimmed, "$") {
		name := strings.TrimSpace(strings.TrimPrefix(trimmed, "$"))
		name = strings.Trim(name, "{}")
		if name != "" {
			return name
		}
	}
	// Pi requires a non-empty apiKey on custom models.json providers even for local
	// unauthenticated endpoints such as Ollama / vLLM.
	return "local"
}

func cloneStringAnyMap(raw any) map[string]any {
	out := map[string]any{}
	if m, ok := raw.(map[string]any); ok {
		for k, v := range m {
			out[k] = v
		}
	}
	return out
}

func cloneStringMap(raw any) map[string]string {
	out := map[string]string{}
	switch m := raw.(type) {
	case map[string]string:
		for k, v := range m {
			out[k] = v
		}
	case map[string]any:
		for k, v := range m {
			if s, ok := v.(string); ok {
				out[k] = s
			}
		}
	}
	return out
}

func buildPiCodexModelSpecs(models []domain.ModelInfo) []map[string]any {
	specs := make([]map[string]any, 0, len(models))
	for _, m := range models {
		id := strings.TrimSpace(m.ID)
		if id == "" {
			continue
		}
		name := strings.TrimSpace(m.Name)
		if name == "" {
			name = id
		}
		reasoning := len(m.Efforts) > 0
		ctxWin := int64(400_000)
		if m.ContextWindow != nil && m.ContextWindow.Default > 0 {
			ctxWin = m.ContextWindow.Default
		} else if w := domain.InferModelContextWindow("codex", id); w > 0 {
			ctxWin = w
		}
		spec := map[string]any{
			"id":            id,
			"name":          name,
			"reasoning":     reasoning,
			"input":         []string{"text", "image"},
			"contextWindow": ctxWin,
			"maxTokens":     int64(32768),
		}
		thinkingMap := map[string]string{}
		for _, eff := range m.Efforts {
			if eff == domain.EffortXHigh {
				thinkingMap["xhigh"] = "xhigh"
			} else if eff == domain.EffortMax {
				thinkingMap["max"] = "max"
			}
		}
		if len(thinkingMap) > 0 {
			spec["thinkingLevelMap"] = thinkingMap
		}
		specs = append(specs, spec)
	}
	return specs
}

func buildPiCustomModelSpecs(prov domain.CustomModelProvider, providerAPI domain.ProviderAPI, providerURL string, models []domain.CustomModelEntry, oauthProxyBase string) []map[string]any {
	specs := make([]map[string]any, 0, len(models))
	isMultiProto := domain.IsMultiProtocolProviderAPI(prov.API)
	for _, m := range models {
		id := strings.TrimSpace(m.ID)
		if id == "" {
			continue
		}
		name := strings.TrimSpace(m.Name)
		if name == "" {
			name = id
		}
		ctxWin := m.ContextWindow
		if ctxWin <= 0 {
			ctxWin = domain.InferModelContextWindow("pi", id)
		}
		if ctxWin <= 0 {
			ctxWin = 128_000
		}
		maxTok := m.MaxTokens
		if maxTok <= 0 {
			maxTok = 16384
		}
		inputs := []string{"text"}
		if m.InputImages {
			inputs = append(inputs, "image")
		}
		efforts := m.EffectiveEfforts()
		reasoning := m.Reasoning || len(efforts) > 0
		spec := map[string]any{
			"id":            id,
			"name":          name,
			"reasoning":     reasoning,
			"input":         inputs,
			"contextWindow": ctxWin,
			"maxTokens":     maxTok,
		}
		modelAPI := providerAPI
		if isMultiProto {
			if mAPI, mURL, ok := domain.ResolveMagpieModelEndpointForRuntime(prov, m, "pi"); ok {
				modelAPI = mAPI
				if mAPI != providerAPI {
					spec["api"] = string(mAPI)
				}
				if oauthProxyBase != "" {
					mURL = oauthProxyBase + "/_kephal/provider/" + prov.ID + "/" + string(mAPI)
				}
				if mURL != "" && mURL != providerURL {
					spec["baseUrl"] = mURL
				}
			}
		}
		if modelAPI == domain.ProviderAPIOpenAIResponses {
			spec["compat"] = map[string]any{"supportsStrictMode": true}
		}
		if len(efforts) > 0 {
			thinkingMap := map[string]string{}
			for _, eff := range efforts {
				if eff == domain.EffortXHigh {
					thinkingMap["xhigh"] = "xhigh"
				} else if eff == domain.EffortMax {
					thinkingMap["max"] = "max"
				}
			}
			if len(thinkingMap) > 0 {
				spec["thinkingLevelMap"] = thinkingMap
			}
		}
		specs = append(specs, spec)
	}
	return specs
}

func mergePiModelSpecs(existing any, additions []map[string]any) []any {
	var out []any
	indexByID := map[string]int{}
	if arr, ok := existing.([]any); ok {
		for _, item := range arr {
			if m, ok := item.(map[string]any); ok {
				if id, _ := m["id"].(string); strings.TrimSpace(id) != "" {
					key := strings.ToLower(strings.TrimSpace(id))
					indexByID[key] = len(out)
				}
			}
			out = append(out, item)
		}
	}
	for _, add := range additions {
		id, _ := add["id"].(string)
		key := strings.ToLower(strings.TrimSpace(id))
		if key == "" {
			continue
		}
		if idx, exists := indexByID[key]; exists {
			out[idx] = add
		} else {
			indexByID[key] = len(out)
			out = append(out, add)
		}
	}
	return out
}

// writeJSONFileNoFollow atomically writes JSON to dst after removing any existing symlink
// so Kephal NEVER follows a symlink back into host ~/.pi/agent/.
func writeJSONFileNoFollow(dst string, doc any) error {
	data, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')
	dir := filepath.Dir(dst)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	if fi, err := os.Lstat(dst); err == nil && fi.Mode()&os.ModeSymlink != 0 {
		_ = os.Remove(dst)
	}
	f, err := os.CreateTemp(dir, ".kephal-pi-*")
	if err != nil {
		return err
	}
	tmp := f.Name()
	defer os.Remove(tmp)
	_, err = f.Write(data)
	err = errors.Join(err, f.Chmod(0o600), f.Close())
	if err != nil {
		return err
	}
	return os.Rename(tmp, dst)
}
