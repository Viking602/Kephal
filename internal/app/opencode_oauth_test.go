package app

import (
	"bytes"
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/ipc"
)

func TestOpenCodeOAuthDeviceFlowRefreshAndRevoke(t *testing.T) {
	var (
		mu             sync.Mutex
		devicePollCnt  int
		refreshCalls   int
		revokedToken   string
		revokedClient  string
		invalidGrantOn bool
	)

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/console/auth/device/code":
			var req map[string]any
			if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
				t.Errorf("decode device/code request: %v", err)
			}
			if req["client_id"] != openCodeOAuthClientID || req["supports_org_scope"] != true {
				t.Errorf("unexpected device/code payload: %+v", req)
			}
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{
				"device_code":               "dev-code-123",
				"user_code":                 "ABCD-EFGH",
				"verification_uri":          "/console/device",
				"verification_uri_complete": "/console/device?user_code=ABCD-EFGH&client_id=kephal",
				"expires_in":                600,
				"interval":                  1,
			})
		case "/console/auth/device/token":
			var req map[string]any
			if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
				t.Errorf("decode device/token request: %v", err)
			}
			if req["client_id"] != openCodeOAuthClientID {
				t.Errorf("unexpected client_id in token request: %+v", req)
			}
			switch req["grant_type"] {
			case openCodeOAuthGrantDev:
				mu.Lock()
				devicePollCnt++
				n := devicePollCnt
				mu.Unlock()
				w.Header().Set("Content-Type", "application/json")
				if n == 1 {
					w.WriteHeader(http.StatusBadRequest)
					_ = json.NewEncoder(w).Encode(map[string]any{"error": "authorization_pending"})
					return
				}
				_ = json.NewEncoder(w).Encode(map[string]any{
					"access_token":  "oc-access-1",
					"refresh_token": "oc-refresh-1",
					"expires_in":    600,
					"org_id":        "wrk_go",
				})
			case "refresh_token":
				mu.Lock()
				refreshCalls++
				inv := invalidGrantOn
				mu.Unlock()
				w.Header().Set("Content-Type", "application/json")
				if inv {
					w.WriteHeader(http.StatusBadRequest)
					_ = json.NewEncoder(w).Encode(map[string]any{"error": "invalid_grant"})
					return
				}
				if req["refresh_token"] != "oc-refresh-1" {
					w.WriteHeader(http.StatusBadRequest)
					_ = json.NewEncoder(w).Encode(map[string]any{"error": "invalid_grant"})
					return
				}
				_ = json.NewEncoder(w).Encode(map[string]any{
					"access_token":  "oc-access-2",
					"refresh_token": "oc-refresh-2",
					"expires_in":    3600,
					"org_id":        "wrk_go",
				})
			default:
				w.WriteHeader(http.StatusBadRequest)
			}
		case "/console/api/user":
			if r.Header.Get("Authorization") != "Bearer oc-access-1" {
				w.WriteHeader(http.StatusUnauthorized)
				return
			}
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{"id": "usr_1", "email": "dev@example.com"})
		case "/console/api/orgs":
			if r.Header.Get("Authorization") != "Bearer oc-access-1" {
				w.WriteHeader(http.StatusUnauthorized)
				return
			}
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode([]map[string]any{
				{"id": "wrk_other", "name": "Other Org"},
				{"id": "wrk_go", "name": "Go Team"},
			})
		case "/console/auth/oauth/revoke":
			var req map[string]any
			_ = json.NewDecoder(r.Body).Decode(&req)
			mu.Lock()
			revokedToken, _ = req["token"].(string)
			revokedClient, _ = req["client_id"].(string)
			mu.Unlock()
			w.WriteHeader(http.StatusOK)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	// Cross-origin verification link must be rejected.
	if _, err := resolveOpenCodeVerificationURL(srv.URL+"/console", "https://evil.example/device", ""); err == nil {
		t.Fatal("expected cross-origin verification URL to be rejected")
	}

	dir := t.TempDir()
	now := time.Date(2026, 12, 8, 8, 0, 0, 0, time.UTC)
	var nowMu sync.Mutex
	getNow := func() time.Time {
		nowMu.Lock()
		defer nowMu.Unlock()
		return now
	}
	setNow := func(next time.Time) {
		nowMu.Lock()
		now = next
		nowMu.Unlock()
	}

	mgr := newOpenCodeOAuthManager(dir, nil)
	mgr.nowFn = getNow
	defer mgr.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	st, err := mgr.StartLogin(ctx, "opencode-go", srv.URL+"/inference/go")
	if err != nil {
		t.Fatalf("StartLogin failed: %v", err)
	}
	if st.State != AuthRunning || st.UserCode != "ABCD-EFGH" || st.AuthURL != srv.URL+"/console/device?user_code=ABCD-EFGH&client_id=kephal" {
		t.Fatalf("unexpected initial device login status: %+v", st)
	}

	// Wait for background device polling to complete (1st poll pending, 2nd poll succeeds).
	deadline := time.Now().Add(8 * time.Second)
	for time.Now().Before(deadline) {
		cur := mgr.Status("opencode-go")
		if cur.State == AuthSucceeded && cur.Connected {
			st = cur
			break
		}
		if cur.State == AuthFailed {
			t.Fatalf("device login failed unexpectedly: %+v", cur)
		}
		time.Sleep(50 * time.Millisecond)
	}
	if !st.Connected || st.Email != "dev@example.com" || st.OrgID != "wrk_go" || st.OrgName != "Go Team" {
		t.Fatalf("unexpected signed-in status: %+v", st)
	}

	// Verify 0600 secret storage and reload persistence.
	credPath := filepath.Join(dir, openCodeOAuthFileName)
	fi, err := os.Stat(credPath)
	if err != nil {
		t.Fatalf("expected persisted OAuth file at %s: %v", credPath, err)
	}
	if fi.Mode().Perm()&0o077 != 0 {
		t.Fatalf("expected 0600 permissions on OAuth store, got %o", fi.Mode().Perm())
	}
	reloaded := newOpenCodeOAuthManager(dir, nil)
	reloaded.nowFn = getNow
	defer reloaded.Close()
	if rst := reloaded.Status("opencode-go"); !rst.Connected || rst.Email != "dev@example.com" || rst.OrgName != "Go Team" {
		t.Fatalf("reloaded manager lost OAuth state: %+v", rst)
	}

	// Verify serialized single-use rotating refresh: advance past refresh window and fire 5 concurrent resolves.
	setNow(now.Add(7 * time.Minute))
	var wg sync.WaitGroup
	tokens := make([]string, 5)
	errs := make([]error, 5)
	for i := 0; i < 5; i++ {
		idx := i
		wg.Add(1)
		go func() {
			defer wg.Done()
			tok, org, rerr := reloaded.ResolveBearerToken(ctx, "opencode-go", srv.URL+"/inference/go", "")
			if rerr == nil && org != "wrk_go" {
				t.Errorf("expected org wrk_go, got %q", org)
			}
			tokens[idx], errs[idx] = tok, rerr
		}()
	}
	wg.Wait()
	for i := 0; i < 5; i++ {
		if errs[i] != nil || tokens[i] != "oc-access-2" {
			t.Fatalf("concurrent resolve[%d] failed: tok=%q err=%v", i, tokens[i], errs[i])
		}
	}
	mu.Lock()
	gotRefreshes := refreshCalls
	mu.Unlock()
	if gotRefreshes != 1 {
		t.Fatalf("expected exactly 1 rotating refresh call across 5 concurrent requests, got %d", gotRefreshes)
	}

	// Verify Logout calls RFC 7009 revoke with the latest rotated refresh token and clears disk state.
	cleared := reloaded.Logout(ctx, "opencode-go")
	if cleared.Connected {
		t.Fatalf("expected Logout to disconnect provider, got %+v", cleared)
	}
	mu.Lock()
	gotRevokedTok, gotRevokedClient := revokedToken, revokedClient
	mu.Unlock()
	if gotRevokedTok != "oc-refresh-2" || gotRevokedClient != openCodeOAuthClientID {
		t.Fatalf("expected revoke for latest rotated refresh token, got token=%q client=%q", gotRevokedTok, gotRevokedClient)
	}

	// Verify invalid_grant marks NeedsAuth=true.
	mgr2 := newOpenCodeOAuthManager(t.TempDir(), nil)
	mgr2.nowFn = getNow
	defer mgr2.Close()
	mgr2.mu.Lock()
	mgr2.tokens["opencode-go"] = openCodeOAuthToken{
		Server:       srv.URL + "/console",
		Access:       "stale-acc",
		Refresh:      "bad-ref",
		ExpiresAt:    getNow().Add(-time.Minute).UnixMilli(),
		RefreshAfter: getNow().Add(-2 * time.Minute).UnixMilli(),
	}
	mgr2.mu.Unlock()
	mu.Lock()
	invalidGrantOn = true
	mu.Unlock()
	if _, _, err := mgr2.ResolveBearerToken(ctx, "opencode-go", srv.URL+"/inference/go", ""); err == nil {
		t.Fatal("expected invalid_grant refresh failure")
	}
	if st2 := mgr2.Status("opencode-go"); !st2.NeedsAuth || st2.Connected {
		t.Fatalf("expected NeedsAuth=true after invalid_grant, got %+v", st2)
	}
}

