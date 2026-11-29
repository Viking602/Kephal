package domain

import (
	"slices"
	"strings"
)

// ProviderAPI identifies the HTTP API protocol spoken by a custom model provider.
type ProviderAPI string

const (
	ProviderAPIOpenAIResponses   ProviderAPI = "openai-responses"
	ProviderAPIOpenAICompletions ProviderAPI = "openai-completions"
	ProviderAPIGoogle            ProviderAPI = "google-generative-ai"
	ProviderAPIAnthropic         ProviderAPI = "anthropic-messages"
	ProviderAPIMagpie            ProviderAPI = "magpie"
)

// magpieWirePreference orders the concrete wire protocols resolved dynamically
// for a multi-protocol Magpie gateway according to each runtime's SupportedAPIs.
// Native OpenAI Responses comes first so OpenAI-capable runtimes bypass local bridging.
var magpieWirePreference = []ProviderAPI{
	ProviderAPIOpenAIResponses,
	ProviderAPIAnthropic,
	ProviderAPIOpenAICompletions,
	ProviderAPIGoogle,
}

// IsUnsupportedProviderAPI reports whether raw refers to a wire protocol that
// no currently registered agent runtime can execute.
func IsUnsupportedProviderAPI(raw ProviderAPI) bool {
	if strings.TrimSpace(string(raw)) == "" {
		return false
	}
	return len(RuntimeIDsSupportingProviderAPI(NormalizeProviderAPI(raw))) == 0
}

// NormalizeProviderAPI canonicalizes a supported provider API protocol string.
func NormalizeProviderAPI(raw ProviderAPI) ProviderAPI {
	switch strings.ToLower(strings.TrimSpace(string(raw))) {
	case "openai-responses", "responses":
		return ProviderAPIOpenAIResponses
	case "google", "gemini", "google-generative-ai":
		return ProviderAPIGoogle
	case "anthropic", "anthropic-messages", "claude":
		return ProviderAPIAnthropic
	case "magpie", "magpie-gateway":
		return ProviderAPIMagpie
	default:
		return ProviderAPIOpenAICompletions
	}
}

// MagpieBaseRootURL canonicalizes a Magpie gateway URL to its root origin/path
// (stripping trailing `/v1` or `/v1beta` suffixes) so per-runtime protocol paths
// can be derived cleanly.
func MagpieBaseRootURL(raw string) string {
	u := strings.TrimRight(strings.TrimSpace(raw), "/")
	if u == "" {
		return ""
	}
	low := strings.ToLower(u)
	switch {
	case strings.HasSuffix(low, "/v1beta"):
		u = u[:len(u)-len("/v1beta")]
	case strings.HasSuffix(low, "/v1"):
		u = u[:len(u)-len("/v1")]
	}
	return strings.TrimRight(u, "/")
}

// ResolveProviderAPIForCap selects the concrete wire protocol that a runtime with
// capability cap should speak when talking to a provider configured with api.
func ResolveProviderAPIForCap(api ProviderAPI, cap *CustomProviderCapability) (ProviderAPI, bool) {
	if cap == nil || len(cap.SupportedAPIs) == 0 {
		return "", false
	}
	norm := NormalizeProviderAPI(api)
	if norm != ProviderAPIMagpie {
		return norm, slices.Contains(cap.SupportedAPIs, norm)
	}
	for _, cand := range magpieWirePreference {
		if slices.Contains(cap.SupportedAPIs, cand) {
			return cand, true
		}
	}
	return "", false
}

// ResolveProviderAPIForRuntime selects the concrete wire protocol that registered
// runtime rt should speak when executing models from a provider configured with api.
func ResolveProviderAPIForRuntime(api ProviderAPI, rt string) (ProviderAPI, bool) {
	cap, ok := RuntimeCustomProviderCap(rt)
	if !ok {
		return "", false
	}
	return ResolveProviderAPIForCap(api, cap)
}

