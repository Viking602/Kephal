package app

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/url"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

const (
	defaultCodexOAuthUpstream = "https://chatgpt.com/backend-api"
	defaultCodexAPIUpstream   = "https://api.openai.com/v1"
	proxyTokenHeader          = "X-Kephal-Proxy-Token"
)

// providerProxy is a per-daemon local loopback HTTP server (127.0.0.1:0) that provides:
//  1. Dynamic Codex OAuth forwarding for Pi (`/_kephal/pi-codex/...`): Pi sends an
//     unsigned placeholder JWT carrying chatgpt_account_id; the proxy reads the freshest
//     ~/.codex/auth.json right at request time and injects real Authorization/account headers.
//  2. OpenAI Responses API <-> Chat Completions protocol translation for Codex
//     (`/_kephal/codex-chat/{providerID}/responses`): allows Codex CLI (which speaks Responses
//     API natively) to seamlessly drive Chat Completions providers like DeepSeek, OpenRouter,
//     SiliconFlow, xAI, and Ollama without relying on deprecated `wire_api = "chat"`.
type providerProxy struct {
	mu                 sync.Mutex
	listener           net.Listener
	server             *http.Server
	baseURL            string
	token              string
	getSettings        func() domain.RuntimeSettings
	homeDir            string
	codexOAuthUpstream   string
	codexAPIUpstream     string
	client               *http.Client
	oauthMgr             *openCodeOAuthManager
	responsesCompatCache map[string]bool
}

func newProviderProxy(getSettings func() domain.RuntimeSettings, homeDir string) (*providerProxy, error) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	var raw [24]byte
	if _, err := rand.Read(raw[:]); err != nil {
		_ = ln.Close()
		return nil, err
	}
	p := &providerProxy{
		listener:           ln,
		baseURL:            "http://" + ln.Addr().String(),
		token:              hex.EncodeToString(raw[:]),
		getSettings:        getSettings,
		homeDir:            homeDir,
		codexOAuthUpstream: defaultCodexOAuthUpstream,
		codexAPIUpstream:   defaultCodexAPIUpstream,
		client: &http.Client{
			Transport: &http.Transport{
				Proxy:                 http.ProxyFromEnvironment,
				DialContext:           (&net.Dialer{Timeout: 30 * time.Second, KeepAlive: 30 * time.Second}).DialContext,
				ResponseHeaderTimeout: 120 * time.Second,
				TLSHandshakeTimeout:   10 * time.Second,
				IdleConnTimeout:       90 * time.Second,
			},
		},
	}
	srv := &http.Server{
		Handler:           http.HandlerFunc(p.serveHTTP),
		ReadHeaderTimeout: 30 * time.Second,
		ReadTimeout:       45 * time.Second,
		IdleTimeout:       90 * time.Second,
	}
	p.server = srv
	go func() {
		if err := srv.Serve(ln); err != nil && err != http.ErrServerClosed {
			slog.Warn("provider proxy stopped unexpectedly", "error", err)
		}
	}()
	return p, nil
}

func (p *providerProxy) BaseURL() string { return p.baseURL }
func (p *providerProxy) Token() string   { return p.token }

func (p *providerProxy) Close() {
	if p == nil {
		return
	}
	p.mu.Lock()
	srv := p.server
	p.server = nil
	p.mu.Unlock()
	if srv != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		if err := srv.Shutdown(ctx); err != nil {
			_ = srv.Close()
		}
		cancel()
		p.client.CloseIdleConnections()
	}
}

func (a *App) ensureProviderProxy() (baseURL, token string) {
	a.proxyMu.Lock()
	if a.providerProxy != nil {
		px := a.providerProxy
		a.proxyMu.Unlock()
		return px.BaseURL(), px.Token()
	}
	if a.proxyClosed {
		a.proxyMu.Unlock()
		return "", ""
	}
	a.proxyMu.Unlock()
	home, _ := os.UserHomeDir()
	px, err := newProviderProxy(a.runtimeSettings, home)
	if err != nil {
		slog.Warn("failed to start local provider proxy; falling back to direct endpoints", "error", err)
		return "", ""
	}
	px.oauthMgr = a.openCodeOAuth
	a.proxyMu.Lock()
	if a.proxyClosed || a.providerProxy != nil {
		current := a.providerProxy
		a.proxyMu.Unlock()
		px.Close()
		if current != nil {
			return current.BaseURL(), current.Token()
		}
		return "", ""
	}
	a.providerProxy = px
	a.proxyMu.Unlock()
	return px.BaseURL(), px.Token()
}

func (a *App) closeProviderProxy() {
	a.proxyMu.Lock()
	px := a.providerProxy
	a.providerProxy = nil
	a.proxyClosed = true
	a.proxyMu.Unlock()
	if px != nil {
		px.Close()
	}
}

func (p *providerProxy) authorize(r *http.Request) bool {
	want := []byte(p.token)
	if hdr := strings.TrimSpace(r.Header.Get(proxyTokenHeader)); hdr != "" {
		if subtle.ConstantTimeCompare([]byte(hdr), want) == 1 {
			return true
		}
	}
	for _, keyHdr := range []string{"x-api-key", "x-goog-api-key"} {
		if hdr := strings.TrimSpace(r.Header.Get(keyHdr)); hdr != "" {
			if subtle.ConstantTimeCompare([]byte(hdr), want) == 1 {
				return true
			}
		}
	}
	if r.URL != nil {
		if qk := strings.TrimSpace(r.URL.Query().Get("key")); qk != "" {
			if subtle.ConstantTimeCompare([]byte(qk), want) == 1 {
				return true
			}
		}
	}
	if auth := strings.TrimSpace(r.Header.Get("Authorization")); strings.HasPrefix(strings.ToLower(auth), "bearer ") {
		bearer := strings.TrimSpace(auth[7:])
		if subtle.ConstantTimeCompare([]byte(bearer), want) == 1 {
			return true
		}
		if embedded := extractPlaceholderProxyToken(bearer); embedded != "" {
			if subtle.ConstantTimeCompare([]byte(embedded), want) == 1 {
				return true
			}
		}
	}
	return false
}

func extractPlaceholderProxyToken(jwt string) string {
	parts := strings.Split(strings.TrimSpace(jwt), ".")
	if len(parts) < 2 {
		return ""
	}
	payload, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return ""
	}
	var claims struct {
		ProxyToken string `json:"kephal_proxy_token"`
	}
	if json.Unmarshal(payload, &claims) != nil {
		return ""
	}
	return strings.TrimSpace(claims.ProxyToken)
}

func (p *providerProxy) serveHTTP(w http.ResponseWriter, r *http.Request) {
	w = &proxyResponseWriter{ResponseWriter: w, controller: http.NewResponseController(w)}
	if !p.authorize(r) {
		writeProxyJSONError(w, http.StatusUnauthorized, "unauthorized proxy request")
		return
	}
	switch {
	case strings.HasPrefix(r.URL.Path, "/_kephal/pi-codex"):
		p.handlePiCodexProxy(w, r)
	case strings.HasPrefix(r.URL.Path, "/_kephal/codex-responses"):
		p.handleCodexResponsesProxy(w, r)
	case strings.HasPrefix(r.URL.Path, "/_kephal/codex-chat/"):
		p.handleCodexChatBridge(w, r)
	case strings.HasPrefix(r.URL.Path, "/_kephal/codex-provider/"):
		p.handleCodexResponsesCompatProxy(w, r)
	case strings.HasPrefix(r.URL.Path, "/_kephal/dim-tier/"):
		p.handleDimTierProxy(w, r)
	case strings.HasPrefix(r.URL.Path, "/_kephal/provider/"):
		p.handleCustomProviderProxy(w, r)
	default:
		writeProxyJSONError(w, http.StatusNotFound, "unknown proxy route")
	}
}