func TestOpenCodeGoOAuthModelsQuotaAndMultiProtocolProxy(t *testing.T) {
	var (
		currentValidToken atomic.Value
		refreshCount      atomic.Int32
		seenOrgHeaders    sync.Map
		seenAnthropicKey  atomic.Value
		seenGeminiKeyQ    atomic.Value
		seenCodexRewrote  atomic.Bool
	)
	currentValidToken.Store("tok-initial")

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/console/auth/device/token":
			refreshCount.Add(1)
			currentValidToken.Store("tok-refreshed")
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{
				"access_token":  "tok-refreshed",
				"refresh_token": "ref-rotated",
				"expires_in":    3600,
				"org_id":        "wrk_team",
			})
			return
		}

		wantAuth := "Bearer " + currentValidToken.Load().(string)
		if r.Header.Get("Authorization") != wantAuth {
			w.WriteHeader(http.StatusUnauthorized)
			_, _ = w.Write([]byte(`{"error":"expired"}`))
			return
		}
		seenOrgHeaders.Store(r.URL.Path, r.Header.Get("x-opencode-org-id"))

		switch r.URL.Path {
		case "/inference/go/v1/models":
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{
				"data": []map[string]any{
					{"id": "kimi-k3.1-pro", "name": "Kimi K3.1 Pro", "recommended_api": "chat-completions"},
					{"id": "claude-haiku-5-5", "name": "Claude Haiku 5.5", "recommended_api": "messages"},
				},
			})
		case "/inference/go/v1/usage":
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{
				"usage": map[string]any{
					"rolling": map[string]any{"status": "ok", "percent": 25, "resetsAt": "2026-12-08T13:00:00Z"},
					"weekly":  map[string]any{"status": "ok", "percent": 40, "resetsAt": "2026-12-14T00:00:00Z"},
					"monthly": map[string]any{"status": "ok", "percent": 15, "resetsAt": "2027-01-01T00:00:00Z"},
				},
			})
		case "/inference/go/anthropic/v1/messages":
			seenAnthropicKey.Store(r.Header.Get("x-api-key"))
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"id":"msg_1","type":"message","content":[{"type":"text","text":"ok"}]}`))
		case "/inference/go/openai/v1/chat/completions":
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"id":"chat_1","choices":[{"message":{"role":"assistant","content":"hi"}}]}`))
		case "/inference/go/google/v1beta/models/gemini-4-argon:generateContent":
			seenGeminiKeyQ.Store(r.URL.Query().Get("key"))
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"candidates":[]}`))
		case "/inference/go/openai/v1/responses":
			raw, _ := io.ReadAll(r.Body)
			if strings.Contains(string(raw), `"role":"user"`) && strings.Contains(string(raw), `"input_image"`) {
				seenCodexRewrote.Store(true)
			}
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"id":"resp_1","status":"completed"}`))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer upstream.Close()

	dir := t.TempDir()
	now := time.Now()
	a := &App{
		dataDir: dir,
		settings: domain.RuntimeSettings{
			ModelProviders: []domain.CustomModelProvider{
				(domain.CustomModelProvider{
					ID:       "opencode-go",
					Name:     "OpenCode Go",
					API:      domain.ProviderAPIMulti,
					BaseURL:  upstream.URL + "/inference/go",
					AuthMode: domain.ProviderAuthOAuth,
					Enabled:  true,
					Agents:   []string{"codex", "claude", "pi", "dim"},
					Models: []domain.CustomModelEntry{
						{ID: "kimi-k3.1-pro", Enabled: true, NativeEndpoints: []string{"/v1/chat/completions"}},
						{ID: "claude-haiku-5-5", Enabled: true, NativeEndpoints: []string{"/v1/messages"}},
						{ID: "gpt-6-luna", Enabled: true, NativeEndpoints: []string{"/v1/responses"}},
					},
				}).Clone(),
			},
		},
	}
	a.openCodeOAuth = newOpenCodeOAuthManager(dir, func(_ string) { a.invalidateProviderQuotaCache() })
	defer a.openCodeOAuth.Close()
	a.openCodeOAuth.mu.Lock()
	// Seed a stale access token that upstream rejects with 401 so we verify transparent 401 refresh retry!
	a.openCodeOAuth.tokens["opencode-go"] = openCodeOAuthToken{
		Server:       upstream.URL + "/console",
		Access:       "tok-stale-triggers-401",
		Refresh:      "ref-1",
		ExpiresAt:    now.Add(time.Hour).UnixMilli(),
		RefreshAfter: now.Add(50 * time.Minute).UnixMilli(),
		Email:        "go@example.com",
		OrgID:        "wrk_team",
		OrgName:      "Go Team",
		UpdatedAt:    now.Unix(),
	}
	a.openCodeOAuth.mu.Unlock()

	ctx := context.Background()

	// 1. providers.oauth.status RPC exposes public metadata without secrets.
	rawStatus, err := a.Handle(ctx, ipc.Request{Method: "providers.oauth.status"})
	if err != nil {
		t.Fatalf("providers.oauth.status failed: %v", err)
	}
	stResp := rawStatus.(ProviderOAuthStatusResponse)
	if !stResp.Providers["opencode-go"].Connected || stResp.Providers["opencode-go"].OrgName != "Go Team" {
		t.Fatalf("unexpected oauth status response: %+v", stResp)
	}

	// 2. Fetch models with OAuth mode triggers 401 refresh retry and succeeds.
	modelsRes := a.fetchProviderModels(ctx, FetchProviderModelsParams{
		ProviderID: "opencode-go",
		API:        domain.ProviderAPIMulti,
		BaseURL:    upstream.URL + "/inference/go",
		AuthMode:   domain.ProviderAuthOAuth,
	})
	if modelsRes.Error != "" || len(modelsRes.Models) != 2 {
		t.Fatalf("expected 2 OpenCode Go OAuth models after refresh retry, got %+v", modelsRes)
	}
	if refreshCount.Load() != 1 {
		t.Fatalf("expected 1 refresh triggered by 401 retry, got %d", refreshCount.Load())
	}

	// 3. Test connection with OAuth mode succeeds.
	testRes := a.testProviderConnection(ctx, TestProviderConnectionParams{
		ProviderID: "opencode-go",
		API:        domain.ProviderAPIMulti,
		BaseURL:    upstream.URL + "/inference/go",
		AuthMode:   domain.ProviderAuthOAuth,
	})
	if !testRes.OK || testRes.ModelCount != 2 {
		t.Fatalf("expected OAuth test_connection OK, got %+v", testRes)
	}

	// 4. Quota fetch works with OAuth mode and sends x-opencode-org-id.
	quotaRes := a.fetchProviderQuotas(ctx, ProviderQuotasParams{Force: true})
	q, ok := quotaRes.Providers["opencode-go"]
	if !ok || q.Error != "" || q.Quota == nil || len(q.Quota.Buckets) != 3 {
		t.Fatalf("expected 3 OpenCode Go OAuth quota buckets, got %+v", q)
	}
	if gotOrg, _ := seenOrgHeaders.Load("/inference/go/v1/usage"); gotOrg != "wrk_team" {
		t.Fatalf("expected x-opencode-org-id=wrk_team on usage endpoint, got %v", gotOrg)
	}

	// 5. Local provider proxy works across Anthropic, OpenAI Chat, Gemini, and Codex Responses compat!
	proxyBase, proxyToken := a.ensureProviderProxy()
	defer a.closeProviderProxy()
	if proxyBase == "" || proxyToken == "" {
		t.Fatal("expected local provider proxy to start")
	}

	// 5a. Anthropic via /_kephal/provider/opencode-go/anthropic-messages (strips placeholder x-api-key)
	anthReq, _ := http.NewRequest(http.MethodPost, proxyBase+"/_kephal/provider/opencode-go/anthropic-messages/v1/messages", bytes.NewReader([]byte(`{"model":"claude-haiku-5-5","max_tokens":16,"messages":[{"role":"user","content":"hi"}]}`)))
	anthReq.Header.Set("x-api-key", proxyToken)
	anthResp, err := http.DefaultClient.Do(anthReq)
	if err != nil {
		t.Fatalf("anthropic oauth proxy request failed: %v", err)
	}
	_ = anthResp.Body.Close()
	if anthResp.StatusCode != http.StatusOK {
		t.Fatalf("anthropic oauth proxy status = %d, want 200", anthResp.StatusCode)
	}
	if leaked, _ := seenAnthropicKey.Load().(string); leaked != "" {
		t.Fatalf("expected placeholder x-api-key stripped on OAuth upstream, got %q", leaked)
	}
	if gotOrg, _ := seenOrgHeaders.Load("/inference/go/anthropic/v1/messages"); gotOrg != "wrk_team" {
		t.Fatalf("expected x-opencode-org-id=wrk_team on anthropic route, got %v", gotOrg)
	}

	// 5b. OpenAI Chat via /_kephal/provider/opencode-go/openai-completions
	chatReq, _ := http.NewRequest(http.MethodPost, proxyBase+"/_kephal/provider/opencode-go/openai-completions/chat/completions", bytes.NewReader([]byte(`{"model":"kimi-k3.1-pro","messages":[{"role":"user","content":"hi"}]}`)))
	chatReq.Header.Set("Authorization", "Bearer "+proxyToken)
	chatResp, err := http.DefaultClient.Do(chatReq)
	if err != nil {
		t.Fatalf("openai chat oauth proxy failed: %v", err)
	}
	_ = chatResp.Body.Close()
	if chatResp.StatusCode != http.StatusOK {
		t.Fatalf("openai chat oauth proxy status = %d, want 200", chatResp.StatusCode)
	}

	// 5c. Gemini via /_kephal/provider/opencode-go/google-generative-ai (strips ?key=<proxyToken>)
	gemReq, _ := http.NewRequest(http.MethodPost, proxyBase+"/_kephal/provider/opencode-go/google-generative-ai/models/gemini-4-argon:generateContent?key="+proxyToken, bytes.NewReader([]byte(`{"contents":[]}`)))
	gemResp, err := http.DefaultClient.Do(gemReq)
	if err != nil {
		t.Fatalf("gemini oauth proxy failed: %v", err)
	}
	_ = gemResp.Body.Close()
	if gemResp.StatusCode != http.StatusOK {
		t.Fatalf("gemini oauth proxy status = %d, want 200", gemResp.StatusCode)
	}
	if leakedQ, _ := seenGeminiKeyQ.Load().(string); leakedQ != "" {
		t.Fatalf("expected proxy token stripped from Gemini query param, got %q", leakedQ)
	}

	// 5d. Codex Responses via /_kephal/codex-provider/opencode-go/responses (OAuth + tool-image compat!)
	codexPayload := `{"model":"gpt-6-luna","input":[{"type":"function_call_output","call_id":"call_1","output":[{"type":"input_text","text":"screenshot"},{"type":"input_image","image_url":"data:image/png;base64,AAAA"}]}]}`
	codexReq, _ := http.NewRequest(http.MethodPost, proxyBase+"/_kephal/codex-provider/opencode-go/responses", strings.NewReader(codexPayload))
	codexReq.Header.Set("Authorization", "Bearer "+proxyToken)
	codexResp, err := http.DefaultClient.Do(codexReq)
	if err != nil {
		t.Fatalf("codex oauth proxy failed: %v", err)
	}
	_ = codexResp.Body.Close()
	if codexResp.StatusCode != http.StatusOK {
		t.Fatalf("codex oauth proxy status = %d, want 200", codexResp.StatusCode)
	}
	if !seenCodexRewrote.Load() {
		t.Fatal("expected Codex Responses compat proxy to lift tool image while authenticating via OAuth")
	}
	if gotOrg, _ := seenOrgHeaders.Load("/inference/go/openai/v1/responses"); gotOrg != "wrk_team" {
		t.Fatalf("expected x-opencode-org-id=wrk_team on Codex Responses route, got %v", gotOrg)
	}
}
