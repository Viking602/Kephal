package domain

import (
	"net/url"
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
	ProviderAPIMulti             ProviderAPI = "multi"
)

// multiProtocolWirePreference orders concrete wire protocols when selecting a
// provider-level default for a generic multi-protocol provider (`ProviderAPIMulti`).
var multiProtocolWirePreference = []ProviderAPI{
	ProviderAPIOpenAIResponses,
	ProviderAPIOpenAICompletions,
	ProviderAPIAnthropic,
	ProviderAPIGoogle,
}

// IsMultiProtocolProviderAPI reports whether api dynamically resolves a concrete
// wire protocol and endpoint per runtime / per model (such as Magpie or Multi-API).
func IsMultiProtocolProviderAPI(api ProviderAPI) bool {
	switch NormalizeProviderAPI(api) {
	case ProviderAPIMagpie, ProviderAPIMulti:
		return true
	default:
		return false
	}
}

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
	case "multi", "multi-protocol", "opencode-go", "opencode_go", "opencode":
		return ProviderAPIMulti
	default:
		return ProviderAPIOpenAICompletions
	}
}

// OpenCodeGoRootURL canonicalizes an OpenCode Go URL or path to its multi-protocol
// root (e.g. `https://opencode.ai/inference/go`), stripping protocol-specific suffixes
// and upgrading legacy `/zen/go` paths so per-runtime endpoints can be derived cleanly.
func OpenCodeGoRootURL(raw string) string {
	u := strings.TrimRight(strings.TrimSpace(raw), "/")
	if u == "" {
		return ""
	}
	low := strings.ToLower(u)
	for _, suf := range []string{
		"/openai/v1/chat/completions",
		"/openai/v1/responses",
		"/openai/v1/models",
		"/openai/v1",
		"/openai",
		"/anthropic/v1/messages",
		"/anthropic/v1/models",
		"/anthropic/v1",
		"/anthropic",
		"/google/v1beta/models",
		"/google/v1beta",
		"/google",
		"/v1/chat/completions",
		"/v1/responses",
		"/v1/messages",
		"/v1/models",
		"/v1beta",
		"/v1",
	} {
		if strings.HasSuffix(low, suf) {
			u = strings.TrimRight(u[:len(u)-len(suf)], "/")
			low = strings.ToLower(u)
			break
		}
	}
	if strings.HasSuffix(low, "/zen/go") {
		u = u[:len(u)-len("/zen/go")] + "/inference/go"
	}
	return strings.TrimRight(u, "/")
}

// OpenCodeGoBaseURLForAPI returns the canonical OpenCode Go base URL for wire protocol api.
func OpenCodeGoBaseURLForAPI(api ProviderAPI) string {
	const root = "https://opencode.ai/inference/go"
	switch NormalizeProviderAPI(api) {
	case ProviderAPIMulti:
		return root
	case ProviderAPIAnthropic:
		return root + "/anthropic"
	case ProviderAPIGoogle:
		return root + "/google/v1beta"
	default:
		return root + "/openai/v1"
	}
}

func isOpenCodeGoPath(path string) bool {
	low := strings.ToLower(strings.TrimSpace(path))
	return strings.HasPrefix(low, "/inference/go") || strings.HasPrefix(low, "/zen/go")
}

// DeriveMultiProtocolURLs derives concrete per-protocol endpoints from a multi-protocol
// provider's BaseURL for well-known dual/multi-protocol vendors as well as generic
// New API / One API relays.
func DeriveMultiProtocolURLs(rawURL string) map[ProviderAPI]string {
	uStr := strings.TrimRight(strings.TrimSpace(rawURL), "/")
	if uStr == "" {
		return nil
	}
	u, err := url.Parse(uStr)
	if err != nil || u.Scheme == "" || u.Host == "" {
		return nil
	}
	origin := u.Scheme + "://" + u.Host
	host := strings.ToLower(strings.TrimSpace(u.Hostname()))
	pathLow := strings.ToLower(strings.TrimSpace(u.Path))

	// 1. OpenCode Go (either hosted opencode.ai or local/test mirror using /inference/go or /zen/go).
	if ((host == "opencode.ai" || strings.HasSuffix(host, ".opencode.ai")) && isOpenCodeGoPath(pathLow)) ||
		isOpenCodeGoPath(pathLow) {
		root := OpenCodeGoRootURL(uStr)
		return map[ProviderAPI]string{
			ProviderAPIOpenAIResponses:   root + "/openai/v1",
			ProviderAPIOpenAICompletions: root + "/openai/v1",
			ProviderAPIAnthropic:         root + "/anthropic",
			ProviderAPIGoogle:            root + "/google/v1beta",
		}
	}

	// 2. Well-known dual-protocol cloud providers (OpenAI Chat + Anthropic Messages).
	switch {
	case host == "api.deepseek.com":
		return map[ProviderAPI]string{
			ProviderAPIOpenAICompletions: origin + "/v1",
			ProviderAPIAnthropic:         origin + "/anthropic",
		}
	case host == "openrouter.ai" || host == "www.openrouter.ai":
		return map[ProviderAPI]string{
			ProviderAPIOpenAICompletions: origin + "/api/v1",
			ProviderAPIAnthropic:         origin + "/api",
		}
	case host == "open.bigmodel.cn" || host == "api.z.ai":
		chatURL := origin + "/api/paas/v4"
		if strings.Contains(pathLow, "/coding") {
			chatURL = origin + "/api/coding/paas/v4"
		}
		return map[ProviderAPI]string{
			ProviderAPIOpenAICompletions: chatURL,
			ProviderAPIAnthropic:         origin + "/api/anthropic",
		}
	case host == "api.minimaxi.com" || host == "api.minimax.io":
		return map[ProviderAPI]string{
			ProviderAPIOpenAICompletions: origin + "/v1",
			ProviderAPIAnthropic:         origin + "/anthropic",
		}
	case (host == "api.kimi.com" || host == "api.kimi.ai") && strings.Contains(pathLow, "/coding"):
		return map[ProviderAPI]string{
			ProviderAPIOpenAICompletions: origin + "/coding/v1",
			ProviderAPIAnthropic:         origin + "/coding",
		}
	case host == "api.siliconflow.cn" || host == "api.siliconflow.com":
		return map[ProviderAPI]string{
			ProviderAPIOpenAICompletions: origin + "/v1",
			ProviderAPIAnthropic:         origin,
		}
	case host == "dashscope.aliyuncs.com" || strings.HasSuffix(host, ".dashscope.aliyuncs.com") || strings.HasSuffix(host, ".maas.aliyuncs.com"):
		return map[ProviderAPI]string{
			ProviderAPIOpenAICompletions: origin + "/compatible-mode/v1",
			ProviderAPIAnthropic:         origin + "/apps/anthropic",
		}
	}

	// 3. Generic multi-protocol relay (e.g. New API / One API): OpenAI at <root>/v1, Anthropic at <root>.
	root := MagpieBaseRootURL(uStr)
	if strings.HasSuffix(strings.ToLower(root), "/anthropic") {
		root = strings.TrimRight(root[:len(root)-len("/anthropic")], "/")
	}
	if root == "" {
		return nil
	}
	return map[ProviderAPI]string{
		ProviderAPIOpenAICompletions: root + "/v1",
		ProviderAPIAnthropic:         root,
	}
}

func urlHostLower(raw string) string {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return ""
	}
	return strings.ToLower(strings.TrimSpace(u.Host))
}