func (p *providerProxy) do(req *http.Request) (*http.Response, error) {
	ctx, cancel := context.WithCancel(req.Context())
	resp, err := p.client.Do(req.WithContext(ctx))
	if err != nil {
		cancel()
		return nil, err
	}
	resp.Body = &proxyResponseBody{ReadCloser: resp.Body, cancel: cancel}
	return resp, nil
}

type proxyResponseBody struct {
	io.ReadCloser
	cancel context.CancelFunc
}

func (b *proxyResponseBody) Read(p []byte) (int, error) {
	timer := time.AfterFunc(2*time.Minute, b.cancel)
	defer timer.Stop()
	return b.ReadCloser.Read(p)
}

func (b *proxyResponseBody) Close() error {
	b.cancel()
	return b.ReadCloser.Close()
}

type proxyResponseWriter struct {
	http.ResponseWriter
	controller *http.ResponseController
}

func (w *proxyResponseWriter) Unwrap() http.ResponseWriter { return w.ResponseWriter }

func (w *proxyResponseWriter) Write(p []byte) (int, error) {
	_ = w.controller.SetWriteDeadline(time.Now().Add(15 * time.Second))
	defer w.controller.SetWriteDeadline(time.Time{})
	return w.ResponseWriter.Write(p)
}

func (w *proxyResponseWriter) FlushError() error {
	_ = w.controller.SetWriteDeadline(time.Now().Add(15 * time.Second))
	defer w.controller.SetWriteDeadline(time.Time{})
	return w.controller.Flush()
}

func writeProxyJSONError(w http.ResponseWriter, code int, msg string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(map[string]any{
		"error": map[string]any{
			"message": msg,
			"type":    "kephal_proxy_error",
		},
	})
}

// --- Route 1: Dynamic Codex Auth Proxy for Pi (`/_kephal/pi-codex/...`) ---

func (p *providerProxy) handlePiCodexProxy(w http.ResponseWriter, r *http.Request) {
	settings := p.getSettings()
	if !settings.IsCodexPiBridgeEnabled() {
		writeProxyJSONError(w, http.StatusForbidden, "Codex-to-Pi bridge is disabled in Kephal settings.")
		return
	}
	codexEnv := envVarsAsStrings(settings.ConfigFor("codex").Env)
	codexAuth := agent.ReadCodexHostAuth(p.homeDir, codexEnv)
	if !codexAuth.Authenticated() {
		writeProxyJSONError(w, http.StatusUnauthorized, "Codex CLI is not signed in. Run `codex login` to refresh credentials.")
		return
	}

	subPath := strings.TrimPrefix(r.URL.Path, "/_kephal/pi-codex")
	if subPath == "" {
		subPath = "/"
	}
	var targetBase, authHeader, accountID string
	if codexAuth.HasOAuth {
		targetBase = strings.TrimRight(p.codexOAuthUpstream, "/")
		authHeader = "Bearer " + codexAuth.AccessToken
		accountID = codexAuth.AccountID
	} else {
		targetBase = strings.TrimRight(p.codexAPIUpstream, "/")
		if strings.HasPrefix(subPath, "/codex/") {
			subPath = strings.TrimPrefix(subPath, "/codex")
		}
		authHeader = "Bearer " + codexAuth.APIKey
	}

	targetURL := targetBase + subPath
	if sq := p.sanitizeForwardQuery(r.URL.RawQuery); sq != "" {
		targetURL += "?" + sq
	}

	upReq, err := http.NewRequestWithContext(r.Context(), r.Method, targetURL, r.Body)
	if err != nil {
		writeProxyJSONError(w, http.StatusBadGateway, err.Error())
		return
	}
	copySafeForwardHeaders(upReq.Header, r.Header)
	upReq.Header.Set("Authorization", authHeader)
	if accountID != "" {
		upReq.Header.Set("chatgpt-account-id", accountID)
	}

	resp, err := p.do(upReq)
	if err != nil {
		writeProxyJSONError(w, http.StatusBadGateway, "upstream Codex request failed: "+err.Error())
		return
	}
	defer resp.Body.Close()

	copyResponseHeaders(w.Header(), resp.Header)
	w.WriteHeader(resp.StatusCode)
	streamCopyWithFlush(w, resp.Body)
}

// --- Route 1b: Generic OpenAI Responses Proxy for Codex OAuth / API Key (`/_kephal/codex-responses/...`) ---
// Enables ANY runtime supporting the OpenAI Responses API (such as DimAgent and future OpenAI Responses
// clients) to execute OpenAI (Codex) models using the user's fresh ~/.codex/auth.json credentials.

func (p *providerProxy) handleCodexResponsesProxy(w http.ResponseWriter, r *http.Request) {
	settings := p.getSettings()
	if !settings.IsCodexPiBridgeEnabled() {
		writeProxyJSONError(w, http.StatusForbidden, "Codex model sync is disabled in Kephal settings.")
		return
	}
	codexEnv := envVarsAsStrings(settings.ConfigFor("codex").Env)
	codexAuth := agent.ReadCodexHostAuth(p.homeDir, codexEnv)
	if !codexAuth.Authenticated() {
		writeProxyJSONError(w, http.StatusUnauthorized, "Codex CLI is not signed in. Sign in to Codex to use OpenAI (Codex) models.")
		return
	}

	subPath := strings.TrimPrefix(r.URL.Path, "/_kephal/codex-responses")
	wireTier := ""
	if strings.HasPrefix(subPath, "/tier/") {
		rest := strings.TrimPrefix(subPath, "/tier/")
		tierSeg, afterTier, _ := strings.Cut(rest, "/")
		tierSeg = strings.ToLower(strings.TrimSpace(tierSeg))
		if tierSeg != "priority" && tierSeg != "ultrafast" {
			writeProxyJSONError(w, http.StatusBadRequest, "invalid service tier")
			return
		}
		wireTier = tierSeg
		subPath = "/" + strings.TrimLeft(afterTier, "/")
	}
	if subPath == "" || subPath == "/" {
		subPath = "/responses"
	}

	var targetBase, authHeader, accountID string
	if codexAuth.HasOAuth {
		targetBase = strings.TrimRight(p.codexOAuthUpstream, "/")
		subPath = strings.TrimPrefix(subPath, "/v1")
		if subPath == "" || subPath == "/" {
			subPath = "/responses"
		}
		if !strings.HasPrefix(subPath, "/codex/") {
			subPath = "/codex" + subPath
		}
		authHeader = "Bearer " + codexAuth.AccessToken
		accountID = codexAuth.AccountID
	} else {
		targetBase = strings.TrimRight(p.codexAPIUpstream, "/")
		subPath = strings.TrimPrefix(subPath, "/v1")
		subPath = strings.TrimPrefix(subPath, "/codex")
		if subPath == "" || subPath == "/" {
			subPath = "/responses"
		}
		authHeader = "Bearer " + codexAuth.APIKey
	}

	targetURL := targetBase + subPath
	if sq := p.sanitizeForwardQuery(r.URL.RawQuery); sq != "" {
		targetURL += "?" + sq
	}

	var bodyReader io.Reader = r.Body
	if r.Method == http.MethodPost {
		raw, err := io.ReadAll(io.LimitReader(r.Body, 32<<20))
		if err != nil {
			writeProxyJSONError(w, http.StatusBadRequest, "failed to read request body: "+err.Error())
			return
		}
		var doc map[string]any
		if json.Unmarshal(raw, &doc) == nil && doc != nil {
			modified := false
			if codexAuth.HasOAuth {
				// ChatGPT Codex backend requires store=false, instructions string, and rejects max_output_tokens.
				doc["store"] = false
				if _, hasInstr := doc["instructions"]; !hasInstr {
					doc["instructions"] = ""
				}
				delete(doc, "max_output_tokens")
				delete(doc, "max_completion_tokens")
				modified = true
			}
			if wireTier != "" {
				doc["service_tier"] = wireTier
				modified = true
			}
			if modified {
				if encoded, err := json.Marshal(doc); err == nil {
					raw = encoded
				}
			}
		}
		bodyReader = bytes.NewReader(raw)
	}

	upReq, err := http.NewRequestWithContext(r.Context(), r.Method, targetURL, bodyReader)
	if err != nil {
		writeProxyJSONError(w, http.StatusBadGateway, err.Error())
		return
	}
	copySafeForwardHeaders(upReq.Header, r.Header)
	upReq.Header.Set("Authorization", authHeader)
	if accountID != "" {
		upReq.Header.Set("chatgpt-account-id", accountID)
	}
	if codexAuth.HasOAuth {
		if upReq.Header.Get("OpenAI-Beta") == "" {
			upReq.Header.Set("OpenAI-Beta", "responses=experimental")
		}
		if upReq.Header.Get("originator") == "" {
			upReq.Header.Set("originator", "codex_cli_rs")
		}
	}

	resp, err := p.do(upReq)
	if err != nil {
		writeProxyJSONError(w, http.StatusBadGateway, "upstream Codex Responses request failed: "+err.Error())
		return
	}
	defer resp.Body.Close()

	copyResponseHeaders(w.Header(), resp.Header)
	w.WriteHeader(resp.StatusCode)
	streamCopyWithFlush(w, resp.Body)
}

