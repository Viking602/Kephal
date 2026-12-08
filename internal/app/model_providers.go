package app

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"sort"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

// FetchProviderModelsParams parameterizes the `providers.fetch_models` RPC.
type FetchProviderModelsParams struct {
	ProviderID string                  `json:"provider_id,omitempty"`
	API        domain.ProviderAPI      `json:"api"`
	BaseURL    string                  `json:"base_url"`
	AuthMode   domain.ProviderAuthMode `json:"auth_mode,omitempty"`
	APIKey     string                  `json:"api_key,omitempty"`
	Headers    map[string]string       `json:"headers,omitempty"`
}

// FetchProviderModelsResult returns models discovered from a remote provider's `/models` endpoint.
type FetchProviderModelsResult struct {
	Models        []domain.CustomModelEntry `json:"models,omitempty"`
	MagpieVersion string                    `json:"magpie_version,omitempty"`
	GroupCount    int                       `json:"group_count,omitempty"`
	Error         string                    `json:"error,omitempty"`
}

// TestProviderConnectionParams parameterizes the `providers.test_connection` RPC.
type TestProviderConnectionParams struct {
	ProviderID string                  `json:"provider_id,omitempty"`
	API        domain.ProviderAPI      `json:"api"`
	BaseURL    string                  `json:"base_url"`
	AuthMode   domain.ProviderAuthMode `json:"auth_mode,omitempty"`
	APIKey     string                  `json:"api_key,omitempty"`
	Headers    map[string]string       `json:"headers,omitempty"`
	TestModel  string                  `json:"test_model,omitempty"`
}

// TestProviderConnectionResult summarizes live endpoint connectivity and latency.
type TestProviderConnectionResult struct {
	OK          bool   `json:"ok"`
	LatencyMs   int64  `json:"latency_ms"`
	ModelCount  int    `json:"model_count,omitempty"`
	GroupCount  int    `json:"group_count,omitempty"`
	Version     string `json:"version,omitempty"`
	SampleModel string `json:"sample_model,omitempty"`
	Error       string `json:"error,omitempty"`
}

var providerFetchClient = &http.Client{Timeout: 12 * time.Second}

func (a *App) fetchProviderModels(ctx context.Context, p FetchProviderModelsParams) FetchProviderModelsResult {
	if domain.NormalizeProviderAuthMode(p.AuthMode) != domain.ProviderAuthOAuth {
		return FetchProviderModels(ctx, p)
	}
	tok, orgID, err := a.openCodeOAuth.ResolveBearerToken(ctx, p.ProviderID, p.BaseURL, "")
	if err != nil {
		return FetchProviderModelsResult{Error: err.Error()}
	}
	res := FetchProviderModels(ctx, withOAuthFetchParams(p, tok, orgID))
	if strings.HasPrefix(res.Error, "HTTP 401:") {
		if refreshed, nextOrg, rerr := a.openCodeOAuth.ResolveBearerToken(ctx, p.ProviderID, p.BaseURL, tok); rerr == nil && refreshed != "" {
			res = FetchProviderModels(ctx, withOAuthFetchParams(p, refreshed, nextOrg))
		}
	}
	return res
}

func (a *App) testProviderConnection(ctx context.Context, p TestProviderConnectionParams) TestProviderConnectionResult {
	if domain.NormalizeProviderAuthMode(p.AuthMode) != domain.ProviderAuthOAuth {
		return TestProviderConnection(ctx, p)
	}
	started := time.Now()
	tok, orgID, err := a.openCodeOAuth.ResolveBearerToken(ctx, p.ProviderID, p.BaseURL, "")
	if err != nil {
		return TestProviderConnectionResult{
			OK:        false,
			LatencyMs: max(int64(1), time.Since(started).Milliseconds()),
			Error:     err.Error(),
		}
	}
	res := TestProviderConnection(ctx, withOAuthTestParams(p, tok, orgID))
	if !res.OK && strings.HasPrefix(res.Error, "HTTP 401:") {
		if refreshed, nextOrg, rerr := a.openCodeOAuth.ResolveBearerToken(ctx, p.ProviderID, p.BaseURL, tok); rerr == nil && refreshed != "" {
			res = TestProviderConnection(ctx, withOAuthTestParams(p, refreshed, nextOrg))
		}
	}
	return res
}

func withOAuthFetchParams(p FetchProviderModelsParams, accessToken, orgID string) FetchProviderModelsParams {
	out := p
	out.APIKey = accessToken
	out.Headers = cloneHeadersWithOrg(p.Headers, orgID)
	return out
}

func withOAuthTestParams(p TestProviderConnectionParams, accessToken, orgID string) TestProviderConnectionParams {
	out := p
	out.APIKey = accessToken
	out.Headers = cloneHeadersWithOrg(p.Headers, orgID)
	return out
}

func cloneHeadersWithOrg(src map[string]string, orgID string) map[string]string {
	out := make(map[string]string, len(src)+1)
	for k, v := range src {
		if !strings.EqualFold(strings.TrimSpace(k), "authorization") && !strings.EqualFold(strings.TrimSpace(k), "x-opencode-org-id") {
			out[k] = v
		}
	}
	if strings.TrimSpace(orgID) != "" {
		out["x-opencode-org-id"] = strings.TrimSpace(orgID)
	}
	return out
}