// ResolveMultiProtocolURLs returns the effective per-protocol endpoint map for a
// ProviderAPIMulti provider, combining host-aware derivation from BaseURL with any
// explicit ProtocolURLs overrides whose host still matches BaseURL.
func ResolveMultiProtocolURLs(p CustomModelProvider) map[ProviderAPI]string {
	derived := DeriveMultiProtocolURLs(p.BaseURL)
	if len(p.ProtocolURLs) == 0 {
		return derived
	}
	baseHost := urlHostLower(p.BaseURL)
	useExplicit := baseHost == ""
	if !useExplicit {
		for _, v := range p.ProtocolURLs {
			if urlHostLower(v) == baseHost {
				useExplicit = true
				break
			}
		}
	}
	if !useExplicit {
		return derived
	}
	out := make(map[ProviderAPI]string, len(derived)+len(p.ProtocolURLs))
	for k, v := range derived {
		out[k] = v
	}
	for k, v := range p.ProtocolURLs {
		norm := NormalizeProviderAPI(k)
		trimmed := strings.TrimRight(strings.TrimSpace(v), "/")
		if trimmed != "" && !IsMultiProtocolProviderAPI(norm) {
			out[norm] = trimmed
		}
	}
	return out
}

// MultiProtocolBaseURLForSwitch returns an adapted BaseURL when the user switches
// a provider's API protocol in Settings (e.g. Multi-API <-> Anthropic <-> OpenAI Chat).
func MultiProtocolBaseURLForSwitch(curURL string, curProtocolURLs map[ProviderAPI]string, nextAPI ProviderAPI) string {
	trimmed := strings.TrimSpace(curURL)
	if trimmed == "" {
		return ""
	}
	normNext := NormalizeProviderAPI(nextAPI)
	if normNext == ProviderAPIMulti {
		if IsOpenCodeGoURL(trimmed) {
			return OpenCodeGoRootURL(trimmed)
		}
		eps := ResolveMultiProtocolURLs(CustomModelProvider{API: ProviderAPIMulti, BaseURL: trimmed, ProtocolURLs: curProtocolURLs})
		if u := eps[ProviderAPIOpenAICompletions]; u != "" {
			return u
		}
		if u := eps[ProviderAPIOpenAIResponses]; u != "" {
			return u
		}
		return trimmed
	}
	eps := ResolveMultiProtocolURLs(CustomModelProvider{API: ProviderAPIMulti, BaseURL: trimmed, ProtocolURLs: curProtocolURLs})
	if u := eps[normNext]; u != "" {
		return u
	}
	return ""
}

// IsOpenCodeGoURL reports whether raw points at OpenCode's hosted Go / Console inference API.
func IsOpenCodeGoURL(raw string) bool {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || u.Host == "" {
		return false
	}
	host := strings.ToLower(strings.TrimSpace(u.Hostname()))
	if host != "opencode.ai" && !strings.HasSuffix(host, ".opencode.ai") {
		return false
	}
	path := strings.ToLower(strings.TrimSpace(u.Path))
	return strings.HasPrefix(path, "/inference/go") || strings.HasPrefix(path, "/zen/go")
}

// IsOpenCodeHostURL reports whether raw points at opencode.ai (Console or Go).
func IsOpenCodeHostURL(raw string) bool {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || u.Host == "" {
		return false
	}
	host := strings.ToLower(strings.TrimSpace(u.Hostname()))
	return host == "opencode.ai" || strings.HasSuffix(host, ".opencode.ai")
}

// OpenCodeConsoleBaseURL returns the OpenCode Console base URL (e.g.
// `https://opencode.ai/console`) matching providerBaseURL's origin so both
// production opencode.ai and loopback test mirrors derive their Console auth URL cleanly.
func OpenCodeConsoleBaseURL(providerBaseURL string) string {
	const defaultConsole = "https://opencode.ai/console"
	raw := strings.TrimSpace(providerBaseURL)
	if raw == "" {
		return defaultConsole
	}
	u, err := url.Parse(raw)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
		return defaultConsole
	}
	host := strings.ToLower(strings.TrimSpace(u.Hostname()))
	if host == "console.opencode.ai" {
		return defaultConsole
	}
	return u.Scheme + "://" + u.Host + "/console"
}

// ProviderAuthMode controls how a CustomModelProvider authenticates to its upstream API.
type ProviderAuthMode string

const (
	// ProviderAuthAPIKey authenticates with a static API key (literal or $ENV_VAR).
	// Empty value canonicalizes to API key mode for backward compatibility.
	ProviderAuthAPIKey ProviderAuthMode = ""
	// ProviderAuthOAuth authenticates via Kephal-managed OAuth 2.0 credentials
	// (e.g. OpenCode Console device authorization) routed through Kephal's local proxy.
	ProviderAuthOAuth ProviderAuthMode = "oauth"
)

// NormalizeProviderAuthMode canonicalizes a custom provider authentication mode.
func NormalizeProviderAuthMode(raw ProviderAuthMode) ProviderAuthMode {
	switch strings.ToLower(strings.TrimSpace(string(raw))) {
	case "oauth", "oauth2", "device", "browser":
		return ProviderAuthOAuth
	default:
		return ProviderAuthAPIKey
	}
}

// ProviderSupportsOAuth reports whether provider p supports Kephal-managed OAuth login
// alongside API key authentication (currently OpenCode Go / opencode.ai providers).
func ProviderSupportsOAuth(p CustomModelProvider) bool {
	id := strings.ToLower(strings.TrimSpace(p.ID))
	if id == "opencode-go" || strings.HasPrefix(id, "opencode-go-") || id == "opencode" {
		return true
	}
	if IsOpenCodeGoURL(p.BaseURL) || IsOpenCodeHostURL(p.BaseURL) {
		return true
	}
	if u, err := url.Parse(strings.TrimSpace(p.BaseURL)); err == nil && isOpenCodeGoPath(u.Path) {
		return true
	}
	return false
}

// IsOpenAIOfficialURL reports whether raw points at OpenAI's official API or ChatGPT hosts,
// which natively support multimodal function_call_output image arrays on Responses API.
func IsOpenAIOfficialURL(raw string) bool {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || u.Host == "" {
		return false
	}
	host := strings.ToLower(strings.TrimSpace(u.Hostname()))
	return host == "api.openai.com" || strings.HasSuffix(host, ".openai.com") ||
		host == "chatgpt.com" || strings.HasSuffix(host, ".chatgpt.com")
}

// CodexToolImageCompatMode controls how Kephal handles Codex multimodal image tool
// outputs (such as `view_image` returning `function_call_output.output` arrays with
// `input_image` parts) when talking to OpenAI Responses API gateways.
type CodexToolImageCompatMode string

const (
	// CodexToolImageCompatAuto proactively converts image tool outputs into a trailing
	// user message on known-strict gateways (such as OpenCode Go) and automatically
	// retries with conversion if another third-party Responses gateway rejects the
	// multimodal `function_call_output` schema with HTTP 400/422.
	CodexToolImageCompatAuto CodexToolImageCompatMode = ""
	// CodexToolImageCompatUserMessage always lifts `function_call_output` image parts
	// into a follow-up `user` message `input_image` while keeping `output` as a string.
	CodexToolImageCompatUserMessage CodexToolImageCompatMode = "user_message"
	// CodexToolImageCompatNative forwards Codex's native `function_call_output` payload
	// unmodified (still returning a readable error if upstream rejects the schema).
	CodexToolImageCompatNative CodexToolImageCompatMode = "native"
)

// NormalizeCodexToolImageCompat canonicalizes a Codex tool-image compatibility mode.
func NormalizeCodexToolImageCompat(mode CodexToolImageCompatMode) CodexToolImageCompatMode {
	switch strings.ToLower(strings.TrimSpace(string(mode))) {
	case "user_message", "user-message", "compat", "lift":
		return CodexToolImageCompatUserMessage
	case "native", "off", "passthrough", "disabled":
		return CodexToolImageCompatNative
	default:
		return CodexToolImageCompatAuto
	}
}