// --- Route 3: DimAgent Custom/Magpie Service Tier Injection (`/_kephal/dim-tier/{providerID}/{tier}/...`) ---

func (p *providerProxy) handleDimTierProxy(w http.ResponseWriter, r *http.Request) {
	rest := strings.TrimPrefix(r.URL.Path, "/_kephal/dim-tier/")
	provID, afterProv, ok := strings.Cut(rest, "/")
	if !ok {
		writeProxyJSONError(w, http.StatusBadRequest, "missing provider id or tier")
		return
	}
	tierRaw, subPath, _ := strings.Cut(afterProv, "/")
	provID = domain.SanitizeProviderSlug(provID)
	wireTier := strings.ToLower(strings.TrimSpace(tierRaw))
	if provID == "" || (wireTier != "priority" && wireTier != "ultrafast") {
		writeProxyJSONError(w, http.StatusBadRequest, "invalid provider id or service tier")
		return
	}

	settings := p.getSettings()
	var prov domain.CustomModelProvider
	found := false
	for _, cand := range settings.ModelProviders {
		if domain.IsUnsupportedProviderAPI(cand.API) {
			continue
		}
		norm := cand.Clone()
		if norm.SupportsRuntime("dim") && strings.EqualFold(norm.ID, provID) {
			prov = norm
			found = true
			break
		}
	}
	if !found {
		writeProxyJSONError(w, http.StatusNotFound, fmt.Sprintf("DimAgent custom provider %q is not enabled or not configured", provID))
		return
	}
	_, effURL, ok := domain.ResolveProviderEndpointForRuntime(prov, "dim")
	if !ok || strings.TrimSpace(effURL) == "" {
		writeProxyJSONError(w, http.StatusBadGateway, fmt.Sprintf("DimAgent provider %q has no valid endpoint", provID))
		return
	}

	subPath = "/" + strings.TrimLeft(subPath, "/")
	targetURL := strings.TrimRight(effURL, "/") + subPath
	if sq := p.sanitizeForwardQuery(r.URL.RawQuery); sq != "" {
		targetURL += "?" + sq
	}

	upAuth, authErr := p.resolveProviderUpstreamAuth(r.Context(), prov, settings.ConfigFor("dim").Env, "dim", "")
	if authErr != nil {
		writeProxyJSONError(w, http.StatusUnauthorized, authErr.Error())
		return
	}

	var bodyBytes []byte
	var hasBodyBytes bool
	if r.Method == http.MethodPost {
		raw, err := io.ReadAll(io.LimitReader(r.Body, 32<<20))
		if err != nil {
			writeProxyJSONError(w, http.StatusBadRequest, "failed to read request body: "+err.Error())
			return
		}
		var doc map[string]any
		if json.Unmarshal(raw, &doc) == nil && doc != nil {
			doc["service_tier"] = wireTier
			if encoded, err := json.Marshal(doc); err == nil {
				raw = encoded
			}
		}
		bodyBytes, hasBodyBytes = raw, true
	}

	sendDim := func(auth resolvedUpstreamAuth) (*http.Response, error) {
		var bodyReader io.Reader = r.Body
		if hasBodyBytes {
			bodyReader = bytes.NewReader(bodyBytes)
		}
		upReq, err := http.NewRequestWithContext(r.Context(), r.Method, targetURL, bodyReader)
		if err != nil {
			return nil, err
		}
		copySafeForwardHeaders(upReq.Header, r.Header)
		applyProviderUpstreamAuth(upReq.Header, auth, prov, targetURL)
		return p.do(upReq)
	}

	resp, err := sendDim(upAuth)
	if err != nil {
		writeProxyJSONError(w, http.StatusBadGateway, "upstream DimAgent request failed: "+err.Error())
		return
	}
	if resp.StatusCode == http.StatusUnauthorized && upAuth.IsOAuth && (hasBodyBytes || r.Method == http.MethodGet || r.Method == http.MethodHead) {
		if refreshed, rerr := p.resolveProviderUpstreamAuth(r.Context(), prov, settings.ConfigFor("dim").Env, "dim", upAuth.Bearer); rerr == nil && refreshed.Bearer != "" {
			_ = resp.Body.Close()
			resp, err = sendDim(refreshed)
			if err != nil {
				writeProxyJSONError(w, http.StatusBadGateway, "upstream DimAgent request failed: "+err.Error())
				return
			}
		}
	}
	defer resp.Body.Close()

	copyResponseHeaders(w.Header(), resp.Header)
	w.WriteHeader(resp.StatusCode)
	streamCopyWithFlush(w, resp.Body)
}

type resolvedUpstreamAuth struct {
	Bearer  string
	OrgID   string
	IsOAuth bool
}

func (p *providerProxy) resolveProviderUpstreamAuth(ctx context.Context, prov domain.CustomModelProvider, rtEnv []domain.EnvVar, rtName, staleBearer string) (resolvedUpstreamAuth, error) {
	if prov.UsesOAuth() {
		if p.oauthMgr == nil {
			return resolvedUpstreamAuth{IsOAuth: true}, errors.New("OpenCode OAuth is not available")
		}
		tok, orgID, err := p.oauthMgr.ResolveBearerToken(ctx, prov.ID, prov.BaseURL, staleBearer)
		if err != nil {
			return resolvedUpstreamAuth{IsOAuth: true}, err
		}
		return resolvedUpstreamAuth{Bearer: tok, OrgID: orgID, IsOAuth: true}, nil
	}
	apiKey := agent.ResolveAPIKeyRef(prov.APIKey, envVarsAsStrings(rtEnv))
	if domain.NormalizeProviderAPI(prov.API) == domain.ProviderAPIMagpie {
		apiKey = domain.ResolveMagpieAuthToken(apiKey, rtName)
	}
	return resolvedUpstreamAuth{Bearer: apiKey}, nil
}