// TestProviderConnection verifies endpoint reachability and credentials
// against the provider's `/models` listing endpoint (and `/api/hello` for Magpie).
func TestProviderConnection(ctx context.Context, p TestProviderConnectionParams) TestProviderConnectionResult {
	started := time.Now()
	if domain.IsUnsupportedProviderAPI(p.API) {
		return TestProviderConnectionResult{Error: fmt.Sprintf("Protocol %q is not supported by any registered runtime.", p.API)}
	}
	if domain.NormalizeProviderAPI(p.API) == domain.ProviderAPIMagpie {
		st := ProbeMagpie(ctx, p.BaseURL, "custom", false, p.APIKey, p.Headers, 12*time.Second)
		elapsed := max(int64(1), time.Since(started).Milliseconds())
		if !st.Running || st.Error != "" {
			errMsg := st.Error
			if errMsg == "" {
				errMsg = "Magpie gateway is not reachable."
			}
			return TestProviderConnectionResult{
				OK:        false,
				LatencyMs: elapsed,
				Error:     errMsg,
			}
		}
		sample := ""
		if len(st.Models) > 0 {
			sample = st.Models[0].ID
		}
		return TestProviderConnectionResult{
			OK:          true,
			LatencyMs:   elapsed,
			ModelCount:  st.ModelCount,
			GroupCount:  st.GroupCount,
			Version:     st.Version,
			SampleModel: sample,
		}
	}
	res := FetchProviderModels(ctx, FetchProviderModelsParams{
		ProviderID: p.ProviderID,
		API:        p.API,
		BaseURL:    p.BaseURL,
		AuthMode:   p.AuthMode,
		APIKey:     p.APIKey,
		Headers:    p.Headers,
	})
	elapsed := max(int64(1), time.Since(started).Milliseconds())
	if res.Error != "" {
		return TestProviderConnectionResult{
			OK:        false,
			LatencyMs: elapsed,
			Error:     res.Error,
		}
	}
	sample := ""
	if len(res.Models) > 0 {
		sample = res.Models[0].ID
	}
	return TestProviderConnectionResult{
		OK:          true,
		LatencyMs:   elapsed,
		ModelCount:  len(res.Models),
		GroupCount:  res.GroupCount,
		Version:     res.MagpieVersion,
		SampleModel: sample,
	}
}