// CodexProviderNeedsResponsesCompatProxy reports whether a Codex-enabled provider whose
// resolved wire protocol is OpenAI Responses should route through Kephal's local
// loopback Responses compatibility proxy (`/_kephal/codex-provider/{id}`).
//
// Official OpenAI endpoints (`api.openai.com` / `chatgpt.com`) and local Magpie gateways
// stay direct by default unless the user explicitly opts into `user_message` mode;
// third-party Responses gateways (including OpenCode Go) route through the local proxy
// so multimodal tool outputs like `view_image` remain compatible without breaking sessions.
func CodexProviderNeedsResponsesCompatProxy(p CustomModelProvider) bool {
	norm := p.Clone()
	if !norm.SupportsRuntime("codex") || norm.ID == "" || len(norm.EnabledModelsForRuntime("codex")) == 0 {
		return false
	}
	effAPI, effURL, ok := ResolveProviderEndpointForRuntime(norm, "codex")
	if !ok || effURL == "" || effAPI != ProviderAPIOpenAIResponses {
		return false
	}
	mode := NormalizeCodexToolImageCompat(norm.CodexToolImageCompat)
	if mode == CodexToolImageCompatUserMessage || norm.UsesOAuth() {
		return true
	}
	if NormalizeProviderAPI(norm.API) == ProviderAPIMagpie || IsOpenAIOfficialURL(effURL) {
		return false
	}
	return true
}