func applyProviderUpstreamAuth(hdr http.Header, auth resolvedUpstreamAuth, prov domain.CustomModelProvider, targetURL string) {
	hdr.Del("x-api-key")
	hdr.Del("x-goog-api-key")
	if auth.IsOAuth {
		if auth.Bearer != "" {
			hdr.Set("Authorization", "Bearer "+auth.Bearer)
		}
		if auth.OrgID != "" {
			hdr.Set("x-opencode-org-id", auth.OrgID)
		}
	} else if auth.Bearer != "" {
		hdr.Set("Authorization", "Bearer "+auth.Bearer)
	}
	if domain.IsOpenCodeHostURL(targetURL) && strings.TrimSpace(hdr.Get("User-Agent")) == "" {
		hdr.Set("User-Agent", magpieClientUserAgent)
	}
	for hk, hv := range prov.Headers {
		kk, vv := strings.TrimSpace(hk), strings.TrimSpace(hv)
		if kk == "" || vv == "" {
			continue
		}
		if auth.IsOAuth && (strings.EqualFold(kk, "authorization") || strings.EqualFold(kk, "x-opencode-org-id") ||
			strings.EqualFold(kk, "x-api-key") || strings.EqualFold(kk, "x-goog-api-key")) {
			continue
		}
		if !auth.IsOAuth && auth.Bearer != "" && strings.EqualFold(kk, "authorization") {
			continue
		}
		hdr.Set(kk, vv)
	}
}

func resolveUpstreamBaseForWireAPI(prov domain.CustomModelProvider, wireAPI domain.ProviderAPI) string {
	normWire := domain.NormalizeProviderAPI(wireAPI)
	switch domain.NormalizeProviderAPI(prov.API) {
	case domain.ProviderAPIMulti:
		eps := domain.ResolveMultiProtocolURLs(prov)
		if u := strings.TrimRight(strings.TrimSpace(eps[normWire]), "/"); u != "" {
			return u
		}
	case domain.ProviderAPIMagpie:
		root := domain.MagpieBaseRootURL(prov.BaseURL)
		if root != "" {
			switch normWire {
			case domain.ProviderAPIOpenAIResponses, domain.ProviderAPIOpenAICompletions:
				return root + "/v1"
			case domain.ProviderAPIAnthropic:
				return root
			case domain.ProviderAPIGoogle:
				return root + "/v1beta"
			}
		}
	}
	return strings.TrimRight(strings.TrimSpace(prov.BaseURL), "/")
}

// --- Route 5: Universal Custom Provider OAuth / Auth Proxy (`/_kephal/provider/{providerID}/{wireAPI}/...`) ---
// Routes OAuth-authenticated custom providers (such as OpenCode Go OAuth) for Claude Code,
// Pi, DimAgent, and any other runtime through Kephal's local loopback proxy so short-lived
// rotating OAuth tokens are refreshed transparently without ever writing tokens to subprocess configs.
func (p *providerProxy) handleCustomProviderProxy(w http.ResponseWriter, r *http.Request) {
	rest := strings.TrimPrefix(r.URL.Path, "/_kephal/provider/")
	provID, afterProv, ok := strings.Cut(rest, "/")
	if !ok {
		writeProxyJSONError(w, http.StatusBadRequest, "missing provider id or protocol")
		return
	}
	wireRaw, subPath, _ := strings.Cut(afterProv, "/")
	provID = domain.SanitizeProviderSlug(provID)
	if provID == "" || strings.TrimSpace(wireRaw) == "" {
		writeProxyJSONError(w, http.StatusBadRequest, "invalid provider id or protocol")
		return
	}
	wireAPI := domain.NormalizeProviderAPI(domain.ProviderAPI(wireRaw))
	if domain.IsMultiProtocolProviderAPI(wireAPI) {
		writeProxyJSONError(w, http.StatusBadRequest, "concrete wire protocol is required")
		return
	}

	settings := p.getSettings()
	var prov domain.CustomModelProvider
	found := false
	for _, cand := range settings.ModelProviders {
		if domain.IsUnsupportedProviderAPI(cand.API) {
			continue
		}
		norm := cand.Clone()
		if norm.Enabled && strings.EqualFold(norm.ID, provID) {
			prov = norm
			found = true
			break
		}
	}
	if !found || prov.BaseURL == "" {
		writeProxyJSONError(w, http.StatusNotFound, fmt.Sprintf("custom provider %q is not enabled or not configured", provID))
		return
	}

	upstreamBase := resolveUpstreamBaseForWireAPI(prov, wireAPI)
	if upstreamBase == "" {
		writeProxyJSONError(w, http.StatusBadGateway, fmt.Sprintf("provider %q has no endpoint for protocol %q", provID, wireAPI))
		return
	}
	if wireAPI == domain.ProviderAPIAnthropic {
		upstreamBase = domain.NormalizeAnthropicSDKBaseURL(upstreamBase)
	}

	subPath = "/" + strings.TrimLeft(subPath, "/")
	targetURL := upstreamBase + subPath
	if sq := p.sanitizeForwardQuery(r.URL.RawQuery); sq != "" {
		targetURL += "?" + sq
	}

	upAuth, authErr := p.resolveProviderUpstreamAuth(r.Context(), prov, nil, "", "")
	if authErr != nil {
		writeProxyJSONError(w, http.StatusUnauthorized, authErr.Error())
		return
	}

	var bufferedBody []byte
	canRetry := r.Method == http.MethodGet || r.Method == http.MethodHead
	if upAuth.IsOAuth && (r.Method == http.MethodPost || r.Method == http.MethodPut || r.Method == http.MethodPatch) {
		raw, err := io.ReadAll(io.LimitReader(r.Body, maxResponsesProxyBodyBytes+1))
		if err != nil {
			writeProxyJSONError(w, http.StatusBadRequest, "failed to read request body: "+err.Error())
			return
		}
		if len(raw) > maxResponsesProxyBodyBytes {
			writeProxyJSONError(w, http.StatusRequestEntityTooLarge, "request body exceeds 64 MiB proxy limit")
			return
		}
		bufferedBody = raw
		canRetry = true
	}

	sendReq := func(auth resolvedUpstreamAuth) (*http.Response, error) {
		var bodyReader io.Reader = r.Body
		if bufferedBody != nil {
			bodyReader = bytes.NewReader(bufferedBody)
		}
		upReq, err := http.NewRequestWithContext(r.Context(), r.Method, targetURL, bodyReader)
		if err != nil {
			return nil, err
		}
		copySafeForwardHeaders(upReq.Header, r.Header)
		applyProviderUpstreamAuth(upReq.Header, auth, prov, targetURL)
		return p.do(upReq)
	}

	resp, err := sendReq(upAuth)
	if err != nil {
		writeProxyJSONError(w, http.StatusBadGateway, "upstream provider request failed: "+err.Error())
		return
	}
	if resp.StatusCode == http.StatusUnauthorized && upAuth.IsOAuth && canRetry {
		if refreshed, rerr := p.resolveProviderUpstreamAuth(r.Context(), prov, nil, "", upAuth.Bearer); rerr == nil && refreshed.Bearer != "" {
			_ = resp.Body.Close()
			resp, err = sendReq(refreshed)
			if err != nil {
				writeProxyJSONError(w, http.StatusBadGateway, "upstream provider request failed: "+err.Error())
				return
			}
		}
	}
	defer resp.Body.Close()

	copyResponseHeaders(w.Header(), resp.Header)
	w.WriteHeader(resp.StatusCode)
	streamCopyWithFlush(w, resp.Body)
}