// ResolveProviderEndpointForRuntime resolves the concrete wire protocol and
// protocol-specific base URL for executing provider p under runtime rt.
func ResolveProviderEndpointForRuntime(p CustomModelProvider, rt string) (effectiveAPI ProviderAPI, baseURL string, ok bool) {
	effectiveAPI, ok = ResolveProviderAPIForRuntime(p.API, rt)
	if !ok {
		return "", "", false
	}
	rawURL := strings.TrimRight(strings.TrimSpace(p.BaseURL), "/")
	if NormalizeProviderAPI(p.API) != ProviderAPIMagpie {
		return effectiveAPI, rawURL, true
	}
	root := MagpieBaseRootURL(rawURL)
	if root == "" {
		return "", "", false
	}
	switch effectiveAPI {
	case ProviderAPIOpenAIResponses, ProviderAPIOpenAICompletions:
		return effectiveAPI, root + "/v1", true
	case ProviderAPIAnthropic:
		return effectiveAPI, root, true
	case ProviderAPIGoogle:
		return effectiveAPI, root + "/v1beta", true
	default:
		return effectiveAPI, root, true
	}
}

// ResolveMagpieAuthToken preserves explicit LAN/remote gateway keys while defaulting
// blank or generic `"magpie"` tokens to per-agent loopback attribution (`magpie-<rt>`).
func ResolveMagpieAuthToken(resolvedKey, rt string) string {
	k := strings.TrimSpace(resolvedKey)
	if k != "" && !strings.EqualFold(k, "magpie") {
		return k
	}
	slug := SanitizeProviderSlug(rt)
	if slug != "" {
		return "magpie-" + slug
	}
	return "magpie"
}

// IsCustomProviderEligibleRuntime reports whether rt declares support for at
// least one custom third-party model provider wire protocol in the registry.
func IsCustomProviderEligibleRuntime(rt string) bool {
	cap, ok := RuntimeCustomProviderCap(rt)
	return ok && len(cap.SupportedAPIs) > 0
}

// ProviderAPISupportsRuntime reports whether wire protocol api can be executed by runtime rt
// according to its registered CustomProviders capabilities.
func ProviderAPISupportsRuntime(api ProviderAPI, rt string) bool {
	_, ok := ResolveProviderAPIForRuntime(api, rt)
	return ok
}

// NormalizeCustomProviderAgents restricts an agent target list to registered runtimes
// supporting api. When empty, it defaults to all registered runtimes supporting api.
func NormalizeCustomProviderAgents(api ProviderAPI, agents []string) []string {
	var out []string
	seen := make(map[string]bool)
	for _, raw := range agents {
		id := strings.ToLower(strings.TrimSpace(raw))
		if ProviderAPISupportsRuntime(api, id) && !seen[id] {
			seen[id] = true
			out = append(out, id)
		}
	}
	if len(out) == 0 {
		return RuntimeIDsSupportingProviderAPI(api)
	}
	return out
}