// CodexProviderProactiveToolImageCompat reports whether Kephal should proactively lift
// `function_call_output` image arrays into a trailing user message before the first
// upstream request (avoiding a wasted HTTP 400 round-trip on gateways like OpenCode Go).
func CodexProviderProactiveToolImageCompat(p CustomModelProvider, upstreamURL string) bool {
	mode := NormalizeCodexToolImageCompat(p.CodexToolImageCompat)
	if mode == CodexToolImageCompatUserMessage {
		return true
	}
	if mode == CodexToolImageCompatNative {
		return false
	}
	if strings.EqualFold(strings.TrimSpace(p.ID), "opencode-go") ||
		IsOpenCodeGoURL(upstreamURL) ||
		IsOpenCodeHostURL(upstreamURL) ||
		IsOpenCodeGoURL(p.BaseURL) ||
		IsOpenCodeHostURL(p.BaseURL) {
		return true
	}
	if u, err := url.Parse(strings.TrimSpace(upstreamURL)); err == nil && isOpenCodeGoPath(u.Path) {
		return true
	}
	return false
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
	if !IsMultiProtocolProviderAPI(norm) {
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

// NormalizeAnthropicSDKBaseURL normalizes an Anthropic Messages base URL for SDKs
// (such as @anthropic-ai/sdk used by Pi) that automatically append `/v1/messages`.
func NormalizeAnthropicSDKBaseURL(raw string) string {
	u := strings.TrimRight(strings.TrimSpace(raw), "/")
	if u == "" {
		return ""
	}
	low := strings.ToLower(u)
	switch {
	case strings.HasSuffix(low, "/v1/messages"):
		u = u[:len(u)-len("/v1/messages")]
	case strings.HasSuffix(low, "/messages"):
		u = u[:len(u)-len("/messages")]
	case strings.HasSuffix(low, "/v1"):
		u = u[:len(u)-len("/v1")]
	}
	return strings.TrimRight(u, "/")
}

// ResolveProviderEndpointForRuntime resolves the concrete wire protocol and
// protocol-specific base URL for executing provider p under runtime rt.
func ResolveProviderEndpointForRuntime(p CustomModelProvider, rt string) (effectiveAPI ProviderAPI, baseURL string, ok bool) {
	effectiveAPI, ok = ResolveProviderAPIForRuntime(p.API, rt)
	if !ok {
		return "", "", false
	}
	rawURL := strings.TrimRight(strings.TrimSpace(p.BaseURL), "/")
	switch NormalizeProviderAPI(p.API) {
	case ProviderAPIMagpie:
		root := MagpieBaseRootURL(rawURL)
		if root == "" {
			return "", "", false
		}
		return magpieEndpointForWire(effectiveAPI, root), magpieURLForWire(effectiveAPI, root), true
	case ProviderAPIMulti:
		eps := ResolveMultiProtocolURLs(p)
		if len(eps) == 0 {
			return "", "", false
		}
		cap, hasCap := RuntimeCustomProviderCap(rt)
		if !hasCap || len(cap.SupportedAPIs) == 0 {
			return "", "", false
		}
		for _, cand := range multiProtocolWirePreference {
			if targetURL := strings.TrimSpace(eps[cand]); targetURL != "" && slices.Contains(cap.SupportedAPIs, cand) {
				return cand, targetURL, true
			}
		}
		return "", "", false
	default:
		return effectiveAPI, rawURL, true
	}
}

func magpieEndpointForWire(effectiveAPI ProviderAPI, _ string) ProviderAPI {
	return effectiveAPI
}

func magpieURLForWire(effectiveAPI ProviderAPI, root string) string {
	switch effectiveAPI {
	case ProviderAPIOpenAIResponses, ProviderAPIOpenAICompletions:
		return root + "/v1"
	case ProviderAPIAnthropic:
		return root
	case ProviderAPIGoogle:
		return root + "/v1beta"
	default:
		return root
	}
}

// ResolveMagpieModelEndpointForRuntime resolves the optimal concrete wire protocol and
// base URL for executing a specific model entry m on a multi-protocol provider p (Magpie
// or Multi-API such as OpenCode Go, DeepSeek, Zhipu GLM, MiniMax, OpenRouter, etc.) under runtime rt.
func ResolveMagpieModelEndpointForRuntime(p CustomModelProvider, m CustomModelEntry, rt string) (effectiveAPI ProviderAPI, baseURL string, ok bool) {
	normAPI := NormalizeProviderAPI(p.API)
	if !IsMultiProtocolProviderAPI(normAPI) {
		return ResolveProviderEndpointForRuntime(p, rt)
	}
	cap, hasCap := RuntimeCustomProviderCap(rt)
	if !hasCap || len(cap.SupportedAPIs) == 0 {
		return "", "", false
	}
	switch normAPI {
	case ProviderAPIMagpie:
		root := MagpieBaseRootURL(p.BaseURL)
		if root == "" {
			return "", "", false
		}
		if m.PrefersAnthropicNative() && slices.Contains(cap.SupportedAPIs, ProviderAPIAnthropic) {
			return ProviderAPIAnthropic, root, true
		}
	case ProviderAPIMulti:
		eps := ResolveMultiProtocolURLs(p)
		if len(eps) == 0 {
			return "", "", false
		}
		if prefAPI, hasPref := m.PreferredNativeAPI(); hasPref && slices.Contains(cap.SupportedAPIs, prefAPI) {
			if targetURL := strings.TrimSpace(eps[prefAPI]); targetURL != "" {
				return prefAPI, targetURL, true
			}
		}
		if strings.Contains(strings.ToLower(strings.TrimSpace(m.ID)), "claude") && slices.Contains(cap.SupportedAPIs, ProviderAPIAnthropic) {
			if targetURL := strings.TrimSpace(eps[ProviderAPIAnthropic]); targetURL != "" {
				return ProviderAPIAnthropic, targetURL, true
			}
		}
	}
	return ResolveProviderEndpointForRuntime(p, rt)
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

var canonicalEffortOrder = []EffortLevel{
	EffortLow,
	EffortMedium,
	EffortHigh,
	EffortXHigh,
	EffortMax,
}

// NormalizeEffortLevels deduplicates and orders valid reasoning effort levels.
func NormalizeEffortLevels(raw []EffortLevel) []EffortLevel {
	if len(raw) == 0 {
		return nil
	}
	have := make(map[EffortLevel]bool, len(raw))
	for _, item := range raw {
		norm := EffortLevel(strings.ToLower(strings.TrimSpace(string(item))))
		switch norm {
		case EffortLow, EffortMedium, EffortHigh, EffortXHigh, EffortMax:
			have[norm] = true
		}
	}
	if len(have) == 0 {
		return nil
	}
	out := make([]EffortLevel, 0, len(have))
	for _, lv := range canonicalEffortOrder {
		if have[lv] {
			out = append(out, lv)
		}
	}
	return out
}

// CustomModelEntry defines one selectable model belonging to a CustomModelProvider.
type CustomModelEntry struct {
	ID                 string              `json:"id"`
	Name               string              `json:"name,omitempty"`
	Enabled            bool                `json:"enabled"`
	Reasoning          bool                `json:"reasoning,omitempty"`
	Efforts            []EffortLevel       `json:"efforts,omitempty"` // Optional explicit reasoning effort levels (e.g., from Magpie or user config).
	ServiceTiers       []ServiceTierOption `json:"service_tiers,omitempty"`
	DefaultServiceTier ServiceTier         `json:"default_service_tier,omitempty"`
	ContextWindow      int64               `json:"context_window,omitempty"`
	MaxTokens          int64               `json:"max_tokens,omitempty"`
	InputImages        bool                `json:"input_images,omitempty"`
	ToolCalling        *bool               `json:"tool_calling,omitempty"`     // Optional explicit tool/function calling support; nil infers from model family.
	OwnedBy            string              `json:"owned_by,omitempty"`         // Optional upstream vendor ID (e.g., from /v1/models).
	IsGroup            bool                `json:"is_group,omitempty"`         // True for multi-upstream routing groups.
	NativeEndpoints    []string            `json:"native_endpoints,omitempty"` // Optional native_endpoints hint (e.g. ["/v1/messages"]).
	Agents             []string            `json:"agents,omitempty"`           // Optional override within runtimes supporting parent API; empty inherits provider.Agents.
}

// ModelCapabilities summarizes the resolved runtime capabilities of a model for UI cards & filtering.
type ModelCapabilities struct {
	Reasoning       bool
	Efforts         []EffortLevel
	Vision          bool
	ToolCalling     bool
	ContextWindow   int64
	MaxOutputTokens int64
	ServiceTiers    []ServiceTierOption
	HasFastTier     bool
	HasUltrafast    bool
	IsGroup         bool
	NativeProtocol  string
}

// InferModelReasoning predicts whether a model supports extended reasoning / chain-of-thought.
func InferModelReasoning(id string) bool {
	low := strings.ToLower(strings.TrimSpace(id))
	if low == "" {
		return false
	}
	for _, kw := range []string{
		"gpt-5", "gpt-6", "o1", "o3", "o4", "codex", "reasoner", "deepseek-r1", "deepseek-v4", "r1-",
		"thinking", "qwq", "qwen3", "qwen-3", "qwen4", "qwen-4", "claude-3-7", "claude-3.7", "claude-sonnet-4",
		"claude-opus-4", "claude-haiku-4", "claude-opus-5", "claude-sonnet-5", "claude-haiku-5",
		"gemini-2.5", "gemini-3", "gemini-4", "grok-3-mini", "grok-4", "glm-4.7", "glm-5",
		"kimi-k2", "kimi-k3", "kimi-for-coding", "minimax-m2", "minimax-m1", "minimax-m3", "minimax-m4", "mimo-v2",
	} {
		if strings.Contains(low, kw) {
			return true
		}
	}
	return false
}

// InferModelVision predicts whether a model accepts image / multimodal visual input.
func InferModelVision(id string) bool {
	low := strings.ToLower(strings.TrimSpace(id))
	if low == "" {
		return false
	}
	for _, kw := range []string{
		"gpt-4o", "gpt-4.1", "gpt-5", "gpt-6", "o3", "o4", "codex",
		"claude-", "sonnet", "opus", "haiku",
		"gemini-", "grok-4", "grok-2-vision", "vision", "-vl", "vl-",
		"pixtral", "llama-4", "llama4", "glm-4v", "glm-4.5v", "kimi-vl", "qvq", "doubao-1-5-vision",
	} {
		if strings.Contains(low, kw) {
			return true
		}
	}
	return false
}

// InferModelToolCalling predicts whether a model supports structured tool / function calling.
func InferModelToolCalling(id string) bool {
	low := strings.ToLower(strings.TrimSpace(id))
	if low == "" {
		return false
	}
	for _, noTool := range []string{
		"embedding", "embed-", "whisper", "tts-", "dall-e", "gpt-image",
		"moderation", "rerank", "babbage", "davinci", "transcribe", "o1-preview", "o1-mini",
	} {
		if strings.Contains(low, noTool) {
			return false
		}
	}
	return true
}

// InferModelMaxOutput predicts a typical maximum output token capacity when not advertised explicitly.
func InferModelMaxOutput(id string) int64 {
	low := strings.ToLower(strings.TrimSpace(id))
	switch {
	case strings.Contains(low, "gemini-2.5"), strings.Contains(low, "gemini-3"), strings.Contains(low, "gemini-4"):
		return 65_536
	case strings.Contains(low, "gpt-5"), strings.Contains(low, "gpt-6"), strings.Contains(low, "codex"), strings.Contains(low, "o3"), strings.Contains(low, "o4"):
		return 32_768
	case strings.Contains(low, "claude-opus-4"), strings.Contains(low, "claude-sonnet-4"), strings.Contains(low, "claude-opus-5"), strings.Contains(low, "claude-sonnet-5"):
		return 32_768
	case strings.Contains(low, "claude-3-7"), strings.Contains(low, "claude-3.7"), strings.Contains(low, "claude-haiku-4"):
		return 16_384
	case strings.Contains(low, "kimi"):
		return 32_768
	case strings.Contains(low, "deepseek-reasoner"), strings.Contains(low, "deepseek-r1"), strings.Contains(low, "glm-4.7"), strings.Contains(low, "glm-5"), strings.Contains(low, "minimax"), strings.Contains(low, "grok-4"):
		return 16_384
	case strings.Contains(low, "deepseek-chat"), strings.Contains(low, "gpt-4o"), strings.Contains(low, "gpt-4.1"), strings.Contains(low, "qwen"), strings.Contains(low, "mistral"), strings.Contains(low, "llama"):
		return 8_192
	default:
		return 0
	}
}

// SupportsToolCalling reports whether this custom model entry supports tool/function calling.
func (m CustomModelEntry) SupportsToolCalling() bool {
	if m.ToolCalling != nil {
		return *m.ToolCalling
	}
	return InferModelToolCalling(m.ID)
}

// ResolveCapabilities computes the full capability summary for a CustomModelEntry.
func (m CustomModelEntry) ResolveCapabilities(api ProviderAPI) ModelCapabilities {
	efforts := m.EffectiveEfforts()
	ctxWin := m.ContextWindow
	if ctxWin <= 0 {
		ctxWin = InferModelContextWindow("pi", m.ID)
	}
	maxOut := m.MaxTokens
	if maxOut <= 0 {
		maxOut = InferModelMaxOutput(m.ID)
	}
	hasFast, hasUltrafast := false, false
	for _, st := range m.ServiceTiers {
		switch NormalizeServiceTier(st.Tier) {
		case TierFast:
			hasFast = true
		case TierUltrafast:
			hasUltrafast = true
		}
	}
	nativeProto := ""
	switch NormalizeProviderAPI(api) {
	case ProviderAPIMagpie:
		if m.PrefersAnthropicNative() {
			nativeProto = "Anthropic"
		}
	case ProviderAPIMulti:
		if prefAPI, ok := m.PreferredNativeAPI(); ok {
			switch prefAPI {
			case ProviderAPIAnthropic:
				nativeProto = "Anthropic"
			case ProviderAPIOpenAIResponses:
				nativeProto = "Responses"
			case ProviderAPIOpenAICompletions:
				nativeProto = "OpenAI Chat"
			case ProviderAPIGoogle:
				nativeProto = "Gemini"
			}
		}
	}
	return ModelCapabilities{
		Reasoning:       m.Reasoning || len(efforts) > 0,
		Efforts:         efforts,
		Vision:          m.InputImages,
		ToolCalling:     m.SupportsToolCalling(),
		ContextWindow:   ctxWin,
		MaxOutputTokens: maxOut,
		ServiceTiers:    m.ServiceTiers,
		HasFastTier:     hasFast,
		HasUltrafast:    hasUltrafast,
		IsGroup:         m.IsRoutingGroup(),
		NativeProtocol:  nativeProto,
	}
}

// ResolveCapabilities computes the full capability summary for a live ModelInfo.
func (m ModelInfo) ResolveCapabilities(rt string) ModelCapabilities {
	probeID := strings.TrimSpace(m.ResolvedID)
	if probeID == "" {
		probeID = strings.TrimSpace(m.ID)
	}
	efforts := NormalizeEffortLevels(m.Efforts)
	reasoning := len(efforts) > 0 || InferModelReasoning(probeID)
	if m.Reasoning != nil {
		reasoning = *m.Reasoning || len(efforts) > 0
	}
	vision := InferModelVision(probeID)
	if m.InputImages != nil {
		vision = *m.InputImages
	}
	tools := InferModelToolCalling(probeID)
	if m.ToolCalling != nil {
		tools = *m.ToolCalling
	}
	var ctxWin int64
	if m.ContextWindow != nil && m.ContextWindow.Default > 0 {
		ctxWin = m.ContextWindow.Default
	} else {
		ctxWin = InferModelContextWindow(rt, probeID)
	}
	maxOut := m.MaxTokens
	if maxOut <= 0 {
		maxOut = InferModelMaxOutput(probeID)
	}
	hasFast, hasUltrafast := false, false
	for _, st := range m.ServiceTiers {
		switch NormalizeServiceTier(st.Tier) {
		case TierFast:
			hasFast = true
		case TierUltrafast:
			hasUltrafast = true
		}
	}
	lowID := strings.ToLower(probeID)
	isGroup := strings.HasPrefix(lowID, "group/") || strings.HasPrefix(lowID, "auto/")
	return ModelCapabilities{
		Reasoning:       reasoning,
		Efforts:         efforts,
		Vision:          vision,
		ToolCalling:     tools,
		ContextWindow:   ctxWin,
		MaxOutputTokens: maxOut,
		ServiceTiers:    m.ServiceTiers,
		HasFastTier:     hasFast,
		HasUltrafast:    hasUltrafast,
		IsGroup:         isGroup,
	}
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
	out.OwnedBy = strings.TrimSpace(m.OwnedBy)
	out.IsGroup = out.IsRoutingGroup()
	out.Efforts = NormalizeEffortLevels(m.Efforts)
	if len(out.Efforts) > 0 {
		out.Reasoning = true
	}
	if len(m.ServiceTiers) > 0 {
		seenTier := make(map[ServiceTier]bool, len(m.ServiceTiers))
		tiers := make([]ServiceTierOption, 0, len(m.ServiceTiers))
		for _, opt := range m.ServiceTiers {
			normTier := NormalizeServiceTier(opt.Tier)
			if normTier == TierDefault || seenTier[normTier] {
				continue
			}
			seenTier[normTier] = true
			name := strings.TrimSpace(opt.Name)
			if name == "" {
				switch normTier {
				case TierFast:
					name = "Fast"
				case TierUltrafast:
					name = "Ultrafast"
				default:
					name = "Standard"
				}
			}
			tiers = append(tiers, ServiceTierOption{
				Tier:        normTier,
				Name:        name,
				Description: strings.TrimSpace(opt.Description),
			})
		}
		out.ServiceTiers = tiers
	} else {
		out.ServiceTiers = nil
	}
	out.DefaultServiceTier = NormalizeServiceTier(m.DefaultServiceTier)
	if len(m.NativeEndpoints) > 0 {
		seenEp := make(map[string]bool, len(m.NativeEndpoints))
		eps := make([]string, 0, len(m.NativeEndpoints))
		for _, rawEp := range m.NativeEndpoints {
			ep := strings.ToLower(strings.TrimSpace(rawEp))
			if ep != "" && !seenEp[ep] {
				seenEp[ep] = true
				eps = append(eps, ep)
			}
		}
		out.NativeEndpoints = eps
	} else {
		out.NativeEndpoints = nil
	}
	if m.ToolCalling != nil {
		v := *m.ToolCalling
		out.ToolCalling = &v
	}
	out.Agents = NormalizeCustomModelAgents(api, m.Agents)
	return out
}

// SupportsServiceTier reports whether this custom model entry advertises tier.
func (m CustomModelEntry) SupportsServiceTier(tier ServiceTier) bool {
	norm := NormalizeServiceTier(tier)
	if norm == TierDefault || norm == TierStandard {
		return true
	}
	for _, opt := range m.ServiceTiers {
		if NormalizeServiceTier(opt.Tier) == norm {
			return true
		}
	}
	return false
}

// EffectiveEfforts returns the model's supported reasoning effort levels.
func (m CustomModelEntry) EffectiveEfforts() []EffortLevel {
	if norm := NormalizeEffortLevels(m.Efforts); len(norm) > 0 {
		return norm
	}
	if m.Reasoning {
		return []EffortLevel{EffortLow, EffortMedium, EffortHigh}
	}
	return nil
}

// IsRoutingGroup reports whether this model entry represents a Magpie routing group.
func (m CustomModelEntry) IsRoutingGroup() bool {
	if m.IsGroup {
		return true
	}
	lowID := strings.ToLower(strings.TrimSpace(m.ID))
	if strings.HasPrefix(lowID, "group/") || strings.HasPrefix(lowID, "auto/") {
		return true
	}
	return strings.EqualFold(strings.TrimSpace(m.OwnedBy), "group")
}

// PrefersAnthropicNative reports whether Magpie metadata indicates this model is served
// natively over Anthropic Messages (`/v1/messages`) without native OpenAI Responses.
func (m CustomModelEntry) PrefersAnthropicNative() bool {
	if len(m.NativeEndpoints) == 0 {
		return false
	}
	hasMessages := false
	hasResponses := false
	for _, ep := range m.NativeEndpoints {
		switch strings.ToLower(strings.TrimSpace(ep)) {
		case "/v1/messages", "anthropic-messages", "anthropic_messages":
			hasMessages = true
		case "/v1/responses", "responses", "openai-responses":
			hasResponses = true
		}
	}
	return hasMessages && !hasResponses
}

// PreferredNativeAPI returns the first recognized wire protocol declared in NativeEndpoints
// (ordered by upstream recommendation, such as OpenCode Go's `recommended_api`).
func (m CustomModelEntry) PreferredNativeAPI() (ProviderAPI, bool) {
	for _, ep := range m.NativeEndpoints {
		switch strings.ToLower(strings.TrimSpace(ep)) {
		case "/v1/messages", "messages", "anthropic-messages", "anthropic_messages":
			return ProviderAPIAnthropic, true
		case "/v1/responses", "responses", "openai-responses":
			return ProviderAPIOpenAIResponses, true
		case "/v1/chat/completions", "chat-completions", "openai-completions":
			return ProviderAPIOpenAICompletions, true
		case "/v1beta/generatecontent", "generate-content", "interactions", "google-generative-ai":
			return ProviderAPIGoogle, true
		}
	}
	return "", false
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
	ID                   string                   `json:"id"`
	Name                 string                   `json:"name"`
	API                  ProviderAPI              `json:"api"`
	BaseURL              string                   `json:"base_url"`
	ProtocolURLs         map[ProviderAPI]string   `json:"protocol_urls,omitempty"`
	AuthMode             ProviderAuthMode         `json:"auth_mode,omitempty"`
	APIKey               string                   `json:"api_key,omitempty"`
	Headers              map[string]string        `json:"headers,omitempty"`
	CodexToolImageCompat CodexToolImageCompatMode `json:"codex_tool_image_compat,omitempty"`
	Enabled              bool                     `json:"enabled"`
	Agents               []string                 `json:"agents,omitempty"` // Target agents within eligible runtimes
	Models               []CustomModelEntry       `json:"models,omitempty"`
}

// UsesOAuth reports whether provider p is configured to authenticate via Kephal-managed OAuth.
func (p CustomModelProvider) UsesOAuth() bool {
	return NormalizeProviderAuthMode(p.AuthMode) == ProviderAuthOAuth
}

// Clone returns a normalized deep copy of CustomModelProvider.
func (p CustomModelProvider) Clone() CustomModelProvider {
	api := NormalizeProviderAPI(p.API)
	baseURL := strings.TrimRight(strings.TrimSpace(p.BaseURL), "/")
	switch api {
	case ProviderAPIMagpie:
		if baseURL != "" {
			baseURL = MagpieBaseRootURL(baseURL)
		}
	case ProviderAPIMulti:
		if baseURL != "" && IsOpenCodeGoURL(baseURL) {
			baseURL = OpenCodeGoRootURL(baseURL)
		}
	}
	out := CustomModelProvider{
		ID:                   SanitizeProviderSlug(p.ID),
		Name:                 strings.TrimSpace(p.Name),
		API:                  api,
		BaseURL:              baseURL,
		AuthMode:             NormalizeProviderAuthMode(p.AuthMode),
		APIKey:               strings.TrimSpace(p.APIKey),
		CodexToolImageCompat: NormalizeCodexToolImageCompat(p.CodexToolImageCompat),
		Enabled:              p.Enabled,
		Agents:               NormalizeCustomProviderAgents(api, p.Agents),
	}
	if len(p.ProtocolURLs) > 0 {
		out.ProtocolURLs = make(map[ProviderAPI]string, len(p.ProtocolURLs))
		for k, v := range p.ProtocolURLs {
			normK := NormalizeProviderAPI(k)
			trimmedV := strings.TrimRight(strings.TrimSpace(v), "/")
			if trimmedV != "" && !IsMultiProtocolProviderAPI(normK) {
				out.ProtocolURLs[normK] = trimmedV
			}
		}
		if len(out.ProtocolURLs) == 0 {
			out.ProtocolURLs = nil
		}
	}
	if out.Name == "" {
		out.Name = out.ID
	}
	if out.ID == "" && (out.Name != "" || out.BaseURL != "") {
		out.ID = SuggestProviderSlug(out.Name, out.BaseURL)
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

// SuggestProviderSlug derives a valid lowercase provider ID slug from a user-entered
// display name (which may contain non-ASCII characters) and optional BaseURL host.
func SuggestProviderSlug(name, baseURL string) string {
	if slug := SanitizeProviderSlug(name); slug != "" {
		return slug
	}
	rawURL := strings.TrimSpace(baseURL)
	if rawURL != "" {
		if u, err := url.Parse(rawURL); err == nil && u.Host != "" {
			host := strings.ToLower(strings.TrimSpace(u.Hostname()))
			host = strings.TrimPrefix(host, "api.")
			host = strings.TrimPrefix(host, "www.")
			if host == "127.0.0.1" || host == "localhost" || host == "::1" {
				if port := u.Port(); port != "" {
					return SanitizeProviderSlug("local-" + port)
				}
				return "local"
			}
			parts := strings.Split(host, ".")
			if len(parts) >= 2 {
				if slug := SanitizeProviderSlug(parts[0]); slug != "" {
					return slug
				}
			}
			if slug := SanitizeProviderSlug(host); slug != "" {
				return slug
			}
		}
	}
	return "custom"
}

// CustomModelQualifiedID returns the unambiguous `<providerID>/<modelID>` identifier
// used in Kephal's model picker and thread model selection.
func CustomModelQualifiedID(providerID, modelID string) string {
	pid := SanitizeProviderSlug(providerID)
	mid := strings.TrimSpace(modelID)
	if pid == "" {
		return mid
	}
	if mid == "" {
		return pid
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
	return "kephal_" + slug, "KEPHAL_PROVIDER_" + strings.ToUpper(slug) + "_API_KEY"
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
	// 2. Fall back to a unique bare ID, including saved selections with the old
	// prefix format when the upstream model ID already started with its provider ID.
	var provider CustomModelProvider
	var model CustomModelEntry
	found := false
	for _, p := range providers {
		if !p.SupportsRuntime(rt) {
			continue
		}
		for _, m := range p.Models {
			if m.SupportsRuntime(p, rt) && strings.EqualFold(m.ID, q) {
				if found {
					return CustomModelProvider{}, CustomModelEntry{}, false
				}
				provider, model, found = p, m, true
			}
		}
	}
	return provider, model, found
}

// ToModelInfo converts a CustomModelEntry under provider p into a Kephal ModelInfo.
func (m CustomModelEntry) ToModelInfo(p CustomModelProvider, rt string) ModelInfo {
	qid := CustomModelQualifiedID(p.ID, m.ID)
	name := strings.TrimSpace(m.Name)
	if name == "" {
		name = m.ID
	}
	efforts := m.EffectiveEfforts()
	var defEffort EffortLevel
	if len(efforts) > 0 {
		switch {
		case slices.Contains(efforts, EffortMedium):
			defEffort = EffortMedium
		case slices.Contains(efforts, EffortHigh):
			defEffort = EffortHigh
		default:
			defEffort = efforts[0]
		}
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
	var serviceTiers []ServiceTierOption
	var defTier ServiceTier
	if RuntimeSupportsSpeed(rt) && len(m.ServiceTiers) > 0 {
		serviceTiers = slices.Clone(m.ServiceTiers)
		defTier = NormalizeServiceTier(m.DefaultServiceTier)
		if defTier == TierDefault {
			defTier = TierStandard
		}
	}
	reasoning := m.Reasoning || len(efforts) > 0
	vision := m.InputImages
	tools := m.SupportsToolCalling()
	return ModelInfo{
		ID:                 qid,
		Name:               name,
		CustomProviderID:   p.ID,
		ResolvedID:         m.ID,
		Description:        desc,
		Efforts:            efforts,
		DefaultEffort:      defEffort,
		ServiceTiers:       serviceTiers,
		DefaultServiceTier: defTier,
		ContextWindow:      cwInfo,
		MaxTokens:          m.MaxTokens,
		Reasoning:          &reasoning,
		InputImages:        &vision,
		ToolCalling:        &tools,
	}
}

// MergeConfiguredModelCatalog overlays the saved provider models for one runtime.
// Replace previously projected entries so edits take effect even while a CLI
// probe is in flight or has no native models to report.
func MergeConfiguredModelCatalog(rt string, base []ModelInfo, providers []CustomModelProvider) []ModelInfo {
	models := make([]ModelInfo, 0, len(base))
	idxByID := make(map[string]int, len(base))
	var customDefault string
	for _, m := range base {
		if m.CustomProviderID == "" {
			idxByID[strings.ToLower(m.ID)] = len(models)
			models = append(models, m)
		} else if m.IsDefault {
			customDefault = strings.ToLower(m.ID)
		}
	}
	for _, p := range providers {
		if IsUnsupportedProviderAPI(p.API) {
			continue
		}
		for _, m := range p.EnabledModelsForRuntime(rt) {
			item := m.ToModelInfo(p, rt)
			key := strings.ToLower(item.ID)
			item.IsDefault = key == customDefault
			if idx, exists := idxByID[key]; exists {
				item.IsDefault = item.IsDefault || models[idx].IsDefault
				models[idx] = item
			} else {
				idxByID[key] = len(models)
				models = append(models, item)
			}
		}
	}
	return models
}

// CustomProviderPreset describes a one-click provider template.
type CustomProviderPreset struct {
	ID             string
	Name           string
	Category       string // Legacy metadata ("anthropic" | "openai" | "gateway" | "local")
	API            ProviderAPI
	BaseURL        string
	ProtocolURLs   map[ProviderAPI]string
	DefaultAgents  []string
	DefaultModels  []CustomModelEntry
	KeyPlaceholder string
}

// BuiltinProviderPresets returns ready-to-use model provider templates with
// default execution agents resolved dynamically from runtime capabilities.
// Dual/multi-protocol vendors (OpenCode Go, DeepSeek, OpenRouter, Zhipu GLM,
// Kimi Coding, MiniMax, SiliconFlow, Qwen DashScope, New API / One API, Magpie)
// are unified into single entries that automatically route each compatible agent
// and model to its corresponding protocol endpoint.
func BuiltinProviderPresets() []CustomProviderPreset {
	anthropicAgents := RuntimeIDsSupportingProviderAPI(ProviderAPIAnthropic)
	responsesAgents := RuntimeIDsSupportingProviderAPI(ProviderAPIOpenAIResponses)
	chatAgents := RuntimeIDsSupportingProviderAPI(ProviderAPIOpenAICompletions)
	googleAgents := RuntimeIDsSupportingProviderAPI(ProviderAPIGoogle)
	magpieAgents := RuntimeIDsSupportingProviderAPI(ProviderAPIMagpie)
	multiAgents := RuntimeIDsSupportingProviderAPI(ProviderAPIMulti)

	return []CustomProviderPreset{
		{
			ID:             "openai",
			Name:           "OpenAI",
			Category:       "openai",
			API:            ProviderAPIOpenAIResponses,
			BaseURL:        "https://api.openai.com/v1",
			DefaultAgents:  responsesAgents,
			KeyPlaceholder: "sk-...",
			DefaultModels: []CustomModelEntry{
				{ID: "gpt-5.4", Name: "GPT-5.4", Enabled: true, Reasoning: true, Efforts: []EffortLevel{EffortLow, EffortMedium, EffortHigh, EffortXHigh}, ContextWindow: 400_000, MaxTokens: 32768, InputImages: true},
				{ID: "gpt-5.3-codex", Name: "GPT-5.3 Codex", Enabled: true, Reasoning: true, Efforts: []EffortLevel{EffortLow, EffortMedium, EffortHigh, EffortXHigh}, ContextWindow: 400_000, MaxTokens: 32768, InputImages: true},
			},
		},
		{
			ID:             "anthropic-compat",
			Name:           "Anthropic",
			Category:       "anthropic",
			API:            ProviderAPIAnthropic,
			BaseURL:        "https://api.anthropic.com",
			DefaultAgents:  anthropicAgents,
			KeyPlaceholder: "sk-ant-...",
			DefaultModels: []CustomModelEntry{
				{ID: "claude-sonnet-4-6", Name: "Claude Sonnet 4.6", Enabled: true, Reasoning: true, Efforts: []EffortLevel{EffortLow, EffortMedium, EffortHigh, EffortMax}, ContextWindow: 200_000, MaxTokens: 16384, InputImages: true},
				{ID: "claude-opus-4-6", Name: "Claude Opus 4.6", Enabled: true, Reasoning: true, Efforts: []EffortLevel{EffortLow, EffortMedium, EffortHigh, EffortMax}, ContextWindow: 200_000, MaxTokens: 16384, InputImages: true},
			},
		},
		{
			ID:             "opencode-go",
			Name:           "OpenCode Go",
			Category:       "openai",
			API:            ProviderAPIMulti,
			BaseURL:        OpenCodeGoBaseURLForAPI(ProviderAPIMulti),
			DefaultAgents:  multiAgents,
			KeyPlaceholder: "oc_sk_...",
			DefaultModels: []CustomModelEntry{
				{ID: "kimi-k3.1-pro", Name: "Kimi K3.1 Pro", Enabled: true, Reasoning: true, Efforts: []EffortLevel{EffortLow, EffortHigh, EffortMax}, ContextWindow: 1_048_576, MaxTokens: 1_048_576, InputImages: true, NativeEndpoints: []string{"/v1/chat/completions"}},
				{ID: "glm-5.4", Name: "GLM-5.4", Enabled: true, Reasoning: true, Efforts: []EffortLevel{EffortLow, EffortHigh, EffortMax}, ContextWindow: 1_000_000, MaxTokens: 131_072, InputImages: true, NativeEndpoints: []string{"/v1/chat/completions"}},
				{ID: "minimax-m4", Name: "MiniMax M4", Enabled: true, Reasoning: true, Efforts: []EffortLevel{EffortLow, EffortMedium, EffortHigh, EffortXHigh, EffortMax}, ContextWindow: 1_000_000, MaxTokens: 262_144, InputImages: true, NativeEndpoints: []string{"/v1/chat/completions", "/v1/messages"}},
				{ID: "deepseek-v4.1-flash", Name: "DeepSeek V4.1 Flash", Enabled: true, Reasoning: true, Efforts: []EffortLevel{EffortLow, EffortHigh, EffortMax}, ContextWindow: 1_000_000, MaxTokens: 384_000, InputImages: true, NativeEndpoints: []string{"/v1/chat/completions"}},
				{ID: "gpt-6-luna", Name: "GPT-6 Luna", Enabled: true, Reasoning: true, Efforts: []EffortLevel{EffortLow, EffortMedium, EffortHigh, EffortXHigh, EffortMax}, ContextWindow: 1_050_000, MaxTokens: 128_000, InputImages: true, NativeEndpoints: []string{"/v1/responses"}},
				{ID: "claude-haiku-5-5", Name: "Claude Haiku 5.5", Enabled: true, Reasoning: true, Efforts: []EffortLevel{EffortLow, EffortMedium, EffortHigh, EffortXHigh, EffortMax}, ContextWindow: 1_000_000, MaxTokens: 128_000, InputImages: true, NativeEndpoints: []string{"/v1/messages"}},
			},
		},
		{
			ID:             "google",
			Name:           "Google Gemini",
			Category:       "openai",
			API:            ProviderAPIGoogle,
			BaseURL:        "https://generativelanguage.googleapis.com/v1beta",
			DefaultAgents:  googleAgents,
			KeyPlaceholder: "AIza...",
			DefaultModels: []CustomModelEntry{
				{ID: "gemini-2.5-pro", Name: "Gemini 2.5 Pro", Enabled: true, Reasoning: true, ContextWindow: 1_000_000, MaxTokens: 65536, InputImages: true},
				{ID: "gemini-2.5-flash", Name: "Gemini 2.5 Flash", Enabled: true, Reasoning: true, ContextWindow: 1_000_000, MaxTokens: 65536, InputImages: true},
			},
		},
		{
			ID:             "deepseek",
			Name:           "DeepSeek",
			Category:       "openai",
			API:            ProviderAPIMulti,
			BaseURL:        "https://api.deepseek.com/v1",
			DefaultAgents:  multiAgents,
			KeyPlaceholder: "sk-...",
			DefaultModels: []CustomModelEntry{
				{ID: "deepseek-chat", Name: "DeepSeek V3", Enabled: true, Reasoning: false, ContextWindow: 128_000, MaxTokens: 8192},
				{ID: "deepseek-reasoner", Name: "DeepSeek R1", Enabled: true, Reasoning: true, ContextWindow: 128_000, MaxTokens: 16384},
			},
		},
		{
			ID:             "openrouter",
			Name:           "OpenRouter",
			Category:       "openai",
			API:            ProviderAPIMulti,
			BaseURL:        "https://openrouter.ai/api/v1",
			DefaultAgents:  multiAgents,
			KeyPlaceholder: "sk-or-v1-...",
			DefaultModels: []CustomModelEntry{
				{ID: "openai/gpt-5.4", Name: "GPT-5.4", Enabled: true, Reasoning: true, ContextWindow: 400_000, MaxTokens: 32768, InputImages: true},
				{ID: "deepseek/deepseek-r1", Name: "DeepSeek R1", Enabled: true, Reasoning: true, ContextWindow: 128_000, MaxTokens: 16384},
			},
		},
		{
			ID:             "zhipu",
			Name:           "Zhipu GLM",
			Category:       "openai",
			API:            ProviderAPIMulti,
			BaseURL:        "https://open.bigmodel.cn/api/paas/v4",
			DefaultAgents:  multiAgents,
			KeyPlaceholder: "sk-...",
			DefaultModels: []CustomModelEntry{
				{ID: "glm-4.7", Name: "GLM-4.7", Enabled: true, Reasoning: true, ContextWindow: 200_000, MaxTokens: 16384},
			},
		},
		{
			ID:             "kimi",
			Name:           "Kimi Coding",
			Category:       "openai",
			API:            ProviderAPIMulti,
			BaseURL:        "https://api.kimi.com/coding/v1",
			DefaultAgents:  multiAgents,
			KeyPlaceholder: "sk-kimi-...",
			DefaultModels: []CustomModelEntry{
				{ID: "kimi-for-coding", Name: "Kimi for Coding", Enabled: true, Reasoning: true, ContextWindow: 256_000, MaxTokens: 32768},
			},
		},
		{
			ID:             "minimax",
			Name:           "MiniMax",
			Category:       "openai",
			API:            ProviderAPIMulti,
			BaseURL:        "https://api.minimaxi.com/v1",
			DefaultAgents:  multiAgents,
			KeyPlaceholder: "sk-...",
			DefaultModels: []CustomModelEntry{
				{ID: "MiniMax-M2.5", Name: "MiniMax M2.5", Enabled: true, Reasoning: true, ContextWindow: 204_800, MaxTokens: 16384},
			},
		},
		{
			ID:             "qwen",
			Name:           "Qwen (DashScope)",
			Category:       "openai",
			API:            ProviderAPIMulti,
			BaseURL:        "https://dashscope.aliyuncs.com/compatible-mode/v1",
			DefaultAgents:  multiAgents,
			KeyPlaceholder: "sk-...",
			DefaultModels: []CustomModelEntry{
				{ID: "qwen3-coder-plus", Name: "Qwen3 Coder Plus", Enabled: true, Reasoning: true, ContextWindow: 256_000, MaxTokens: 16384},
				{ID: "qwen-vl-max", Name: "Qwen VL Max", Enabled: true, Reasoning: false, ContextWindow: 128_000, MaxTokens: 8192, InputImages: true},
			},
		},
		{
			ID:             "volcengine",
			Name:           "Volcengine Ark",
			Category:       "openai",
			API:            ProviderAPIOpenAICompletions,
			BaseURL:        "https://ark.cn-beijing.volces.com/api/v3",
			DefaultAgents:  chatAgents,
			KeyPlaceholder: "ark-...",
			DefaultModels: []CustomModelEntry{
				{ID: "doubao-seed-1-6", Name: "Doubao Seed 1.6", Enabled: true, Reasoning: true, ContextWindow: 256_000, MaxTokens: 16384, InputImages: true},
			},
		},
		{
			ID:             "siliconflow",
			Name:           "SiliconFlow",
			Category:       "openai",
			API:            ProviderAPIMulti,
			BaseURL:        "https://api.siliconflow.cn/v1",
			DefaultAgents:  multiAgents,
			KeyPlaceholder: "sk-...",
			DefaultModels: []CustomModelEntry{
				{ID: "deepseek-ai/DeepSeek-V3", Name: "DeepSeek V3", Enabled: true, Reasoning: false, ContextWindow: 128_000, MaxTokens: 8192},
			},
		},
		{
			ID:             "xai",
			Name:           "xAI",
			Category:       "openai",
			API:            ProviderAPIOpenAICompletions,
			BaseURL:        "https://api.x.ai/v1",
			DefaultAgents:  chatAgents,
			KeyPlaceholder: "xai-...",
			DefaultModels: []CustomModelEntry{
				{ID: "grok-4", Name: "Grok 4", Enabled: true, Reasoning: true, ContextWindow: 256_000, MaxTokens: 16384, InputImages: true},
			},
		},
		{
			ID:             "groq",
			Name:           "Groq",
			Category:       "openai",
			API:            ProviderAPIOpenAICompletions,
			BaseURL:        "https://api.groq.com/openai/v1",
			DefaultAgents:  chatAgents,
			KeyPlaceholder: "gsk_...",
			DefaultModels: []CustomModelEntry{
				{ID: "llama-3.3-70b-versatile", Name: "Llama 3.3 70B", Enabled: true, Reasoning: false, ContextWindow: 128_000, MaxTokens: 8192},
			},
		},
		{
			ID:             "mistral",
			Name:           "Mistral",
			Category:       "openai",
			API:            ProviderAPIOpenAICompletions,
			BaseURL:        "https://api.mistral.ai/v1",
			DefaultAgents:  chatAgents,
			KeyPlaceholder: "sk-...",
			DefaultModels: []CustomModelEntry{
				{ID: "devstral-medium-latest", Name: "Devstral Medium", Enabled: true, Reasoning: false, ContextWindow: 128_000, MaxTokens: 16384},
			},
		},
		{
			ID:             "ollama",
			Name:           "Ollama (Local)",
			Category:       "local",
			API:            ProviderAPIOpenAICompletions,
			BaseURL:        "http://localhost:11434/v1",
			DefaultAgents:  chatAgents,
			KeyPlaceholder: "ollama",
			DefaultModels: []CustomModelEntry{
				{ID: "qwen2.5-coder:32b", Name: "Qwen 2.5 Coder 32B", Enabled: true, Reasoning: false, ContextWindow: 128_000, MaxTokens: 8192},
			},
		},
		{
			ID:             "lmstudio",
			Name:           "LM Studio (Local)",
			Category:       "local",
			API:            ProviderAPIOpenAICompletions,
			BaseURL:        "http://127.0.0.1:1234/v1",
			DefaultAgents:  chatAgents,
			KeyPlaceholder: "lm-studio",
		},
		{
			ID:             "vllm",
			Name:           "vLLM (Self-hosted)",
			Category:       "local",
			API:            ProviderAPIOpenAICompletions,
			BaseURL:        "http://127.0.0.1:8000/v1",
			DefaultAgents:  chatAgents,
			KeyPlaceholder: "EMPTY",
		},
		{
			ID:             "newapi",
			Name:           "New API / One API",
			Category:       "gateway",
			API:            ProviderAPIMulti,
			BaseURL:        "https://your-relay.example.com/v1",
			DefaultAgents:  multiAgents,
			KeyPlaceholder: "sk-...",
		},
		{
			ID:             "magpie",
			Name:           "Magpie (Local Gateway)",
			Category:       "gateway",
			API:            ProviderAPIMagpie,
			BaseURL:        "http://127.0.0.1:3425",
			DefaultAgents:  magpieAgents,
			KeyPlaceholder: "magpie (local) or sk-magpie-...",
		},
		{
			ID:             "custom-anthropic",
			Name:           "Custom Anthropic Compatible",
			Category:       "local",
			API:            ProviderAPIAnthropic,
			BaseURL:        "https://api.example.com",
			DefaultAgents:  anthropicAgents,
			KeyPlaceholder: "sk-ant-...",
		},
		{
			ID:             "custom-responses",
			Name:           "Custom Codex Responses",
			Category:       "local",
			API:            ProviderAPIOpenAIResponses,
			BaseURL:        "https://api.example.com/v1",
			DefaultAgents:  responsesAgents,
			KeyPlaceholder: "sk-...",
		},
		{
			ID:             "custom",
			Name:           "Custom OpenAI Compatible",
			Category:       "local",
			API:            ProviderAPIOpenAICompletions,
			BaseURL:        "https://api.example.com/v1",
			DefaultAgents:  chatAgents,
			KeyPlaceholder: "sk-...",
		},
	}
}