// --- Route 2: Codex Responses API <-> Chat Completions Bridge (`/_kephal/codex-chat/{providerID}/...`) ---

func (p *providerProxy) handleCodexChatBridge(w http.ResponseWriter, r *http.Request) {
	rest := strings.TrimPrefix(r.URL.Path, "/_kephal/codex-chat/")
	provID, subPath, _ := strings.Cut(rest, "/")
	provID = domain.SanitizeProviderSlug(provID)
	if provID == "" {
		writeProxyJSONError(w, http.StatusBadRequest, "missing provider id")
		return
	}

	settings := p.getSettings()
	var prov domain.CustomModelProvider
	found := false
	for _, cand := range settings.ModelProviders {
		if domain.IsUnsupportedProviderAPI(cand.API) {
			continue
		}
		norm := cand.Clone()
		if norm.SupportsRuntime("codex") && strings.EqualFold(norm.ID, provID) {
			prov = norm
			found = true
			break
		}
	}
	if !found || prov.BaseURL == "" {
		writeProxyJSONError(w, http.StatusNotFound, fmt.Sprintf("Codex custom provider %q is not enabled or not configured", provID))
		return
	}
	upstreamBase := strings.TrimRight(prov.BaseURL, "/")
	if _, effURL, ok := domain.ResolveProviderEndpointForRuntime(prov, "codex"); ok && strings.TrimSpace(effURL) != "" {
		upstreamBase = strings.TrimRight(effURL, "/")
	}

	codexEnv := settings.ConfigFor("codex").Env
	upAuth, authErr := p.resolveProviderUpstreamAuth(r.Context(), prov, codexEnv, "codex", "")
	if authErr != nil {
		writeProxyJSONError(w, http.StatusUnauthorized, authErr.Error())
		return
	}
	subPath = "/" + strings.TrimLeft(subPath, "/")

	if r.Method == http.MethodPost && (subPath == "/responses" || subPath == "/v1/responses") {
		p.handleResponsesOverChatCompletions(w, r, prov, upstreamBase, codexEnv, upAuth)
		return
	}

	// Non-responses paths (e.g. GET /models) forward directly with provider credentials.
	targetURL := upstreamBase + subPath
	if sq := p.sanitizeForwardQuery(r.URL.RawQuery); sq != "" {
		targetURL += "?" + sq
	}
	sendDirect := func(auth resolvedUpstreamAuth) (*http.Response, error) {
		upReq, err := http.NewRequestWithContext(r.Context(), r.Method, targetURL, r.Body)
		if err != nil {
			return nil, err
		}
		copySafeForwardHeaders(upReq.Header, r.Header)
		applyProviderUpstreamAuth(upReq.Header, auth, prov, targetURL)
		return p.do(upReq)
	}
	resp, err := sendDirect(upAuth)
	if err != nil {
		writeProxyJSONError(w, http.StatusBadGateway, err.Error())
		return
	}
	if resp.StatusCode == http.StatusUnauthorized && upAuth.IsOAuth && (r.Method == http.MethodGet || r.Method == http.MethodHead) {
		if refreshed, rerr := p.resolveProviderUpstreamAuth(r.Context(), prov, codexEnv, "codex", upAuth.Bearer); rerr == nil && refreshed.Bearer != "" {
			_ = resp.Body.Close()
			resp, err = sendDirect(refreshed)
			if err != nil {
				writeProxyJSONError(w, http.StatusBadGateway, err.Error())
				return
			}
		}
	}
	defer resp.Body.Close()
	copyResponseHeaders(w.Header(), resp.Header)
	w.WriteHeader(resp.StatusCode)
	streamCopyWithFlush(w, resp.Body)
}

func (p *providerProxy) handleResponsesOverChatCompletions(w http.ResponseWriter, r *http.Request, prov domain.CustomModelProvider, upstreamBase string, codexEnv []domain.EnvVar, upAuth resolvedUpstreamAuth) {
	body, err := io.ReadAll(io.LimitReader(r.Body, 32<<20))
	if err != nil {
		writeProxyJSONError(w, http.StatusBadRequest, "failed to read request body: "+err.Error())
		return
	}
	chatReqBytes, modelName, wantStream, err := translateResponsesToChatCompletions(body)
	if err != nil {
		writeProxyJSONError(w, http.StatusBadRequest, "invalid responses request: "+err.Error())
		return
	}

	endpoint := strings.TrimRight(upstreamBase, "/") + "/chat/completions"
	sendChat := func(auth resolvedUpstreamAuth) (*http.Response, error) {
		upReq, err := http.NewRequestWithContext(r.Context(), http.MethodPost, endpoint, bytes.NewReader(chatReqBytes))
		if err != nil {
			return nil, err
		}
		upReq.Header.Set("Content-Type", "application/json")
		if wantStream {
			upReq.Header.Set("Accept", "text/event-stream")
		} else {
			upReq.Header.Set("Accept", "application/json")
		}
		for _, sessHdr := range []string{"session_id", "x-opencode-session", "conversation_id"} {
			if v := strings.TrimSpace(r.Header.Get(sessHdr)); v != "" {
				upReq.Header.Set(sessHdr, v)
			}
		}
		applyProviderUpstreamAuth(upReq.Header, auth, prov, endpoint)
		return p.do(upReq)
	}

	resp, err := sendChat(upAuth)
	if err != nil {
		writeProxyJSONError(w, http.StatusBadGateway, "upstream chat completions request failed: "+err.Error())
		return
	}
	if resp.StatusCode == http.StatusUnauthorized && upAuth.IsOAuth {
		if refreshed, rerr := p.resolveProviderUpstreamAuth(r.Context(), prov, codexEnv, "codex", upAuth.Bearer); rerr == nil && refreshed.Bearer != "" {
			_ = resp.Body.Close()
			resp, err = sendChat(refreshed)
			if err != nil {
				writeProxyJSONError(w, http.StatusBadGateway, "upstream chat completions request failed: "+err.Error())
				return
			}
		}
	}
	defer resp.Body.Close()

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		copyResponseHeaders(w.Header(), resp.Header)
		w.WriteHeader(resp.StatusCode)
		_, _ = io.Copy(w, resp.Body)
		return
	}

	if wantStream {
		bridgeChatSSEToResponsesSSE(w, resp.Body, modelName)
		return
	}
	rawResp, err := io.ReadAll(io.LimitReader(resp.Body, 16<<20))
	if err != nil {
		writeProxyJSONError(w, http.StatusBadGateway, err.Error())
		return
	}
	outBytes, err := translateChatJSONToResponsesJSON(rawResp, modelName)
	if err != nil {
		writeProxyJSONError(w, http.StatusBadGateway, err.Error())
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(outBytes)
}