// FetchProviderModels queries an OpenAI-compatible, Anthropic, or Google Gemini `/models`
// endpoint and converts discovered models into CustomModelEntry items ready for selection.
func FetchProviderModels(ctx context.Context, p FetchProviderModelsParams) FetchProviderModelsResult {
	baseURL := strings.TrimRight(strings.TrimSpace(p.BaseURL), "/")
	if baseURL == "" {
		return FetchProviderModelsResult{Error: "Base URL is required."}
	}
	u, err := url.Parse(baseURL)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
		return FetchProviderModelsResult{Error: "Base URL must be a valid http:// or https:// URL."}
	}

	if domain.IsUnsupportedProviderAPI(p.API) {
		return FetchProviderModelsResult{Error: fmt.Sprintf("Protocol %q is not supported by any registered runtime.", p.API)}
	}
	api := domain.NormalizeProviderAPI(p.API)
	isOAuth := domain.NormalizeProviderAuthMode(p.AuthMode) == domain.ProviderAuthOAuth
	apiKey := strings.TrimSpace(p.APIKey)
	if !isOAuth {
		apiKey = agent.ResolveAPIKeyRef(p.APIKey, os.Environ())
	}

	endpoint := u.JoinPath("models")
	switch api {
	case domain.ProviderAPIGoogle:
		if apiKey != "" && !isOAuth {
			query := endpoint.Query()
			query.Set("key", apiKey)
			endpoint.RawQuery = query.Encode()
		}
	case domain.ProviderAPIAnthropic:
		root := domain.NormalizeAnthropicSDKBaseURL(u.Path)
		endpoint = u.JoinPath()
		endpoint.Path, endpoint.RawPath = root+"/v1/models", ""
	case domain.ProviderAPIMagpie:
		endpoint = u.JoinPath()
		endpoint.Path, endpoint.RawPath = domain.MagpieBaseRootURL(u.Path)+"/v1/models", ""
		apiKey = domain.ResolveMagpieAuthToken(apiKey, "kephal")
	case domain.ProviderAPIMulti:
		pathLow := strings.ToLower(strings.TrimSpace(u.Path))
		if domain.IsOpenCodeGoURL(baseURL) || strings.HasPrefix(pathLow, "/inference/go") || strings.HasPrefix(pathLow, "/zen/go") {
			endpoint = u.JoinPath()
			endpoint.Path, endpoint.RawPath = domain.OpenCodeGoRootURL(u.Path)+"/v1/models", ""
		} else {
			eps := domain.ResolveMultiProtocolURLs(domain.CustomModelProvider{API: api, BaseURL: baseURL})
			target := strings.TrimSpace(eps[domain.ProviderAPIOpenAIResponses])
			if target == "" {
				target = strings.TrimSpace(eps[domain.ProviderAPIOpenAICompletions])
			}
			if target != "" {
				if parsed, perr := url.Parse(target); perr == nil && parsed.Host != "" {
					endpoint = parsed.JoinPath("models")
				}
			} else if anth := strings.TrimSpace(eps[domain.ProviderAPIAnthropic]); anth != "" {
				if parsed, perr := url.Parse(anth); perr == nil && parsed.Host != "" {
					root := domain.NormalizeAnthropicSDKBaseURL(parsed.Path)
					endpoint = parsed.JoinPath()
					endpoint.Path, endpoint.RawPath = root+"/v1/models", ""
				}
			}
		}
	}

	reqCtx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()

	doRequest := func(useAnthropicBearer bool) (*http.Response, []byte, error) {
		req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, endpoint.String(), nil)
		if err != nil {
			return nil, nil, err
		}
		req.Header.Set("Accept", "application/json")
		if domain.IsOpenCodeHostURL(baseURL) {
			req.Header.Set("User-Agent", magpieClientUserAgent)
		}
		switch api {
		case domain.ProviderAPIGoogle:
			if isOAuth && apiKey != "" {
				req.Header.Set("Authorization", "Bearer "+apiKey)
			}
		case domain.ProviderAPIAnthropic:
			req.Header.Set("anthropic-version", "2023-06-01")
			if apiKey != "" {
				if isOAuth || useAnthropicBearer {
					req.Header.Set("Authorization", "Bearer "+apiKey)
				} else {
					req.Header.Set("x-api-key", apiKey)
				}
			}
		case domain.ProviderAPIMagpie:
			req.Header.Set("User-Agent", magpieClientUserAgent)
			if apiKey != "" {
				req.Header.Set("Authorization", "Bearer "+apiKey)
			}
		case domain.ProviderAPIMulti:
			if apiKey != "" {
				req.Header.Set("Authorization", "Bearer "+apiKey)
			}
		default:
			if apiKey != "" {
				req.Header.Set("Authorization", "Bearer "+apiKey)
			}
		}
		for k, v := range p.Headers {
			kk := strings.TrimSpace(k)
			if kk != "" && strings.TrimSpace(v) != "" {
				req.Header.Set(kk, strings.TrimSpace(v))
			}
		}
		resp, err := providerFetchClient.Do(req)
		if err != nil {
			var requestErr *url.Error
			if errors.As(err, &requestErr) {
				err = requestErr.Err // The Gemini URL can contain an API key.
			}
			return nil, nil, err
		}
		defer resp.Body.Close()
		body, err := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
		return resp, body, err
	}

	var models []domain.CustomModelEntry
	seenModels, seenCursors := make(map[string]bool), make(map[string]bool)
	useAnthropicBearer := false
	for {
		resp, body, err := doRequest(useAnthropicBearer)
		if err != nil {
			return FetchProviderModelsResult{Error: err.Error()}
		}
		// Keep the accepted auth scheme on all subsequent pages.
		if api == domain.ProviderAPIAnthropic && apiKey != "" && !useAnthropicBearer &&
			(resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden) &&
			!hasHeaderKeyFold(p.Headers, "Authorization") {
			if next, content, retryErr := doRequest(true); retryErr == nil && next.StatusCode >= 200 && next.StatusCode < 300 {
				resp, body, useAnthropicBearer = next, content, true
			}
		}
		if resp.StatusCode < 200 || resp.StatusCode >= 300 {
			msg := strings.TrimSpace(string(body))
			if len(msg) > 220 {
				msg = msg[:220] + "…"
			}
			if msg == "" {
				msg = resp.Status
			}
			return FetchProviderModelsResult{Error: fmt.Sprintf("HTTP %d: %s", resp.StatusCode, msg)}
		}

		page, parseErr := parseFetchedModels(api, body)
		if parseErr != nil {
			return FetchProviderModelsResult{Error: parseErr.Error()}
		}
		for _, m := range page {
			key := strings.ToLower(m.ID)
			if !seenModels[key] {
				seenModels[key] = true
				models = append(models, m)
			}
		}
		key, cursor := providerCatalogCursor(api, body)
		if key == "" {
			break
		}
		if cursor == "" || seenCursors[cursor] {
			return FetchProviderModelsResult{Error: "The provider returned an invalid model pagination cursor."}
		}
		seenCursors[cursor] = true
		query := endpoint.Query()
		query.Set(key, cursor)
		endpoint.RawQuery = query.Encode()
	}
	if len(models) == 0 {
		if api == domain.ProviderAPIMagpie {
			return FetchProviderModelsResult{Error: "Magpie is reachable, but no models are currently enabled in Magpie."}
		}
		return FetchProviderModelsResult{Error: "Endpoint returned no models."}
	}
	groups := 0
	for _, m := range models {
		if m.IsRoutingGroup() {
			groups++
		}
	}
	return FetchProviderModelsResult{Models: models, GroupCount: groups}
}