// NormalizeCustomModelAgents normalizes an optional per-model agent override list.
// Returning nil means "inherit the parent provider's Agents list".
func NormalizeCustomModelAgents(api ProviderAPI, agents []string) []string {
	if len(agents) == 0 {
		return nil
	}
	var out []string
	seen := make(map[string]bool)
	for _, raw := range agents {
		id := strings.ToLower(strings.TrimSpace(raw))
		if ProviderAPISupportsRuntime(api, id) && !seen[id] {
			seen[id] = true
			out = append(out, id)
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

// CustomModelEntry defines one selectable model belonging to a CustomModelProvider.
type CustomModelEntry struct {
	ID            string   `json:"id"`
	Name          string   `json:"name,omitempty"`
	Enabled       bool     `json:"enabled"`
	Reasoning     bool     `json:"reasoning,omitempty"`
	ContextWindow int64    `json:"context_window,omitempty"`
	MaxTokens     int64    `json:"max_tokens,omitempty"`
	InputImages   bool     `json:"input_images,omitempty"`
	Agents        []string `json:"agents,omitempty"` // Optional override within runtimes supporting parent API; empty inherits provider.Agents.
}

// Clone returns a normalized deep copy of CustomModelEntry.
func (m CustomModelEntry) Clone(api ProviderAPI) CustomModelEntry {
	out := m
	out.ID = strings.TrimSpace(m.ID)
	out.Name = strings.TrimSpace(m.Name)
	if out.Name == "" {
		out.Name = out.ID
	}
	if out.ContextWindow < 0 {
		out.ContextWindow = 0
	}
	if out.MaxTokens < 0 {
		out.MaxTokens = 0
	}
	out.Agents = NormalizeCustomModelAgents(api, m.Agents)
	return out
}

// EffectiveAgents returns the target agent IDs for this model under parent provider p.
func (m CustomModelEntry) EffectiveAgents(p CustomModelProvider) []string {
	api := NormalizeProviderAPI(p.API)
	parentAgents := NormalizeCustomProviderAgents(api, p.Agents)
	if len(m.Agents) == 0 {
		return parentAgents
	}
	var out []string
	for _, a := range NormalizeCustomModelAgents(api, m.Agents) {
		if slices.Contains(parentAgents, a) {
			out = append(out, a)
		}
	}
	if len(out) == 0 {
		return parentAgents
	}
	return out
}

// SupportsRuntime reports whether model m under provider p is enabled for runtime rt.
func (m CustomModelEntry) SupportsRuntime(p CustomModelProvider, rt string) bool {
	if !p.Enabled || !m.Enabled || strings.TrimSpace(m.ID) == "" {
		return false
	}
	normRT := strings.ToLower(strings.TrimSpace(rt))
	if !ProviderAPISupportsRuntime(p.API, normRT) {
		return false
	}
	return slices.Contains(m.EffectiveAgents(p), normRT)
}

// CustomModelProvider defines a user-added model provider (Cindy-style) whose models
// can be executed by selected agents (currently Pi and Codex).
type CustomModelProvider struct {
	ID      string             `json:"id"`
	Name    string             `json:"name"`
	API     ProviderAPI        `json:"api"`
	BaseURL string             `json:"base_url"`
	APIKey  string             `json:"api_key,omitempty"`
	Headers map[string]string  `json:"headers,omitempty"`
	Enabled bool               `json:"enabled"`
	Agents  []string           `json:"agents,omitempty"` // Target agents within {"pi","codex"}
	Models  []CustomModelEntry `json:"models,omitempty"`
}

// Clone returns a normalized deep copy of CustomModelProvider.
func (p CustomModelProvider) Clone() CustomModelProvider {
	api := NormalizeProviderAPI(p.API)
	baseURL := strings.TrimRight(strings.TrimSpace(p.BaseURL), "/")
	if api == ProviderAPIMagpie && baseURL != "" {
		baseURL = MagpieBaseRootURL(baseURL)
	}
	out := CustomModelProvider{
		ID:      SanitizeProviderSlug(p.ID),
		Name:    strings.TrimSpace(p.Name),
		API:     api,
		BaseURL: baseURL,
		APIKey:  strings.TrimSpace(p.APIKey),
		Enabled: p.Enabled,
		Agents:  NormalizeCustomProviderAgents(api, p.Agents),
	}
	if out.Name == "" {
		out.Name = out.ID
	}
	if out.ID == "" && out.Name != "" {
		out.ID = SanitizeProviderSlug(out.Name)
	}
	if len(p.Headers) > 0 {
		out.Headers = make(map[string]string, len(p.Headers))
		for k, v := range p.Headers {
			kk := strings.TrimSpace(k)
			if kk != "" {
				out.Headers[kk] = strings.TrimSpace(v)
			}
		}
	}
	if len(p.Models) > 0 {
		seen := make(map[string]bool, len(p.Models))
		out.Models = make([]CustomModelEntry, 0, len(p.Models))
		for _, m := range p.Models {
			cm := m.Clone(api)
			if cm.ID == "" {
				continue
			}
			key := strings.ToLower(cm.ID)
			if seen[key] {
				continue
			}
			seen[key] = true
			out.Models = append(out.Models, cm)
		}
	}
	return out
}

// SupportsRuntime reports whether provider p targets runtime rt and has a compatible protocol.
func (p CustomModelProvider) SupportsRuntime(rt string) bool {
	if !p.Enabled {
		return false
	}
	normRT := strings.ToLower(strings.TrimSpace(rt))
	if !ProviderAPISupportsRuntime(p.API, normRT) {
		return false
	}
	return slices.Contains(NormalizeCustomProviderAgents(p.API, p.Agents), normRT)
}

// EnabledModelsForRuntime returns all enabled models of p eligible for runtime rt.
func (p CustomModelProvider) EnabledModelsForRuntime(rt string) []CustomModelEntry {
	if !p.SupportsRuntime(rt) {
		return nil
	}
	var out []CustomModelEntry
	for _, m := range p.Models {
		if m.SupportsRuntime(p, rt) {
			out = append(out, m)
		}
	}
	return out
}

// SanitizeProviderSlug produces a safe lowercase identifier ([a-z0-9_-]) suitable for
// both Pi `models.json` provider keys and Codex `config.toml` `[model_providers.<id>]` keys.
func SanitizeProviderSlug(raw string) string {
	s := strings.ToLower(strings.TrimSpace(raw))
	if s == "" {
		return ""
	}
	var b strings.Builder
	b.Grow(len(s))
	lastDash := false
	for _, r := range s {
		switch {
		case (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '_':
			b.WriteRune(r)
			lastDash = false
		case r == '-' || r == ' ' || r == '.' || r == '/':
			if !lastDash && b.Len() > 0 {
				b.WriteByte('-')
				lastDash = true
			}
		}
	}
	return strings.Trim(b.String(), "-")
}

// CustomModelQualifiedID returns the unambiguous `<providerID>/<modelID>` identifier
// used in Vortex's model picker and thread model selection.
func CustomModelQualifiedID(providerID, modelID string) string {
	pid := SanitizeProviderSlug(providerID)
	mid := strings.TrimSpace(modelID)
	if pid == "" {
		return mid
	}
	if mid == "" {
		return pid
	}
	if strings.HasPrefix(strings.ToLower(mid), pid+"/") {
		return mid
	}
	return pid + "/" + mid
}

// CodexProviderConfigKey returns the TOML `[model_providers.<key>]` identifier and
// associated environment variable name for a custom provider in Codex.
func CodexProviderConfigKey(providerID string) (configKey, envVar string) {
	slug := strings.ReplaceAll(SanitizeProviderSlug(providerID), "-", "_")
	if slug == "" {
		slug = "custom"
	}
	return "vortex_" + slug, "VORTEX_PROVIDER_" + strings.ToUpper(slug) + "_API_KEY"
}

// ResolveCustomModel looks up a thread/config model ID against enabled user-configured
// model providers for runtime rt. It matches `<providerID>/<modelID>` (exact) or a bare
// `<modelID>` when unique.
func ResolveCustomModel(providers []CustomModelProvider, rt, rawModel string) (CustomModelProvider, CustomModelEntry, bool) {
	q := strings.TrimSpace(rawModel)
	if q == "" || !IsCustomProviderEligibleRuntime(rt) {
		return CustomModelProvider{}, CustomModelEntry{}, false
	}
	// 1. Exact `<providerID>/<modelID>` match.
	if provSlug, modelID, ok := strings.Cut(q, "/"); ok {
		normProv := SanitizeProviderSlug(provSlug)
		for _, p := range providers {
			if !p.SupportsRuntime(rt) || !strings.EqualFold(p.ID, normProv) {
				continue
			}
			for _, m := range p.Models {
				if m.SupportsRuntime(p, rt) && strings.EqualFold(m.ID, modelID) {
					return p, m, true
				}
			}
		}
	}
	// 2. Fallback: exact bare model ID match across enabled providers for rt.
	for _, p := range providers {
		if !p.SupportsRuntime(rt) {
			continue
		}
		for _, m := range p.Models {
			if m.SupportsRuntime(p, rt) && strings.EqualFold(m.ID, q) {
				return p, m, true
			}
		}
	}
	return CustomModelProvider{}, CustomModelEntry{}, false
}

// ToModelInfo converts a CustomModelEntry under provider p into a Vortex ModelInfo.
func (m CustomModelEntry) ToModelInfo(p CustomModelProvider, rt string) ModelInfo {
	qid := CustomModelQualifiedID(p.ID, m.ID)
	name := strings.TrimSpace(m.Name)
	if name == "" {
		name = m.ID
	}
	var efforts []EffortLevel
	var defEffort EffortLevel
	if m.Reasoning {
		efforts = []EffortLevel{EffortLow, EffortMedium, EffortHigh}
		defEffort = EffortMedium
	}
	ctxWin := m.ContextWindow
	if ctxWin <= 0 {
		ctxWin = InferModelContextWindow(rt, m.ID)
	}
	var cwInfo *ContextWindowInfo
	if ctxWin > 0 {
		cwInfo = &ContextWindowInfo{Default: ctxWin, Max: ctxWin}
	}
	desc := strings.TrimSpace(p.Name)
	if desc == "" {
		desc = p.ID
	}
	return ModelInfo{
		ID:            qid,
		Name:          name,
		ResolvedID:    m.ID,
		Description:   desc,
		Efforts:       efforts,
		DefaultEffort: defEffort,
		ContextWindow: cwInfo,
	}
}

// CustomProviderPreset describes a one-click Cindy-style provider template.
type CustomProviderPreset struct {
	ID             string
	Name           string
	API            ProviderAPI
	BaseURL        string
	DefaultAgents  []string
	DefaultModels  []CustomModelEntry
	KeyPlaceholder string
}

// BuiltinProviderPresets returns ready-to-use model provider templates with
// default execution agents resolved dynamically from runtime capabilities.
func BuiltinProviderPresets() []CustomProviderPreset {
	return []CustomProviderPreset{
		{
			ID:             "openai",
			Name:           "OpenAI",
			API:            ProviderAPIOpenAIResponses,
			BaseURL:        "https://api.openai.com/v1",
			DefaultAgents:  RuntimeIDsSupportingProviderAPI(ProviderAPIOpenAIResponses),
			KeyPlaceholder: "sk-...",
			DefaultModels: []CustomModelEntry{
				{ID: "gpt-5.4", Name: "GPT-5.4", Enabled: true, Reasoning: true, ContextWindow: 400_000, MaxTokens: 32768, InputImages: true},
				{ID: "gpt-5.3-codex", Name: "GPT-5.3 Codex", Enabled: true, Reasoning: true, ContextWindow: 400_000, MaxTokens: 32768, InputImages: true},
			},
		},
		{
			ID:             "anthropic-compat",
			Name:           "Anthropic Compatible",
			API:            ProviderAPIAnthropic,
			BaseURL:        "https://api.anthropic.com",
			DefaultAgents:  RuntimeIDsSupportingProviderAPI(ProviderAPIAnthropic),
			KeyPlaceholder: "sk-ant-...",
			DefaultModels: []CustomModelEntry{
				{ID: "claude-sonnet-4-6", Name: "Claude Sonnet 4.6", Enabled: true, Reasoning: true, ContextWindow: 200_000, MaxTokens: 16384, InputImages: true},
				{ID: "claude-opus-4-6", Name: "Claude Opus 4.6", Enabled: true, Reasoning: true, ContextWindow: 200_000, MaxTokens: 16384, InputImages: true},
			},
		},
		{
			ID:             "openrouter",
			Name:           "OpenRouter",
			API:            ProviderAPIOpenAICompletions,
			BaseURL:        "https://openrouter.ai/api/v1",
			DefaultAgents:  RuntimeIDsSupportingProviderAPI(ProviderAPIOpenAICompletions),
			KeyPlaceholder: "sk-or-v1-...",
			DefaultModels: []CustomModelEntry{
				{ID: "openai/gpt-5.4", Name: "GPT-5.4", Enabled: true, Reasoning: true, ContextWindow: 400_000, MaxTokens: 32768, InputImages: true},
				{ID: "deepseek/deepseek-r1", Name: "DeepSeek R1", Enabled: true, Reasoning: true, ContextWindow: 128_000, MaxTokens: 16384},
			},
		},
		{
			ID:             "deepseek",
			Name:           "DeepSeek",
			API:            ProviderAPIOpenAICompletions,
			BaseURL:        "https://api.deepseek.com/v1",
			DefaultAgents:  RuntimeIDsSupportingProviderAPI(ProviderAPIOpenAICompletions),
			KeyPlaceholder: "sk-...",
			DefaultModels: []CustomModelEntry{
				{ID: "deepseek-chat", Name: "DeepSeek V3", Enabled: true, Reasoning: false, ContextWindow: 128_000, MaxTokens: 8192},
				{ID: "deepseek-reasoner", Name: "DeepSeek R1", Enabled: true, Reasoning: true, ContextWindow: 128_000, MaxTokens: 16384},
			},
		},
		{
			ID:             "google",
			Name:           "Google Gemini",
			API:            ProviderAPIGoogle,
			BaseURL:        "https://generativelanguage.googleapis.com/v1beta",
			DefaultAgents:  RuntimeIDsSupportingProviderAPI(ProviderAPIGoogle),
			KeyPlaceholder: "AIza...",
			DefaultModels: []CustomModelEntry{
				{ID: "gemini-2.5-pro", Name: "Gemini 2.5 Pro", Enabled: true, Reasoning: true, ContextWindow: 1_000_000, MaxTokens: 65536, InputImages: true},
				{ID: "gemini-2.5-flash", Name: "Gemini 2.5 Flash", Enabled: true, Reasoning: true, ContextWindow: 1_000_000, MaxTokens: 65536, InputImages: true},
			},
		},
		{
			ID:             "xai",
			Name:           "xAI",
			API:            ProviderAPIOpenAICompletions,
			BaseURL:        "https://api.x.ai/v1",
			DefaultAgents:  RuntimeIDsSupportingProviderAPI(ProviderAPIOpenAICompletions),
			KeyPlaceholder: "xai-...",
			DefaultModels: []CustomModelEntry{
				{ID: "grok-4", Name: "Grok 4", Enabled: true, Reasoning: true, ContextWindow: 256_000, MaxTokens: 16384, InputImages: true},
			},
		},
		{
			ID:             "siliconflow",
			Name:           "SiliconFlow",
			API:            ProviderAPIOpenAICompletions,
			BaseURL:        "https://api.siliconflow.cn/v1",
			DefaultAgents:  RuntimeIDsSupportingProviderAPI(ProviderAPIOpenAICompletions),
			KeyPlaceholder: "sk-...",
			DefaultModels: []CustomModelEntry{
				{ID: "deepseek-ai/DeepSeek-V3", Name: "DeepSeek V3", Enabled: true, Reasoning: false, ContextWindow: 128_000, MaxTokens: 8192},
			},
		},
		{
			ID:             "magpie",
			Name:           "Magpie (Local Gateway)",
			API:            ProviderAPIMagpie,
			BaseURL:        "http://127.0.0.1:3425",
			DefaultAgents:  RuntimeIDsSupportingProviderAPI(ProviderAPIMagpie),
			KeyPlaceholder: "magpie (local) or sk-magpie-...",
		},
		{
			ID:             "ollama",
			Name:           "Ollama (Local)",
			API:            ProviderAPIOpenAICompletions,
			BaseURL:        "http://localhost:11434/v1",
			DefaultAgents:  RuntimeIDsSupportingProviderAPI(ProviderAPIOpenAICompletions),
			KeyPlaceholder: "ollama",
			DefaultModels: []CustomModelEntry{
				{ID: "qwen2.5-coder:32b", Name: "Qwen 2.5 Coder 32B", Enabled: true, Reasoning: false, ContextWindow: 128_000, MaxTokens: 8192},
			},
		},
		{
			ID:             "custom",
			Name:           "Custom OpenAI Compatible",
			API:            ProviderAPIOpenAICompletions,
			BaseURL:        "https://api.example.com/v1",
			DefaultAgents:  RuntimeIDsSupportingProviderAPI(ProviderAPIOpenAICompletions),
			KeyPlaceholder: "sk-...",
		},
	}
}