// translateResponsesToChatCompletions converts an OpenAI Responses API request payload
// into an OpenAI Chat Completions payload suitable for DeepSeek, OpenRouter, Ollama, etc.
func translateResponsesToChatCompletions(raw []byte) ([]byte, string, bool, error) {
	var req map[string]any
	if err := json.Unmarshal(raw, &req); err != nil {
		return nil, "", false, err
	}
	model, _ := req["model"].(string)
	model = strings.TrimSpace(model)
	wantStream := true
	if sv, ok := req["stream"].(bool); ok {
		wantStream = sv
	}

	var messages []map[string]any
	if instr, ok := req["instructions"].(string); ok && strings.TrimSpace(instr) != "" {
		messages = append(messages, map[string]any{
			"role":    "system",
			"content": instr,
		})
	}

	// Track consecutive assistant function_call items so they coalesce into one assistant turn,
	// and defer any image parts extracted from tool outputs until the contiguous tool-output
	// block ends so tool_call_id ordering remains strictly valid.
	var pendingToolCalls []map[string]any
	var pendingToolImages []toolImageGroup
	flushToolCalls := func() {
		if len(pendingToolCalls) == 0 {
			return
		}
		messages = append(messages, map[string]any{
			"role":       "assistant",
			"content":    nil,
			"tool_calls": pendingToolCalls,
		})
		pendingToolCalls = nil
	}
	flushToolImages := func() {
		if len(pendingToolImages) == 0 {
			return
		}
		parts := make([]map[string]any, 0, len(pendingToolImages)*2)
		for _, grp := range pendingToolImages {
			parts = append(parts, map[string]any{
				"type": "text",
				"text": formatLiftedToolImageHeader(grp.callID, len(grp.images)),
			})
			for _, img := range grp.images {
				if cp := img.toChatPart(); cp != nil {
					parts = append(parts, cp)
				}
			}
		}
		if len(parts) > 0 {
			messages = append(messages, map[string]any{
				"role":    "user",
				"content": parts,
			})
		}
		pendingToolImages = nil
	}

	switch inp := req["input"].(type) {
	case string:
		if strings.TrimSpace(inp) != "" {
			messages = append(messages, map[string]any{"role": "user", "content": inp})
		}
	case []any:
		for _, rawItem := range inp {
			item, ok := rawItem.(map[string]any)
			if !ok {
				continue
			}
			typ, _ := item["type"].(string)
			switch typ {
			case "function_call":
				flushToolImages()
				callID := stringField(item, "call_id", "id")
				name := stringField(item, "name")
				args := stringField(item, "arguments")
				if args == "" {
					args = "{}"
				}
				if callID == "" {
					callID = "call_" + domain.ID()
				}
				pendingToolCalls = append(pendingToolCalls, map[string]any{
					"id":   callID,
					"type": "function",
					"function": map[string]any{
						"name":      name,
						"arguments": args,
					},
				})
			case "function_call_output", "custom_tool_call_output":
				flushToolCalls()
				callID := stringField(item, "call_id", "id")
				outputStr, imgs, wasNonString := splitResponsesToolOutput(callID, item["output"])
				if !wasNonString {
					outputStr = extractResponsesOutputString(item["output"])
				}
				messages = append(messages, map[string]any{
					"role":         "tool",
					"tool_call_id": callID,
					"content":      outputStr,
				})
				if len(imgs) > 0 {
					pendingToolImages = append(pendingToolImages, toolImageGroup{callID: callID, images: imgs})
				}
			case "reasoning":
				// Skip opaque Responses reasoning items when bridging to Chat Completions.
				continue
			default:
				flushToolCalls()
				flushToolImages()
				role := strings.ToLower(strings.TrimSpace(stringField(item, "role")))
				if role == "" {
					role = "user"
				}
				if role == "developer" {
					role = "system"
				}
				content := convertResponsesContentToChat(item["content"])
				if content == nil {
					continue
				}
				messages = append(messages, map[string]any{
					"role":    role,
					"content": content,
				})
			}
		}
	}
	flushToolCalls()
	flushToolImages()

	chatReq := map[string]any{
		"model":    model,
		"messages": messages,
		"stream":   wantStream,
	}
	if wantStream {
		chatReq["stream_options"] = map[string]any{"include_usage": true}
	}
	if v, ok := req["max_output_tokens"]; ok && v != nil {
		chatReq["max_tokens"] = v
	}
	if v, ok := req["temperature"]; ok && v != nil {
		chatReq["temperature"] = v
	}
	if v, ok := req["top_p"]; ok && v != nil {
		chatReq["top_p"] = v
	}
	if rawTools, ok := req["tools"].([]any); ok && len(rawTools) > 0 {
		var tools []map[string]any
		for _, rt := range rawTools {
			tm, ok := rt.(map[string]any)
			if !ok {
				continue
			}
			if stringField(tm, "type") != "function" {
				continue
			}
			if fn, ok := tm["function"].(map[string]any); ok {
				tools = append(tools, map[string]any{"type": "function", "function": fn})
				continue
			}
			fn := map[string]any{
				"name": stringField(tm, "name"),
			}
			if d := stringField(tm, "description"); d != "" {
				fn["description"] = d
			}
			if params, ok := tm["parameters"]; ok && params != nil {
				fn["parameters"] = params
			}
			if fn["name"] != "" {
				tools = append(tools, map[string]any{"type": "function", "function": fn})
			}
		}
		if len(tools) > 0 {
			chatReq["tools"] = tools
		}
	}
	if tc, ok := req["tool_choice"]; ok && tc != nil {
		switch v := tc.(type) {
		case string:
			chatReq["tool_choice"] = v
		case map[string]any:
			if stringField(v, "type") == "function" && stringField(v, "name") != "" {
				chatReq["tool_choice"] = map[string]any{
					"type":     "function",
					"function": map[string]any{"name": stringField(v, "name")},
				}
			}
		}
	}

	out, err := json.Marshal(chatReq)
	return out, model, wantStream, err
}

func convertResponsesContentToChat(raw any) any {
	switch c := raw.(type) {
	case string:
		return c
	case []any:
		var textParts []string
		var multiParts []map[string]any
		hasImage := false
		for _, part := range c {
			pm, ok := part.(map[string]any)
			if !ok {
				continue
			}
			pt := stringField(pm, "type")
			switch pt {
			case "input_text", "output_text", "text":
				txt := stringField(pm, "text")
				textParts = append(textParts, txt)
				multiParts = append(multiParts, map[string]any{"type": "text", "text": txt})
			case "input_image":
				imgURL := stringField(pm, "image_url")
				if imgURL == "" {
					if nested, ok := pm["image_url"].(map[string]any); ok {
						imgURL = stringField(nested, "url")
					}
				}
				if imgURL != "" {
					hasImage = true
					multiParts = append(multiParts, map[string]any{
						"type":      "image_url",
						"image_url": map[string]any{"url": imgURL},
					})
				}
			}
		}
		if !hasImage {
			if len(textParts) == 0 {
				return ""
			}
			return strings.Join(textParts, "\n")
		}
		return multiParts
	default:
		return nil
	}
}

func extractResponsesOutputString(raw any) string {
	switch v := raw.(type) {
	case string:
		return v
	case []any:
		var parts []string
		for _, it := range v {
			if m, ok := it.(map[string]any); ok {
				if t := stringField(m, "text"); t != "" {
					parts = append(parts, t)
					continue
				}
			}
			if b, err := json.Marshal(it); err == nil {
				parts = append(parts, string(b))
			}
		}
		return strings.Join(parts, "\n")
	default:
		if raw == nil {
			return ""
		}
		b, _ := json.Marshal(raw)
		return string(b)
	}
}