func providerCatalogCursor(api domain.ProviderAPI, body []byte) (key, cursor string) {
	switch api {
	case domain.ProviderAPIAnthropic:
		var page struct {
			HasMore bool   `json:"has_more"`
			LastID  string `json:"last_id"`
		}
		if json.Unmarshal(body, &page) == nil && page.HasMore {
			return "after_id", page.LastID
		}
	case domain.ProviderAPIGoogle:
		var page struct {
			NextPageToken string `json:"nextPageToken"`
		}
		if json.Unmarshal(body, &page) == nil && page.NextPageToken != "" {
			return "pageToken", page.NextPageToken
		}
	}
	return "", ""
}

func hasHeaderKeyFold(headers map[string]string, target string) bool {
	for k := range headers {
		if strings.EqualFold(strings.TrimSpace(k), target) {
			return true
		}
	}
	return false
}

type flexibleCapability struct {
	Supported *bool
	Efforts   []string
}

func (f *flexibleCapability) UnmarshalJSON(data []byte) error {
	trimmed := strings.TrimSpace(string(data))
	if trimmed == "" || trimmed == "null" {
		return nil
	}
	var b bool
	if err := json.Unmarshal(data, &b); err == nil {
		f.Supported = &b
		return nil
	}
	var obj struct {
		Supported *bool    `json:"supported"`
		Enabled   *bool    `json:"enabled"`
		Effort    []string `json:"effort"`
		Efforts   []string `json:"efforts"`
	}
	if err := json.Unmarshal(data, &obj); err == nil {
		if obj.Supported != nil {
			f.Supported = obj.Supported
		} else if obj.Enabled != nil {
			f.Supported = obj.Enabled
		}
		if len(obj.Effort) > 0 {
			f.Efforts = obj.Effort
		} else if len(obj.Efforts) > 0 {
			f.Efforts = obj.Efforts
		}
		return nil
	}
	return nil
}

func isNonChatModelType(raw string) bool {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "embedding", "embeddings", "decision", "audio", "image", "moderation", "rerank":
		return true
	default:
		return false
	}
}

func containsImageModality(list []string) bool {
	for _, s := range list {
		low := strings.ToLower(strings.TrimSpace(s))
		if low == "image" || strings.HasPrefix(low, "image/") {
			return true
		}
	}
	return false
}