func stringField(m map[string]any, keys ...string) string {
	for _, k := range keys {
		if v, ok := m[k].(string); ok && strings.TrimSpace(v) != "" {
			return v
		}
	}
	return ""
}

type bridgedToolCall struct {
	outputIndex int
	itemID      string
	callID      string
	name        string
	args        strings.Builder
	closed      bool
}

// bridgeChatSSEToResponsesSSE reads an OpenAI Chat Completions SSE stream and emits
// OpenAI Responses API SSE events in real time so Codex CLI streams text, reasoning,
// and function calls identically to native Responses endpoints.
func bridgeChatSSEToResponsesSSE(w http.ResponseWriter, body io.Reader, fallbackModel string) {
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("Connection", "keep-alive")
	w.WriteHeader(http.StatusOK)

	controller := http.NewResponseController(w)
	var writeErr error
	seq := 0
	emit := func(eventName string, payload map[string]any) {
		if writeErr != nil {
			return
		}
		payload["type"] = eventName
		payload["sequence_number"] = seq
		seq++
		b, err := json.Marshal(payload)
		if err != nil {
			return
		}
		_, writeErr = fmt.Fprintf(w, "event: %s\ndata: %s\n\n", eventName, b)
		if writeErr == nil {
			if err := controller.Flush(); !errors.Is(err, http.ErrNotSupported) {
				writeErr = err
			}
		}
	}

	respID := "resp_" + domain.ID()
	createdAt := time.Now().Unix()
	model := fallbackModel

	baseResponse := func(status string, output []any, usage map[string]any) map[string]any {
		doc := map[string]any{
			"id":         respID,
			"object":     "response",
			"created_at": createdAt,
			"status":     status,
			"model":      model,
			"output":     output,
		}
		if usage != nil {
			doc["usage"] = usage
		}
		return doc
	}

	emit("response.created", map[string]any{"response": baseResponse("in_progress", []any{}, nil)})
	emit("response.in_progress", map[string]any{"response": baseResponse("in_progress", []any{}, nil)})

	var (
		nextOutputIdx   int
		completedOutput []any

		reasonOpen    bool
		reasonIdx     int
		reasonItemID  string
		reasonBuilder strings.Builder

		msgOpen    bool
		msgIdx     int
		msgItemID  string
		msgBuilder strings.Builder

		toolOrder []int
		toolByIdx = map[int]*bridgedToolCall{}

		usageDoc map[string]any
	)

	closeReasoning := func() {
		if !reasonOpen {
			return
		}
		reasonOpen = false
		full := reasonBuilder.String()
		emit("response.reasoning_summary_text.done", map[string]any{
			"item_id":       reasonItemID,
			"output_index":  reasonIdx,
			"summary_index": 0,
			"text":          full,
		})
		item := map[string]any{
			"id":      reasonItemID,
			"type":    "reasoning",
			"status":  "completed",
			"summary": []map[string]any{{"type": "summary_text", "text": full}},
		}
		emit("response.output_item.done", map[string]any{
			"output_index": reasonIdx,
			"item":         item,
		})
		completedOutput = append(completedOutput, item)
	}

	closeMessage := func() {
		if !msgOpen {
			return
		}
		msgOpen = false
		full := msgBuilder.String()
		emit("response.output_text.done", map[string]any{
			"item_id":       msgItemID,
			"output_index":  msgIdx,
			"content_index": 0,
			"text":          full,
		})
		part := map[string]any{"type": "output_text", "text": full, "annotations": []any{}}
		emit("response.content_part.done", map[string]any{
			"item_id":       msgItemID,
			"output_index":  msgIdx,
			"content_index": 0,
			"part":          part,
		})
		item := map[string]any{
			"id":      msgItemID,
			"type":    "message",
			"status":  "completed",
			"role":    "assistant",
			"content": []any{part},
		}
		emit("response.output_item.done", map[string]any{
			"output_index": msgIdx,
			"item":         item,
		})
		completedOutput = append(completedOutput, item)
	}

	closeTools := func() {
		for _, idx := range toolOrder {
			tc := toolByIdx[idx]
			if tc == nil || tc.closed {
				continue
			}
			tc.closed = true
			args := tc.args.String()
			if args == "" {
				args = "{}"
			}
			emit("response.function_call_arguments.done", map[string]any{
				"item_id":      tc.itemID,
				"output_index": tc.outputIndex,
				"name":         tc.name,
				"arguments":    args,
			})
			item := map[string]any{
				"id":        tc.itemID,
				"type":      "function_call",
				"status":    "completed",
				"call_id":   tc.callID,
				"name":      tc.name,
				"arguments": args,
			}
			emit("response.output_item.done", map[string]any{
				"output_index": tc.outputIndex,
				"item":         item,
			})
			completedOutput = append(completedOutput, item)
		}
	}

	scanner := bufio.NewScanner(body)
	scanner.Buffer(make([]byte, 64<<10), 8<<20)
	for writeErr == nil && scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if !strings.HasPrefix(line, "data:") {
			continue
		}
		data := strings.TrimSpace(strings.TrimPrefix(line, "data:"))
		if data == "" || data == "[DONE]" {
			continue
		}
		var chunk struct {
			Model   string `json:"model"`
			Choices []struct {
				Delta struct {
					Content          string `json:"content"`
					ReasoningContent string `json:"reasoning_content"`
					Reasoning        string `json:"reasoning"`
					ToolCalls        []struct {
						Index    int    `json:"index"`
						ID       string `json:"id"`
						Function struct {
							Name      string `json:"name"`
							Arguments string `json:"arguments"`
						} `json:"function"`
					} `json:"tool_calls"`
				} `json:"delta"`
			} `json:"choices"`
			Usage *struct {
				PromptTokens     int64 `json:"prompt_tokens"`
				CompletionTokens int64 `json:"completion_tokens"`
				TotalTokens      int64 `json:"total_tokens"`
			} `json:"usage"`
		}
		if json.Unmarshal([]byte(data), &chunk) != nil {
			continue
		}
		if strings.TrimSpace(chunk.Model) != "" {
			model = strings.TrimSpace(chunk.Model)
		}
		if chunk.Usage != nil && (chunk.Usage.PromptTokens > 0 || chunk.Usage.CompletionTokens > 0 || chunk.Usage.TotalTokens > 0) {
			usageDoc = map[string]any{
				"input_tokens":  chunk.Usage.PromptTokens,
				"output_tokens": chunk.Usage.CompletionTokens,
				"total_tokens":  chunk.Usage.TotalTokens,
			}
		}
		if len(chunk.Choices) == 0 {
			continue
		}
		delta := chunk.Choices[0].Delta

		// 1. Reasoning delta (DeepSeek R1 / OpenRouter / QwQ)
		rDelta := delta.ReasoningContent
		if rDelta == "" {
			rDelta = delta.Reasoning
		}
		if rDelta != "" {
			if !reasonOpen {
				reasonOpen = true
				reasonIdx = nextOutputIdx
				nextOutputIdx++
				reasonItemID = "rs_" + domain.ID()
				emit("response.output_item.added", map[string]any{
					"output_index": reasonIdx,
					"item": map[string]any{
						"id":      reasonItemID,
						"type":    "reasoning",
						"status":  "in_progress",
						"summary": []any{},
					},
				})
			}
			reasonBuilder.WriteString(rDelta)
			emit("response.reasoning_summary_text.delta", map[string]any{
				"item_id":       reasonItemID,
				"output_index":  reasonIdx,
				"summary_index": 0,
				"delta":         rDelta,
			})
		}

		// 2. Assistant text content delta
		if delta.Content != "" {
			closeReasoning()
			if !msgOpen {
				msgOpen = true
				msgIdx = nextOutputIdx
				nextOutputIdx++
				msgItemID = "msg_" + domain.ID()
				emit("response.output_item.added", map[string]any{
					"output_index": msgIdx,
					"item": map[string]any{
						"id":      msgItemID,
						"type":    "message",
						"status":  "in_progress",
						"role":    "assistant",
						"content": []any{},
					},
				})
				emit("response.content_part.added", map[string]any{
					"item_id":       msgItemID,
					"output_index":  msgIdx,
					"content_index": 0,
					"part":          map[string]any{"type": "output_text", "text": "", "annotations": []any{}},
				})
			}
			msgBuilder.WriteString(delta.Content)
			emit("response.output_text.delta", map[string]any{
				"item_id":       msgItemID,
				"output_index":  msgIdx,
				"content_index": 0,
				"delta":         delta.Content,
			})
		}

		// 3. Function tool calls delta
		for _, tcDelta := range delta.ToolCalls {
			closeReasoning()
			closeMessage()
			tc, exists := toolByIdx[tcDelta.Index]
			if !exists {
				callID := strings.TrimSpace(tcDelta.ID)
				if callID == "" {
					callID = "call_" + domain.ID()
				}
				tc = &bridgedToolCall{
					outputIndex: nextOutputIdx,
					itemID:      "fc_" + domain.ID(),
					callID:      callID,
					name:        strings.TrimSpace(tcDelta.Function.Name),
				}
				nextOutputIdx++
				toolByIdx[tcDelta.Index] = tc
				toolOrder = append(toolOrder, tcDelta.Index)
				emit("response.output_item.added", map[string]any{
					"output_index": tc.outputIndex,
					"item": map[string]any{
						"id":        tc.itemID,
						"type":      "function_call",
						"status":    "in_progress",
						"call_id":   tc.callID,
						"name":      tc.name,
						"arguments": "",
					},
				})
			} else {
				if tc.name == "" && strings.TrimSpace(tcDelta.Function.Name) != "" {
					tc.name = strings.TrimSpace(tcDelta.Function.Name)
				}
			}
			if tcDelta.Function.Arguments != "" {
				tc.args.WriteString(tcDelta.Function.Arguments)
				emit("response.function_call_arguments.delta", map[string]any{
					"item_id":      tc.itemID,
					"output_index": tc.outputIndex,
					"delta":        tcDelta.Function.Arguments,
				})
			}
		}
	}

	closeReasoning()
	closeMessage()
	closeTools()

	emit("response.completed", map[string]any{
		"response": baseResponse("completed", completedOutput, usageDoc),
	})
}