func parseFetchedModels(api domain.ProviderAPI, body []byte) ([]domain.CustomModelEntry, error) {
	seen := make(map[string]bool)
	var all []domain.CustomModelEntry
	var filtered []domain.CustomModelEntry

	add := func(entry domain.CustomModelEntry, reasonOverride, visionOverride, toolOverride *bool) {
		id := strings.TrimSpace(entry.ID)
		if id == "" {
			return
		}
		low := strings.ToLower(id)
		if seen[low] {
			return
		}
		seen[low] = true
		entry.ID = id
		entry.Name = strings.TrimSpace(entry.Name)
		if entry.Name == "" {
			entry.Name = id
		}
		if entry.ContextWindow <= 0 {
			entry.ContextWindow = domain.InferModelContextWindow("pi", id)
		}
		if entry.MaxTokens <= 0 {
			entry.MaxTokens = domain.InferModelMaxOutput(id)
		}
		entry.Efforts = domain.NormalizeEffortLevels(entry.Efforts)
		reasoning := domain.InferModelReasoning(id)
		if reasonOverride != nil {
			reasoning = *reasonOverride
		}
		if len(entry.Efforts) > 0 {
			reasoning = true
		}
		vision := domain.InferModelVision(id)
		if visionOverride != nil {
			vision = *visionOverride
		}
		if toolOverride != nil {
			v := *toolOverride
			entry.ToolCalling = &v
		}
		entry.Enabled = true
		entry.Reasoning = reasoning
		entry.InputImages = vision
		entry.OwnedBy = strings.TrimSpace(entry.OwnedBy)
		entry.IsGroup = entry.IsRoutingGroup()
		all = append(all, entry)
		if !isNonChatUtilityModel(low) {
			filtered = append(filtered, entry)
		}
	}

	switch api {
	case domain.ProviderAPIGoogle:
		var doc struct {
			Models []struct {
				Name                       string   `json:"name"`
				DisplayName                string   `json:"displayName"`
				InputTokenLimit            int64    `json:"inputTokenLimit"`
				OutputTokenLimit           int64    `json:"outputTokenLimit"`
				SupportedGenerationMethods []string `json:"supportedGenerationMethods"`
			} `json:"models"`
		}
		if err := json.Unmarshal(body, &doc); err != nil {
			return nil, fmt.Errorf("failed to parse Gemini models response: %w", err)
		}
		for _, m := range doc.Models {
			if len(m.SupportedGenerationMethods) > 0 && !containsStringFold(m.SupportedGenerationMethods, "generateContent") {
				continue
			}
			id := strings.TrimPrefix(strings.TrimSpace(m.Name), "models/")
			add(domain.CustomModelEntry{
				ID:            id,
				Name:          m.DisplayName,
				ContextWindow: m.InputTokenLimit,
				MaxTokens:     m.OutputTokenLimit,
				OwnedBy:       "google",
			}, nil, nil, nil)
		}
	default:
		var doc struct {
			Data []struct {
				ID                       string   `json:"id"`
				Name                     string   `json:"name"`
				DisplayName              string   `json:"display_name"`
				MagpieLabel              string   `json:"magpie_label"`
				OwnedBy                  string   `json:"owned_by"`
				Kind                     string   `json:"kind"`
				Type                     string   `json:"type"`
				ContextLength            int64    `json:"context_length"`
				ContextWindow            int64    `json:"context_window"`
				MaxInputTokens           int64    `json:"max_input_tokens"`
				MaxOutputTokens          int64    `json:"max_output_tokens"`
				MaxTokens                int64    `json:"max_tokens"`
				Limit                    *struct {
					Context int64 `json:"context"`
					Output  int64 `json:"output"`
				} `json:"limit"`
				Reasoning                *bool    `json:"reasoning"`
				SupportsReasoning        *bool    `json:"supports_reasoning"`
				SupportsVision           *bool    `json:"supports_vision"`
				SupportsFunctionCalling  *bool    `json:"supports_function_calling"`
				SupportedParameters      []string `json:"supported_parameters"`
				ReasoningLevels          []string `json:"reasoning_levels"`
				SupportedReasoningLevels []struct {
					Effort string `json:"effort"`
				} `json:"supported_reasoning_levels"`
				ServiceTiers []struct {
					ID          string `json:"id"`
					Name        string `json:"name"`
					Description string `json:"description"`
				} `json:"service_tiers"`
				AdditionalSpeedTiers []string       `json:"additional_speed_tiers"`
				DefaultServiceTier   string         `json:"default_service_tier"`
				NativeEndpoints      []string       `json:"native_endpoints"`
				RecommendedAPI       string         `json:"recommended_api"`
				API                  map[string]any `json:"api"`
				Modalities           *struct {
					Input []string `json:"input"`
				} `json:"modalities"`
				Architecture *struct {
					InputModalities []string `json:"input_modalities"`
				} `json:"architecture"`
				TopProvider *struct {
					ContextLength       int64 `json:"context_length"`
					MaxCompletionTokens int64 `json:"max_completion_tokens"`
				} `json:"top_provider"`
				Capabilities *struct {
					Vision          *flexibleCapability `json:"vision"`
					Reasoning       *flexibleCapability `json:"reasoning"`
					Tools           *flexibleCapability `json:"tools"`
					FunctionCalling *flexibleCapability `json:"function_calling"`
				} `json:"capabilities"`
			} `json:"data"`
			Models []struct {
				ID   string `json:"id"`
				Name string `json:"name"`
			} `json:"models"`
		}
		if err := json.Unmarshal(body, &doc); err != nil {
			return nil, fmt.Errorf("failed to parse models response: %w", err)
		}
		for _, m := range doc.Data {
			if kind := strings.TrimSpace(m.Kind); kind != "" && !strings.EqualFold(kind, "chat") {
				continue
			}
			if isNonChatModelType(m.Type) {
				continue
			}
			name := strings.TrimSpace(m.MagpieLabel)
			if name == "" {
				name = strings.TrimSpace(m.DisplayName)
			}
			if name == "" {
				name = strings.TrimSpace(m.Name)
			}
			ctxWin := m.ContextWindow
			if ctxWin <= 0 {
				ctxWin = m.ContextLength
			}
			if ctxWin <= 0 {
				ctxWin = m.MaxInputTokens
			}
			if ctxWin <= 0 && m.Limit != nil {
				ctxWin = m.Limit.Context
			}
			if ctxWin <= 0 && m.TopProvider != nil {
				ctxWin = m.TopProvider.ContextLength
			}
			maxTok := m.MaxOutputTokens
			if maxTok <= 0 {
				maxTok = m.MaxTokens
			}
			if maxTok <= 0 && m.Limit != nil {
				maxTok = m.Limit.Output
			}
			if maxTok <= 0 && m.TopProvider != nil {
				maxTok = m.TopProvider.MaxCompletionTokens
			}
			var rawEfforts []domain.EffortLevel
			for _, lv := range m.ReasoningLevels {
				if s := strings.TrimSpace(lv); s != "" {
					rawEfforts = append(rawEfforts, domain.EffortLevel(s))
				}
			}
			if len(rawEfforts) == 0 {
				for _, item := range m.SupportedReasoningLevels {
					if s := strings.TrimSpace(item.Effort); s != "" {
						rawEfforts = append(rawEfforts, domain.EffortLevel(s))
					}
				}
			}
			if len(rawEfforts) == 0 && m.Capabilities != nil && m.Capabilities.Reasoning != nil {
				for _, lv := range m.Capabilities.Reasoning.Efforts {
					if s := strings.TrimSpace(lv); s != "" {
						rawEfforts = append(rawEfforts, domain.EffortLevel(s))
					}
				}
			}
			efforts := domain.NormalizeEffortLevels(rawEfforts)
			var reasonOverride *bool
			switch {
			case m.Reasoning != nil:
				r := *m.Reasoning || len(efforts) > 0
				reasonOverride = &r
			case m.SupportsReasoning != nil:
				r := *m.SupportsReasoning || len(efforts) > 0
				reasonOverride = &r
			case m.Capabilities != nil && m.Capabilities.Reasoning != nil && m.Capabilities.Reasoning.Supported != nil:
				r := *m.Capabilities.Reasoning.Supported || len(efforts) > 0
				reasonOverride = &r
			case containsStringFold(m.SupportedParameters, "reasoning") || containsStringFold(m.SupportedParameters, "include_reasoning"):
				r := true
				reasonOverride = &r
			case len(efforts) > 0:
				r := true
				reasonOverride = &r
			}
			var visionOverride *bool
			switch {
			case m.Modalities != nil && len(m.Modalities.Input) > 0:
				v := containsImageModality(m.Modalities.Input)
				visionOverride = &v
			case m.Architecture != nil && len(m.Architecture.InputModalities) > 0:
				v := containsImageModality(m.Architecture.InputModalities)
				visionOverride = &v
			case m.SupportsVision != nil:
				v := *m.SupportsVision
				visionOverride = &v
			case m.Capabilities != nil && m.Capabilities.Vision != nil && m.Capabilities.Vision.Supported != nil:
				v := *m.Capabilities.Vision.Supported
				visionOverride = &v
			}
			var toolOverride *bool
			switch {
			case m.SupportsFunctionCalling != nil:
				t := *m.SupportsFunctionCalling
				toolOverride = &t
			case m.Capabilities != nil && m.Capabilities.Tools != nil && m.Capabilities.Tools.Supported != nil:
				t := *m.Capabilities.Tools.Supported
				toolOverride = &t
			case m.Capabilities != nil && m.Capabilities.FunctionCalling != nil && m.Capabilities.FunctionCalling.Supported != nil:
				t := *m.Capabilities.FunctionCalling.Supported
				toolOverride = &t
			case len(m.SupportedParameters) > 0:
				t := containsStringFold(m.SupportedParameters, "tools") || containsStringFold(m.SupportedParameters, "tool_choice")
				toolOverride = &t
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
			defTier := domain.TierDefault
			if normDef := domain.NormalizeServiceTier(domain.ServiceTier(m.DefaultServiceTier)); normDef != domain.TierDefault {
				for _, st := range serviceTiers {
					if st.Tier == normDef {
						defTier = normDef
						break
					}
				}
			}
			lowID := strings.ToLower(strings.TrimSpace(m.ID))
			isGroup := strings.HasPrefix(lowID, "group/") ||
				strings.HasPrefix(lowID, "auto/") ||
				strings.EqualFold(strings.TrimSpace(m.OwnedBy), "group") ||
				strings.HasSuffix(strings.ToLower(strings.TrimSpace(m.MagpieLabel)), "routing group")
			nativeEndpoints := append([]string(nil), m.NativeEndpoints...)
			if len(nativeEndpoints) == 0 && (strings.TrimSpace(m.RecommendedAPI) != "" || len(m.API) > 0) {
				seenEp := make(map[string]bool, 4)
				addWireEp := func(raw string) {
					var ep string
					switch strings.ToLower(strings.TrimSpace(raw)) {
					case "messages", "anthropic-messages", "anthropic_messages", "/v1/messages":
						ep = "/v1/messages"
					case "responses", "openai-responses", "/v1/responses":
						ep = "/v1/responses"
					case "chat-completions", "openai-completions", "/v1/chat/completions":
						ep = "/v1/chat/completions"
					case "generate-content", "interactions", "google-generative-ai", "/v1beta/generatecontent":
						ep = "/v1beta/generatecontent"
					}
					if ep != "" && !seenEp[ep] {
						seenEp[ep] = true
						nativeEndpoints = append(nativeEndpoints, ep)
					}
				}
				if strings.TrimSpace(m.RecommendedAPI) != "" {
					addWireEp(m.RecommendedAPI)
				}
				if len(m.API) > 0 {
					apiKeys := make([]string, 0, len(m.API))
					for k := range m.API {
						apiKeys = append(apiKeys, k)
					}
					sort.Strings(apiKeys)
					for _, k := range apiKeys {
						addWireEp(k)
					}
				}
			}
			add(domain.CustomModelEntry{
				ID:                 m.ID,
				Name:               name,
				Efforts:            efforts,
				ServiceTiers:       serviceTiers,
				DefaultServiceTier: defTier,
				ContextWindow:      ctxWin,
				MaxTokens:          maxTok,
				OwnedBy:            m.OwnedBy,
				IsGroup:            isGroup,
				NativeEndpoints:    nativeEndpoints,
			}, reasonOverride, visionOverride, toolOverride)
		}
		if len(doc.Data) == 0 {
			for _, m := range doc.Models {
				id := strings.TrimSpace(m.ID)
				if id == "" {
					id = strings.TrimSpace(m.Name)
				}
				add(domain.CustomModelEntry{ID: id, Name: m.Name}, nil, nil, nil)
			}
		}
	}

	result := filtered
	if len(result) == 0 {
		result = all
	}
	sort.Slice(result, func(i, j int) bool {
		if api == domain.ProviderAPIMagpie {
			gi := result[i].IsRoutingGroup()
			gj := result[j].IsRoutingGroup()
			if gi != gj {
				return gi
			}
		}
		return strings.ToLower(result[i].ID) < strings.ToLower(result[j].ID)
	})
	return result, nil
}

func containsStringFold(list []string, target string) bool {
	for _, s := range list {
		if strings.EqualFold(strings.TrimSpace(s), target) {
			return true
		}
	}
	return false
}

func isNonChatUtilityModel(lowID string) bool {
	for _, kw := range []string{
		"embedding", "embed-", "whisper", "tts-", "dall-e", "gpt-image",
		"moderation", "rerank", "babbage", "davinci", "transcribe", "realtime", "audio-preview",
	} {
		if strings.Contains(lowID, kw) {
			return true
		}
	}
	return false
}

func envVarsAsStrings(vars []domain.EnvVar) []string {
	if len(vars) == 0 {
		return nil
	}
	out := append([]string(nil), os.Environ()...)
	for _, kv := range vars {
		k := strings.TrimSpace(kv.Key)
		if k != "" {
			out = append(out, k+"="+kv.Value)
		}
	}
	return out
}

func modelProvidersChanged(prev, next domain.RuntimeSettings) bool {
	if prev.IsCodexPiBridgeEnabled() != next.IsCodexPiBridgeEnabled() {
		return true
	}
	if prev.IsAutoSyncLocalMagpieEnabled() != next.IsAutoSyncLocalMagpieEnabled() {
		return true
	}
	a, _ := json.Marshal(prev.ModelProviders)
	b, _ := json.Marshal(next.ModelProviders)
	return string(a) != string(b)
}

func (a *App) cachedNativeCodexModels() []domain.ModelInfo {
	a.probeMu.Lock()
	var probed []domain.ModelInfo
	if entry, ok := a.probeCache["codex"]; ok {
		probed = append([]domain.ModelInfo(nil), entry.info.Models...)
	}
	a.probeMu.Unlock()
	if native := agent.FilterNativeCodexModels(probed); len(native) > 0 {
		return native
	}
	home, _ := os.UserHomeDir()
	return agent.ReadCodexCachedModels(home, a.dataDir)
}

// enrichRuntimeCatalog overlays synced Codex models (for runtimes declaring SupportsCodexSync)
// and user-configured custom model providers dynamically according to runtime capabilities.
func enrichRuntimeCatalog(rt string, info agent.Info, settings domain.RuntimeSettings, codexModels []domain.ModelInfo, homeDir, dataDir string) agent.Info {
	rt = strings.ToLower(strings.TrimSpace(rt))
	// Strip non-OAuth native CLI models (including unlogged-in accounts, API-key/auth-token
	// overrides, custom CLI endpoints such as ANTHROPIC_BASE_URL, and stale on-disk probe cache).
	// User-configured custom providers are merged cleanly below.
	officialSignedOut := false
	switch rt {
	case "claude", "agy", "dim":
		officialSignedOut = !info.Account.IsOfficialOAuth()
	case "codex":
		officialSignedOut = info.Account != nil && !info.Account.IsOfficialOAuth()
	}
	if officialSignedOut && len(info.Models) > 0 {
		filtered := make([]domain.ModelInfo, 0, len(info.Models))
		for _, m := range info.Models {
			if strings.TrimSpace(m.CustomProviderID) != "" {
				filtered = append(filtered, m)
			}
		}
		info.Models = filtered
	}

	cap, ok := domain.RuntimeCustomProviderCap(rt)
	if !ok || len(cap.SupportedAPIs) == 0 {
		return info
	}
	models := append([]domain.ModelInfo(nil), info.Models...)
	idxByID := make(map[string]int, len(models))
	for i, m := range models {
		idxByID[strings.ToLower(strings.TrimSpace(m.ID))] = i
	}
	addOrEnrichModel := func(m domain.ModelInfo) {
		key := strings.ToLower(strings.TrimSpace(m.ID))
		if key == "" {
			return
		}
		if idx, exists := idxByID[key]; exists {
			cur := models[idx]
			if cur.ResolvedID == "" && m.ResolvedID != "" {
				cur.ResolvedID = m.ResolvedID
			}
			if len(m.ServiceTiers) > 0 {
				cur.ServiceTiers = append([]domain.ServiceTierOption(nil), m.ServiceTiers...)
			}
			if m.DefaultServiceTier != domain.TierDefault && (cur.DefaultServiceTier == domain.TierDefault || len(m.ServiceTiers) > 0) {
				cur.DefaultServiceTier = m.DefaultServiceTier
			}
			if cur.ContextWindow == nil && m.ContextWindow != nil {
				cp := *m.ContextWindow
				cur.ContextWindow = &cp
			}
			if len(cur.Efforts) == 0 && len(m.Efforts) > 0 {
				cur.Efforts = append([]domain.EffortLevel(nil), m.Efforts...)
				if cur.DefaultEffort == domain.EffortDefault {
					cur.DefaultEffort = m.DefaultEffort
				}
			}
			models[idx] = cur
			return
		}
		idxByID[key] = len(models)
		models = append(models, m)
	}

	if cap.ConfigMode == domain.ProviderConfigModelsJSON && !domain.ProviderAPISupportsRuntime(domain.ProviderAPIAnthropic, rt) {
		// Strip disallowed anthropic/* models for file-based catalogs whose runtime does not accept Anthropic.
		filtered := models[:0]
		clear(idxByID)
		for _, m := range models {
			if strings.HasPrefix(strings.ToLower(strings.TrimSpace(m.ID)), "anthropic/") {
				continue
			}
			idxByID[strings.ToLower(strings.TrimSpace(m.ID))] = len(filtered)
			filtered = append(filtered, m)
		}
		models = filtered
	}

	if domain.RuntimeSupportsCodexSync(rt) && settings.IsCodexPiBridgeEnabled() {
		codexEnv := envVarsAsStrings(settings.ConfigFor("codex").Env)
		codexAuth := agent.ReadCodexHostAuth(homeDir, codexEnv)
		if codexAuth.HasOAuth {
			native := agent.FilterNativeCodexModels(codexModels)
			if len(native) == 0 {
				native = agent.ReadCodexCachedModels(homeDir, dataDir)
			}
			if len(native) == 0 {
				native = agent.FallbackCodexModelsForPi()
			}
			for _, bm := range agent.CodexModelsForPiBridge(native, codexAuth) {
				addOrEnrichModel(bm)
			}
			allowSubPlan := domain.RuntimeSupportsSubscriptionQuota(rt)
			// Only synthesize codex_bridge account identity for runtimes that do NOT have their
			// own first-party OAuth login (e.g. Pi). Runtimes with their own native OAuth (e.g.
			// DimAgent) still receive bridged openai-codex/* models above, while keeping their
			// Account strictly reflecting their own sign-in state (or custom_providers below).
			if !RuntimeSupportsNativeOAuth(rt) {
				if codexAuth.HasOAuth {
					if info.Account == nil || !info.Account.LoggedIn {
						plan := ""
						if allowSubPlan {
							plan = codexAuth.Plan
						}
						info.Account = &agent.AccountInfo{
							LoggedIn:   true,
							AuthMethod: "codex_bridge",
							Email:      codexAuth.Email,
							Plan:       plan,
							Workspace:  codexAuth.Workspace,
						}
					} else {
						acc := *info.Account
						if acc.AuthMethod == "" || acc.AuthMethod == "oauth" || acc.AuthMethod == rt {
							acc.AuthMethod = "codex_bridge"
						}
						if acc.Email == "" && codexAuth.Email != "" {
							acc.Email = codexAuth.Email
						}
						if !allowSubPlan {
							acc.Plan = ""
						} else if acc.Plan == "" || strings.EqualFold(strings.TrimSpace(acc.Plan), "openai-codex") {
							acc.Plan = codexAuth.Plan
						}
						if acc.Workspace == "" && codexAuth.Workspace != "" {
							acc.Workspace = codexAuth.Workspace
						}
						info.Account = &acc
					}
				} else if codexAuth.APIKey != "" {
					if info.Account == nil || !info.Account.LoggedIn {
						plan := ""
						if allowSubPlan {
							plan = "OpenAI"
						}
						info.Account = &agent.AccountInfo{
							LoggedIn:   true,
							AuthMethod: "openai_api_key",
							Plan:       plan,
						}
					}
				}
			}
		}
	}

	models = domain.MergeConfiguredModelCatalog(rt, models, settings.ModelProviders)

	// If an eligible runtime has enabled custom providers configured while no CLI OAuth is active, reflect that cleanly.
	if info.Account == nil || !info.Account.LoggedIn {
		for _, m := range models {
			if m.CustomProviderID != "" {
				info.Account = &agent.AccountInfo{
					LoggedIn:   true,
					AuthMethod: "custom_providers",
				}
				break
			}
		}
	}

	if !domain.RuntimeSupportsSubscriptionQuota(rt) && info.Account != nil && info.Account.Plan != "" {
		acc := *info.Account
		acc.Plan = ""
		info.Account = &acc
	}

	info.Models = models
	return info
}

func enrichRuntimeMap(in map[string]agent.Info, settings domain.RuntimeSettings, homeDir, dataDir string) map[string]agent.Info {
	if len(in) == 0 {
		return in
	}
	var codexModels []domain.ModelInfo
	if c, ok := in["codex"]; ok {
		codexModels = agent.FilterNativeCodexModels(c.Models)
	}
	out := make(map[string]agent.Info, len(in))
	for k, v := range in {
		out[k] = enrichRuntimeCatalog(k, v, settings, codexModels, homeDir, dataDir)
	}
	return out
}