func translateChatJSONToResponsesJSON(raw []byte, fallbackModel string) ([]byte, error) {
	var doc struct {
		ID      string `json:"id"`
		Model   string `json:"model"`
		Choices []struct {
			Message struct {
				Content          string `json:"content"`
				ReasoningContent string `json:"reasoning_content"`
				ToolCalls        []struct {
					ID       string `json:"id"`
					Function struct {
						Name      string `json:"name"`
						Arguments string `json:"arguments"`
					} `json:"function"`
				} `json:"tool_calls"`
			} `json:"message"`
		} `json:"choices"`
		Usage *struct {
			PromptTokens     int64 `json:"prompt_tokens"`
			CompletionTokens int64 `json:"completion_tokens"`
			TotalTokens      int64 `json:"total_tokens"`
		} `json:"usage"`
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		return nil, err
	}
	model := strings.TrimSpace(doc.Model)
	if model == "" {
		model = fallbackModel
	}
	var output []any
	if len(doc.Choices) > 0 {
		msg := doc.Choices[0].Message
		if msg.ReasoningContent != "" {
			output = append(output, map[string]any{
				"id":      "rs_" + domain.ID(),
				"type":    "reasoning",
				"status":  "completed",
				"summary": []map[string]any{{"type": "summary_text", "text": msg.ReasoningContent}},
			})
		}
		if msg.Content != "" {
			output = append(output, map[string]any{
				"id":     "msg_" + domain.ID(),
				"type":   "message",
				"status": "completed",
				"role":   "assistant",
				"content": []map[string]any{
					{"type": "output_text", "text": msg.Content, "annotations": []any{}},
				},
			})
		}
		for _, tc := range msg.ToolCalls {
			output = append(output, map[string]any{
				"id":        "fc_" + domain.ID(),
				"type":      "function_call",
				"status":    "completed",
				"call_id":   tc.ID,
				"name":      tc.Function.Name,
				"arguments": tc.Function.Arguments,
			})
		}
	}
	resp := map[string]any{
		"id":         "resp_" + domain.ID(),
		"object":     "response",
		"created_at": time.Now().Unix(),
		"status":     "completed",
		"model":      model,
		"output":     output,
	}
	if doc.Usage != nil {
		resp["usage"] = map[string]any{
			"input_tokens":  doc.Usage.PromptTokens,
			"output_tokens": doc.Usage.CompletionTokens,
			"total_tokens":  doc.Usage.TotalTokens,
		}
	}
	return json.Marshal(resp)
}

// sanitizeForwardQuery removes any `key` query parameter carrying the local
// proxy bearer token so proxy authentication secrets are never forwarded upstream.
func (p *providerProxy) sanitizeForwardQuery(rawQuery string) string {
	if rawQuery == "" {
		return ""
	}
	q, err := url.ParseQuery(rawQuery)
	if err != nil {
		if p != nil && p.token != "" && (strings.Contains(rawQuery, p.token) || strings.Contains(rawQuery, url.QueryEscape(p.token))) {
			return ""
		}
		return rawQuery
	}
	if p != nil && p.token != "" {
		if vals, ok := q["key"]; ok {
			kept := vals[:0]
			for _, v := range vals {
				if subtle.ConstantTimeCompare([]byte(strings.TrimSpace(v)), []byte(p.token)) == 1 {
					continue
				}
				kept = append(kept, v)
			}
			if len(kept) == 0 {
				q.Del("key")
			} else {
				q["key"] = kept
			}
		}
	}
	return q.Encode()
}

func copySafeForwardHeaders(dst, src http.Header) {
	for k, vals := range src {
		low := strings.ToLower(k)
		switch low {
		case "host", "connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
			"te", "trailers", "transfer-encoding", "upgrade", "content-length",
			"authorization", "x-api-key", "x-goog-api-key", "x-kephal-proxy-token", "chatgpt-account-id":
			continue
		}
		for _, v := range vals {
			dst.Add(k, v)
		}
	}
}

func copyResponseHeaders(dst, src http.Header) {
	for k, vals := range src {
		low := strings.ToLower(k)
		switch low {
		case "connection", "keep-alive", "transfer-encoding", "content-length":
			continue
		}
		for _, v := range vals {
			dst.Add(k, v)
		}
	}
}

func streamCopyWithFlush(w http.ResponseWriter, src io.Reader) {
	controller := http.NewResponseController(w)
	buf := make([]byte, 32<<10)
	for {
		n, err := src.Read(buf)
		if n > 0 {
			if _, err := w.Write(buf[:n]); err != nil {
				return
			}
			if err := controller.Flush(); err != nil && !errors.Is(err, http.ErrNotSupported) {
				return
			}
		}
		if err != nil {
			return
		}
	}
}
