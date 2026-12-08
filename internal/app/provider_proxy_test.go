package app

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

func TestProviderProxyDynamicCodexBridgeForPi(t *testing.T) {
	home := t.TempDir()
	codexDir := filepath.Join(home, ".codex")
	if err := os.MkdirAll(codexDir, 0o700); err != nil {
		t.Fatal(err)
	}
	authPath := filepath.Join(codexDir, "auth.json")
	writeAuth := func(token, accountID string) {
		t.Helper()
		raw := fmt.Sprintf(`{"auth_mode":"chatgpt","tokens":{"access_token":%q,"refresh_token":"rt_host","account_id":%q}}`, token, accountID)
		if err := os.WriteFile(authPath, []byte(raw), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	writeAuth("real_tok_v1", "acct_v1")

	var mu sync.Mutex
	var gotAuths, gotAccounts, gotPaths []string
	var leakedProxyHdr bool
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		gotAuths = append(gotAuths, r.Header.Get("Authorization"))
		gotAccounts = append(gotAccounts, r.Header.Get("chatgpt-account-id"))
		gotPaths = append(gotPaths, r.URL.Path)
		if r.Header.Get(proxyTokenHeader) != "" {
			leakedProxyHdr = true
		}
		mu.Unlock()
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		_, _ = io.WriteString(w, "data: {\"ok\":true}\n\n")
	}))
	defer upstream.Close()

	settings := domain.DefaultRuntimeSettings()
	settings.Runtimes["codex"] = domain.RuntimeConfig{Env: []domain.EnvVar{{Key: "CODEX_HOME", Value: codexDir}}}
	var setMu sync.Mutex
	px, err := newProviderProxy(func() domain.RuntimeSettings {
		setMu.Lock()
		defer setMu.Unlock()
		return settings.Clone()
	}, home)
	if err != nil {
		t.Fatal(err)
	}
	defer px.Close()
	px.codexOAuthUpstream = upstream.URL

	// 1. Unauthorized request must be rejected with 401.
	resp, err := http.Post(px.BaseURL()+"/_kephal/pi-codex/codex/responses", "application/json", strings.NewReader(`{}`))
	if err != nil {
		t.Fatal(err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 for unauthenticated request, got %d", resp.StatusCode)
	}

	// 2. Request authenticated via unsigned placeholder JWT uses freshest ~/.codex/auth.json v1.
	placeholderJWT := agent.PiCodexPlaceholderJWT(px.Token(), "acct_v1")
	doReq := func() *http.Response {
		t.Helper()
		req, err := http.NewRequest(http.MethodPost, px.BaseURL()+"/_kephal/pi-codex/codex/responses", strings.NewReader(`{"model":"gpt-5.4"}`))
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("Authorization", "Bearer "+placeholderJWT)
		req.Header.Set(proxyTokenHeader, px.Token())
		r, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		return r
	}

	r1 := doReq()
	b1, _ := io.ReadAll(r1.Body)
	_ = r1.Body.Close()
	if r1.StatusCode != http.StatusOK || !strings.Contains(string(b1), `"ok":true`) {
		t.Fatalf("unexpected v1 response: status=%d body=%s", r1.StatusCode, b1)
	}

	// 3. Simulate `codex login` rotating ~/.codex/auth.json on disk without restarting Pi.
	writeAuth("real_tok_v2", "acct_v2")
	r2 := doReq()
	_ = r2.Body.Close()
	if r2.StatusCode != http.StatusOK {
		t.Fatalf("unexpected v2 response status=%d", r2.StatusCode)
	}

	mu.Lock()
	if leakedProxyHdr {
		t.Fatalf("internal proxy token header leaked upstream")
	}
	if len(gotAuths) != 2 || gotAuths[0] != "Bearer real_tok_v1" || gotAuths[1] != "Bearer real_tok_v2" {
		t.Fatal("expected dynamic token refresh v1->v2")
	}
	if len(gotAccounts) != 2 || gotAccounts[0] != "acct_v1" || gotAccounts[1] != "acct_v2" {
		t.Fatal("expected dynamic account refresh acct_v1->acct_v2")
	}
	if gotPaths[0] != "/codex/responses" {
		t.Fatalf("unexpected forwarded path: %v", gotPaths)
	}
	mu.Unlock()

	// 4. Disabling Codex->Pi bridge immediately blocks proxy traffic with 403.
	setMu.Lock()
	off := false
	settings.BridgeCodexToPi = &off
	setMu.Unlock()
	r3 := doReq()
	_ = r3.Body.Close()
	if r3.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 when BridgeCodexToPi=false, got %d", r3.StatusCode)
	}
}

func TestProviderProxyCodexResponsesOverChatCompletionsSSE(t *testing.T) {
	var capturedAuth, capturedCustomHdr, capturedPath string
	var capturedReq map[string]any

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		capturedAuth = r.Header.Get("Authorization")
		capturedCustomHdr = r.Header.Get("X-Custom-Hdr")
		capturedPath = r.URL.Path
		raw, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(raw, &capturedReq)

		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		chunks := []string{
			`{"id":"chatcmpl_1","model":"deepseek-reasoner","choices":[{"index":0,"delta":{"reasoning_content":"Let me check "}}]}`,
			`{"id":"chatcmpl_1","model":"deepseek-reasoner","choices":[{"index":0,"delta":{"reasoning_content":"the file."}}]}`,
			`{"id":"chatcmpl_1","model":"deepseek-reasoner","choices":[{"index":0,"delta":{"content":"Here is "}}]}`,
			`{"id":"chatcmpl_1","model":"deepseek-reasoner","choices":[{"index":0,"delta":{"content":"the result."}}]}`,
			`{"id":"chatcmpl_1","model":"deepseek-reasoner","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_read_1","type":"function","function":{"name":"read_file","arguments":"{\"path\":"}}]}}]}`,
			`{"id":"chatcmpl_1","model":"deepseek-reasoner","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"main.go\"}"}}]}}]}`,
			`{"id":"chatcmpl_1","model":"deepseek-reasoner","choices":[],"usage":{"prompt_tokens":120,"completion_tokens":45,"total_tokens":165}}`,
		}
		for _, c := range chunks {
			_, _ = fmt.Fprintf(w, "data: %s\n\n", c)
		}
		_, _ = io.WriteString(w, "data: [DONE]\n\n")
	}))
	defer upstream.Close()

	settings := domain.DefaultRuntimeSettings()
	settings.ModelProviders = []domain.CustomModelProvider{
		{
			ID:      "deepseek",
			Name:    "DeepSeek",
			API:     domain.ProviderAPIOpenAICompletions,
			BaseURL: upstream.URL + "/v1",
			APIKey:  "sk-ds-secret",
			Headers: map[string]string{"X-Custom-Hdr": "ok"},
			Enabled: true,
			Agents:  []string{"pi", "codex"},
			Models: []domain.CustomModelEntry{
				{ID: "deepseek-reasoner", Name: "DeepSeek R1", Enabled: true, Reasoning: true},
			},
		},
	}

	px, err := newProviderProxy(func() domain.RuntimeSettings { return settings.Clone() }, t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer px.Close()

	responsesPayload := map[string]any{
		"model":             "deepseek-reasoner",
		"stream":            true,
		"instructions":      "You are a concise coding assistant.",
		"max_output_tokens": 2048,
		"input": []any{
			map[string]any{
				"type": "message",
				"role": "user",
				"content": []any{
					map[string]any{"type": "input_text", "text": "Inspect main.go"},
				},
			},
			map[string]any{
				"type":      "function_call",
				"call_id":   "call_prev_1",
				"name":      "list_files",
				"arguments": `{"dir":"."}`,
			},
			map[string]any{
				"type":    "function_call_output",
				"call_id": "call_prev_1",
				"output":  "main.go\ngo.mod",
			},
		},
		"tools": []any{
			map[string]any{
				"type":        "function",
				"name":        "read_file",
				"description": "Reads a file",
				"parameters":  map[string]any{"type": "object", "properties": map[string]any{"path": map[string]any{"type": "string"}}},
			},
		},
	}
	reqBytes, _ := json.Marshal(responsesPayload)
	req, err := http.NewRequest(http.MethodPost, px.BaseURL()+"/_kephal/codex-chat/deepseek/responses", bytes.NewReader(reqBytes))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+px.Token())

	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		raw, _ := io.ReadAll(resp.Body)
		t.Fatalf("expected 200, got %d: %s", resp.StatusCode, raw)
	}

	// Verify outbound translation to Chat Completions.
	if capturedPath != "/v1/chat/completions" || capturedAuth != "Bearer sk-ds-secret" || capturedCustomHdr != "ok" {
		t.Fatalf("unexpected upstream request headers/path: path=%q auth=%q custom=%q", capturedPath, capturedAuth, capturedCustomHdr)
	}
	msgs, _ := capturedReq["messages"].([]any)
	if len(msgs) != 4 {
		t.Fatalf("expected 4 translated messages (system, user, assistant tool_calls, tool), got %d: %#v", len(msgs), msgs)
	}
	if msgs[0].(map[string]any)["role"] != "system" || msgs[1].(map[string]any)["role"] != "user" ||
		msgs[2].(map[string]any)["role"] != "assistant" || msgs[3].(map[string]any)["role"] != "tool" {
		t.Fatalf("unexpected translated message roles: %#v", msgs)
	}
	if tools, ok := capturedReq["tools"].([]any); !ok || len(tools) != 1 {
		t.Fatalf("expected 1 translated function tool, got %#v", capturedReq["tools"])
	}

	// Parse translated OpenAI Responses SSE events.
	var (
		eventTypes     []string
		reasonBuf      strings.Builder
		textBuf        strings.Builder
		toolArgsBuf    strings.Builder
		completedEvent map[string]any
	)
	scanner := bufio.NewScanner(resp.Body)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if !strings.HasPrefix(line, "data:") {
			continue
		}
		var ev map[string]any
		if err := json.Unmarshal([]byte(strings.TrimSpace(strings.TrimPrefix(line, "data:"))), &ev); err != nil {
			t.Fatalf("invalid SSE JSON %q: %v", line, err)
		}
		typ, _ := ev["type"].(string)
		eventTypes = append(eventTypes, typ)
		switch typ {
		case "response.reasoning_summary_text.delta":
			reasonBuf.WriteString(ev["delta"].(string))
		case "response.output_text.delta":
			textBuf.WriteString(ev["delta"].(string))
		case "response.function_call_arguments.delta":
			toolArgsBuf.WriteString(ev["delta"].(string))
		case "response.completed":
			completedEvent = ev
		}
	}

	if reasonBuf.String() != "Let me check the file." {
		t.Fatalf("unexpected reassembled reasoning: %q", reasonBuf.String())
	}
	if textBuf.String() != "Here is the result." {
		t.Fatalf("unexpected reassembled text: %q", textBuf.String())
	}
	if toolArgsBuf.String() != `{"path":"main.go"}` {
		t.Fatalf("unexpected reassembled function_call args: %q", toolArgsBuf.String())
	}
	if completedEvent == nil {
		t.Fatalf("missing response.completed event; got events=%v", eventTypes)
	}
	respDoc := completedEvent["response"].(map[string]any)
	outItems := respDoc["output"].([]any)
	if len(outItems) != 3 {
		t.Fatalf("expected 3 completed output items (reasoning, message, function_call), got %d: %#v", len(outItems), outItems)
	}
	fcItem := outItems[2].(map[string]any)
	if fcItem["type"] != "function_call" || fcItem["call_id"] != "call_read_1" || fcItem["name"] != "read_file" || fcItem["arguments"] != `{"path":"main.go"}` {
		t.Fatalf("unexpected completed function_call item: %#v", fcItem)
	}
	usage := respDoc["usage"].(map[string]any)
	if int(usage["input_tokens"].(float64)) != 120 || int(usage["output_tokens"].(float64)) != 45 || int(usage["total_tokens"].(float64)) != 165 {
		t.Fatalf("unexpected bridged usage: %#v", usage)
	}
}

func TestProviderProxyCodexResponsesOverChatCompletionsNonStreaming(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{
			"id":"chatcmpl_2",
			"model":"deepseek-chat",
			"choices":[{"index":0,"message":{"role":"assistant","reasoning_content":"Quick plan","content":"All done.","tool_calls":[{"id":"call_9","type":"function","function":{"name":"run_cmd","arguments":"{\"cmd\":\"ls\"}"}}]}}],
			"usage":{"prompt_tokens":10,"completion_tokens":20,"total_tokens":30}
		}`)
	}))
	defer upstream.Close()

	settings := domain.DefaultRuntimeSettings()
	settings.ModelProviders = []domain.CustomModelProvider{
		{
			ID:      "deepseek",
			Name:    "DeepSeek",
			API:     domain.ProviderAPIOpenAICompletions,
			BaseURL: upstream.URL + "/v1",
			APIKey:  "sk-ds",
			Enabled: true,
			Agents:  []string{"codex"},
			Models:  []domain.CustomModelEntry{{ID: "deepseek-chat", Enabled: true}},
		},
	}

	px, err := newProviderProxy(func() domain.RuntimeSettings { return settings.Clone() }, t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer px.Close()

	req, err := http.NewRequest(http.MethodPost, px.BaseURL()+"/_kephal/codex-chat/deepseek/responses",
		strings.NewReader(`{"model":"deepseek-chat","stream":false,"input":"hello"}`))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+px.Token())

	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200, got %d", resp.StatusCode)
	}
	var doc map[string]any
	if err := json.NewDecoder(resp.Body).Decode(&doc); err != nil {
		t.Fatal(err)
	}
	if doc["object"] != "response" || doc["status"] != "completed" || doc["model"] != "deepseek-chat" {
		t.Fatalf("unexpected non-streaming response envelope: %#v", doc)
	}
	out := doc["output"].([]any)
	if len(out) != 3 {
		t.Fatalf("expected 3 output items, got %#v", out)
	}
}

func TestProviderProxyDimTierInjection(t *testing.T) {
	var (
		capturedPath  string
		capturedAuth  string
		capturedToken string
		capturedBody  map[string]any
	)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		capturedPath = r.URL.Path
		capturedAuth = r.Header.Get("Authorization")
		capturedToken = r.Header.Get(proxyTokenHeader)
		raw, _ := io.ReadAll(r.Body)
		capturedBody = nil
		_ = json.Unmarshal(raw, &capturedBody)
		w.Header().Set("Content-Type", "text/event-stream")
		_, _ = io.WriteString(w, "data: {\"type\":\"response.completed\"}\n\n")
	}))
	defer upstream.Close()

	settings := domain.DefaultRuntimeSettings()
	settings.ModelProviders = []domain.CustomModelProvider{
		{
			ID:      "magpie",
			Name:    "Magpie (Local Gateway)",
			API:     domain.ProviderAPIMagpie,
			BaseURL: upstream.URL,
			Enabled: true,
			Agents:  []string{"codex", "claude", "pi", "dim"},
			Models: []domain.CustomModelEntry{
				{ID: "codex/gpt-6.2-sol", Name: "GPT-6.2-Sol", Enabled: true},
			},
		},
	}

	px, err := newProviderProxy(func() domain.RuntimeSettings { return settings.Clone() }, t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer px.Close()

	for _, tier := range []string{"priority", "ultrafast"} {
		req, err := http.NewRequest(http.MethodPost, px.BaseURL()+"/_kephal/dim-tier/magpie/"+tier+"/responses",
			strings.NewReader(`{"model":"codex/gpt-6.2-sol","stream":true,"input":"hi"}`))
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set(proxyTokenHeader, px.Token())

		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		_, _ = io.ReadAll(resp.Body)
		resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("tier=%s expected 200, got %d", tier, resp.StatusCode)
		}
		if capturedPath != "/v1/responses" || capturedAuth != "Bearer magpie-dim" || capturedToken != "" {
			t.Fatalf("tier=%s unexpected upstream forwarding: path=%q auth=%q leakedToken=%q", tier, capturedPath, capturedAuth, capturedToken)
		}
		if capturedBody["service_tier"] != tier || capturedBody["model"] != "codex/gpt-6.2-sol" {
			t.Fatalf("tier=%s expected service_tier injected into payload, got %#v", tier, capturedBody)
		}
	}
}

func TestProviderProxyCodexResponsesForGenericClients(t *testing.T) {
	home := t.TempDir()
	codexDir := filepath.Join(home, ".codex")
	t.Setenv("CODEX_HOME", codexDir)
	if err := os.MkdirAll(codexDir, 0o700); err != nil {
		t.Fatal(err)
	}
	authPath := filepath.Join(codexDir, "auth.json")
	writeAuth := func(raw string) {
		t.Helper()
		if err := os.WriteFile(authPath, []byte(raw), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	writeAuth(`{"auth_mode":"chatgpt","tokens":{"access_token":"tok_oauth_1","refresh_token":"rt_1","account_id":"acct_42"}}`)

	var (
		mu          sync.Mutex
		gotPath     string
		gotAuth     string
		gotAcct     string
		gotBeta     string
		gotBody     map[string]any
		leakedProxy bool
	)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		var doc map[string]any
		_ = json.Unmarshal(raw, &doc)
		mu.Lock()
		gotPath = r.URL.Path
		gotAuth = r.Header.Get("Authorization")
		gotAcct = r.Header.Get("chatgpt-account-id")
		gotBeta = r.Header.Get("OpenAI-Beta")
		gotBody = doc
		if r.Header.Get(proxyTokenHeader) != "" {
			leakedProxy = true
		}
		mu.Unlock()
		w.Header().Set("Content-Type", "text/event-stream")
		_, _ = io.WriteString(w, "data: {\"type\":\"response.completed\"}\n\n")
	}))
	defer upstream.Close()

	settings := domain.DefaultRuntimeSettings()
	px, err := newProviderProxy(func() domain.RuntimeSettings { return settings.Clone() }, home)
	if err != nil {
		t.Fatal(err)
	}
	defer px.Close()
	px.codexOAuthUpstream = upstream.URL
	px.codexAPIUpstream = upstream.URL + "/v1"

	// 1. ChatGPT OAuth mode: /_kephal/codex-responses/tier/priority/responses
	req, err := http.NewRequest(http.MethodPost, px.BaseURL()+"/_kephal/codex-responses/tier/priority/responses",
		strings.NewReader(`{"model":"gpt-6.2-sol","stream":true,"max_output_tokens":4096,"input":"hi"}`))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set(proxyTokenHeader, px.Token())
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 in OAuth mode, got %d", resp.StatusCode)
	}
	if gotPath != "/codex/responses" || gotAuth != "Bearer tok_oauth_1" || gotAcct != "acct_42" || gotBeta != "responses=experimental" || leakedProxy {
		t.Fatalf("unexpected OAuth forwarding: path=%q authMatches=%v accountMatches=%v beta=%q leaked=%v",
			gotPath, gotAuth == "Bearer tok_oauth_1", gotAcct == "acct_42", gotBeta, leakedProxy)
	}
	if gotBody["store"] != false || gotBody["service_tier"] != "priority" {
		t.Fatalf("expected store=false and service_tier=priority, got %#v", gotBody)
	}
	if _, hasMax := gotBody["max_output_tokens"]; hasMax {
		t.Fatalf("expected max_output_tokens stripped for ChatGPT Codex backend, got %#v", gotBody)
	}
	if _, hasInstr := gotBody["instructions"]; !hasInstr {
		t.Fatalf("expected instructions field guaranteed for ChatGPT Codex backend, got %#v", gotBody)
	}

	// 2. OpenAI API Key mode: forwards to /v1/responses with Bearer sk-...
	writeAuth(`{"OPENAI_API_KEY":"sk-openai-direct"}`)
	req2, err := http.NewRequest(http.MethodPost, px.BaseURL()+"/_kephal/codex-responses/responses",
		strings.NewReader(`{"model":"gpt-6.2-sol","stream":true,"input":"hi"}`))
	if err != nil {
		t.Fatal(err)
	}
	req2.Header.Set("Content-Type", "application/json")
	req2.Header.Set(proxyTokenHeader, px.Token())
	resp2, err := http.DefaultClient.Do(req2)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = io.ReadAll(resp2.Body)
	resp2.Body.Close()
	if resp2.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 in API key mode, got %d", resp2.StatusCode)
	}
	if gotPath != "/v1/responses" || gotAuth != "Bearer sk-openai-direct" {
		t.Fatalf("unexpected API key forwarding: path=%q authMatches=%v", gotPath, gotAuth == "Bearer sk-openai-direct")
	}

	// 3. Disabled sync setting rejects with 403 Forbidden.
	off := false
	settings.BridgeCodexToPi = &off
	req3, err := http.NewRequest(http.MethodPost, px.BaseURL()+"/_kephal/codex-responses/responses",
		strings.NewReader(`{"model":"gpt-6.2-sol","input":"hi"}`))
	if err != nil {
		t.Fatal(err)
	}
	req3.Header.Set(proxyTokenHeader, px.Token())
	resp3, err := http.DefaultClient.Do(req3)
	if err != nil {
		t.Fatal(err)
	}
	resp3.Body.Close()
	if resp3.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 when sync disabled, got %d", resp3.StatusCode)
	}
}

func TestProviderProxyCodexOpenCodeGoToolImageProactiveRewrite(t *testing.T) {
	var mu sync.Mutex
	var upstreamCalls int
	var capturedBody map[string]any
	var capturedAuth, capturedUA, capturedPath, capturedCustomHdr string

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		var doc map[string]any
		_ = json.Unmarshal(raw, &doc)
		mu.Lock()
		upstreamCalls++
		capturedBody = doc
		capturedAuth = r.Header.Get("Authorization")
		capturedUA = r.Header.Get("User-Agent")
		capturedPath = r.URL.Path
		capturedCustomHdr = r.Header.Get("X-Custom-Test")
		mu.Unlock()

		// Enforce OpenCode Go's strict validation: every function_call_output.output MUST be a string.
		if inp, ok := doc["input"].([]any); ok {
			for i, item := range inp {
				m, _ := item.(map[string]any)
				if m["type"] == "function_call_output" {
					if _, isStr := m["output"].(string); !isStr {
						w.Header().Set("Content-Type", "application/json")
						w.WriteHeader(http.StatusBadRequest)
						_, _ = fmt.Fprintf(w, `{"error":{"message":"Validation failed: input/%d/output: must be string; input/%d/output: must be array; input/%d/output: must match a schema in anyOf"}}`, i, i, i)
						return
					}
				}
			}
		}

		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		_, _ = io.WriteString(w, "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_oc_1\",\"status\":\"completed\"}}\n\n")
	}))
	defer upstream.Close()

	settings := domain.DefaultRuntimeSettings()
	settings.ModelProviders = []domain.CustomModelProvider{
		{
			ID:      "opencode-go",
			Name:    "OpenCode Go",
			API:     domain.ProviderAPIMulti,
			BaseURL: upstream.URL + "/inference/go",
			APIKey:  "oc_sk_live_test",
			Headers: map[string]string{"X-Custom-Test": "ok"},
			Enabled: true,
			Agents:  []string{"codex"},
			Models:  []domain.CustomModelEntry{{ID: "subq-savant-1.4-free", Enabled: true, InputImages: true}},
		},
	}

	px, err := newProviderProxy(func() domain.RuntimeSettings { return settings.Clone() }, t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer px.Close()

	userImageURI := "data:image/png;base64,USER_IMAGE_BYTES"
	toolImageURI := "data:image/png;base64,TOOL_IMAGE_BYTES"
	reqPayload := map[string]any{
		"model":  "subq-savant-1.4-free",
		"stream": true,
		"input": []any{
			// 1. Normal user message containing an input_image (MUST remain untouched).
			map[string]any{
				"type": "message",
				"role": "user",
				"content": []any{
					map[string]any{"type": "input_text", "text": "Compare this screenshot with view_image"},
					map[string]any{"type": "input_image", "image_url": userImageURI},
				},
			},
			// 2. Parallel tool calls: call_1 (view_image) + call_2 (shell).
			map[string]any{"type": "function_call", "call_id": "call_1", "name": "view_image", "arguments": `{"path":"a.png"}`},
			map[string]any{"type": "function_call", "call_id": "call_2", "name": "shell", "arguments": `{"cmd":"ls"}`},
			// 3. Contiguous tool outputs: call_1 returns image array, call_2 returns plain string.
			map[string]any{
				"type":    "function_call_output",
				"call_id": "call_1",
				"output": []any{
					map[string]any{"type": "input_image", "image_url": toolImageURI, "detail": "high"},
				},
			},
			map[string]any{
				"type":    "function_call_output",
				"call_id": "call_2",
				"output":  "a.png\n",
			},
		},
	}
	reqBytes, _ := json.Marshal(reqPayload)
	req, err := http.NewRequest(http.MethodPost, px.BaseURL()+"/_kephal/codex-provider/opencode-go/responses", bytes.NewReader(reqBytes))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Authorization", "Bearer "+px.Token())
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	respBody, _ := io.ReadAll(resp.Body)
	resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 OK via proactive rewrite, got %d: %s", resp.StatusCode, respBody)
	}
	mu.Lock()
	defer mu.Unlock()
	if upstreamCalls != 1 {
		t.Fatalf("expected 1 upstream call (proactive rewrite with no wasted 400), got %d", upstreamCalls)
	}
	if capturedPath != "/inference/go/openai/v1/responses" || capturedAuth != "Bearer oc_sk_live_test" || capturedCustomHdr != "ok" {
		t.Fatalf("unexpected upstream request metadata: path=%q authOK=%v hdr=%q ua=%q", capturedPath, capturedAuth == "Bearer oc_sk_live_test", capturedCustomHdr, capturedUA)
	}

	inp, ok := capturedBody["input"].([]any)
	if !ok || len(inp) != 6 {
		t.Fatalf("expected 6 input items (original 5 + 1 trailing synthetic user message), got %#v", capturedBody["input"])
	}
	// Item 0: normal user message image preserved verbatim.
	u0 := inp[0].(map[string]any)
	u0Content := u0["content"].([]any)
	if u0Content[1].(map[string]any)["image_url"] != userImageURI {
		t.Fatalf("expected normal user message image preserved verbatim, got %#v", u0Content)
	}
	// Items 3 & 4: contiguous function_call_output items with string outputs.
	out1 := inp[3].(map[string]any)
	out2 := inp[4].(map[string]any)
	if out1["type"] != "function_call_output" || out2["type"] != "function_call_output" {
		t.Fatalf("expected tool outputs to stay contiguous before synthetic user message: %#v", inp[3:5])
	}
	out1Str, isStr := out1["output"].(string)
	if !isStr || !strings.Contains(out1Str, "call_1") {
		t.Fatalf("expected call_1 output rewritten to string placeholder, got %#v", out1["output"])
	}
	if out2["output"] != "a.png\n" {
		t.Fatalf("expected call_2 string output untouched, got %#v", out2["output"])
	}
	// Item 5: synthetic user message carrying the lifted tool image with preserved detail.
	syn := inp[5].(map[string]any)
	if syn["type"] != "message" || syn["role"] != "user" {
		t.Fatalf("expected trailing synthetic user message, got %#v", syn)
	}
	synContent := syn["content"].([]any)
	if len(synContent) != 2 {
		t.Fatalf("expected header text + 1 image part in synthetic user message, got %#v", synContent)
	}
	imgPart := synContent[1].(map[string]any)
	if imgPart["type"] != "input_image" || imgPart["image_url"] != toolImageURI || imgPart["detail"] != "high" {
		t.Fatalf("unexpected lifted input_image part: %#v", imgPart)
	}
}

func TestProviderProxyCodexGenericResponsesAutoFallbackAndCache(t *testing.T) {
	var mu sync.Mutex
	var callCount int
	var rejectAllImages bool

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		var doc map[string]any
		_ = json.Unmarshal(raw, &doc)
		mu.Lock()
		callCount++
		rejectImgs := rejectAllImages
		mu.Unlock()

		if inp, ok := doc["input"].([]any); ok {
			for i, item := range inp {
				m, _ := item.(map[string]any)
				if m["type"] == "function_call_output" {
					if _, isStr := m["output"].(string); !isStr {
						w.Header().Set("Content-Type", "application/json")
						w.WriteHeader(http.StatusBadRequest)
						_, _ = fmt.Fprintf(w, `{"error":{"message":"Validation failed: input/%d/output: must be string; input/%d/output: must be array; input/%d/output: must match a schema in anyOf"}}`, i, i, i)
						return
					}
				}
				if rejectImgs && m["type"] == "message" {
					if parts, ok := m["content"].([]any); ok {
						for _, part := range parts {
							if pm, ok := part.(map[string]any); ok && pm["type"] == "input_image" {
								w.Header().Set("Content-Type", "application/json")
								w.WriteHeader(http.StatusBadRequest)
								_, _ = io.WriteString(w, `{"error":{"message":"input_image is not supported by text-only model"}}`)
								return
							}
						}
					}
				}
			}
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusOK)
		_, _ = io.WriteString(w, `{"id":"resp_ok","status":"completed"}`)
	}))
	defer upstream.Close()

	var setMu sync.Mutex
	settings := domain.DefaultRuntimeSettings()
	settings.ModelProviders = []domain.CustomModelProvider{
		{
			ID:      "strict-gw",
			Name:    "Strict Gateway",
			API:     domain.ProviderAPIOpenAIResponses,
			BaseURL: upstream.URL + "/v1",
			APIKey:  "sk-strict",
			Enabled: true,
			Agents:  []string{"codex"},
			Models:  []domain.CustomModelEntry{{ID: "vision-1", Enabled: true}},
		},
	}

	px, err := newProviderProxy(func() domain.RuntimeSettings {
		setMu.Lock()
		defer setMu.Unlock()
		return settings.Clone()
	}, t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer px.Close()

	toolImgReq := `{"model":"vision-1","stream":false,"input":[{"type":"function_call","call_id":"c1","name":"view_image","arguments":"{}"},{"type":"function_call_output","call_id":"c1","output":[{"type":"input_image","image_url":"data:image/png;base64,AAA"}]}]}`
	post := func() (int, []byte) {
		t.Helper()
		req, err := http.NewRequest(http.MethodPost, px.BaseURL()+"/_kephal/codex-provider/strict-gw/responses", strings.NewReader(toolImgReq))
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("Authorization", "Bearer "+px.Token())
		req.Header.Set("Content-Type", "application/json")
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		b, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		return resp.StatusCode, b
	}

	// 1. First request tries native (400), auto-rewrites & retries -> 200 OK (2 upstream calls).
	code, body := post()
	if code != http.StatusOK {
		t.Fatalf("expected auto fallback to succeed with 200, got %d: %s", code, body)
	}
	if callCount != 2 {
		t.Fatalf("expected 2 upstream calls on first auto-fallback turn, got %d", callCount)
	}

	// 2. Second request uses cached compat state -> proactive rewrite in 1 upstream call!
	code2, body2 := post()
	if code2 != http.StatusOK || callCount != 3 {
		t.Fatalf("expected cached proactive rewrite (1 extra call, total 3), got code=%d calls=%d body=%s", code2, callCount, body2)
	}

	// 3. When upstream rejects even user-message images (e.g. text-only model), surface a readable error.
	mu.Lock()
	rejectAllImages = true
	mu.Unlock()
	code3, body3 := post()
	if code3 != http.StatusBadRequest || !strings.Contains(string(body3), "kephal_tool_image_unsupported") || !strings.Contains(string(body3), "Strict Gateway") {
		t.Fatalf("expected readable kephal_tool_image_unsupported error, got %d: %s", code3, body3)
	}

	// 4. In explicit native mode, schema 400 surfaces a readable guidance error instead of raw anyOf noise.
	setMu.Lock()
	settings.ModelProviders[0].CodexToolImageCompat = domain.CodexToolImageCompatNative
	setMu.Unlock()
	code4, body4 := post()
	if code4 != http.StatusBadRequest || !strings.Contains(string(body4), "kephal_tool_output_schema_incompatible") || !strings.Contains(string(body4), "Settings -> Model Providers") {
		t.Fatalf("expected readable kephal_tool_output_schema_incompatible error in native mode, got %d: %s", code4, body4)
	}
}

func TestProviderProxyCodexChatBridgeLiftsToolImagesToUserMessage(t *testing.T) {
	rawReq := []byte(`{
		"model": "gpt-4o",
		"stream": true,
		"input": [
			{"type": "function_call", "call_id": "call_img", "name": "view_image", "arguments": "{\"path\":\"shot.png\"}"},
			{"type": "function_call", "call_id": "call_txt", "name": "shell", "arguments": "{\"cmd\":\"pwd\"}"},
			{"type": "function_call_output", "call_id": "call_img", "output": [{"type": "input_text", "text": "Loaded shot.png"}, {"type": "input_image", "image_url": "data:image/png;base64,CHAT_IMG"}]},
			{"type": "function_call_output", "call_id": "call_txt", "output": "/tmp"}
		]
	}`)
	chatBytes, _, _, err := translateResponsesToChatCompletions(rawReq)
	if err != nil {
		t.Fatalf("translateResponsesToChatCompletions: %v", err)
	}
	var doc map[string]any
	if err := json.Unmarshal(chatBytes, &doc); err != nil {
		t.Fatal(err)
	}
	msgs, _ := doc["messages"].([]any)
	// Expected: [assistant(tool_calls), tool(call_img), tool(call_txt), user(text + image_url)]
	if len(msgs) != 4 {
		t.Fatalf("expected 4 chat messages, got %d: %#v", len(msgs), msgs)
	}
	tool1 := msgs[1].(map[string]any)
	tool2 := msgs[2].(map[string]any)
	if tool1["role"] != "tool" || tool2["role"] != "tool" {
		t.Fatalf("expected contiguous tool messages, got %#v", msgs[1:3])
	}
	if strings.Contains(tool1["content"].(string), "CHAT_IMG") {
		t.Fatalf("expected raw base64 NOT dumped into tool message content, got %q", tool1["content"])
	}
	if !strings.Contains(tool1["content"].(string), "Loaded shot.png") {
		t.Fatalf("expected text portion preserved in tool message content, got %q", tool1["content"])
	}
	userImg := msgs[3].(map[string]any)
	if userImg["role"] != "user" {
		t.Fatalf("expected lifted image user message at index 3, got %#v", userImg)
	}
	parts := userImg["content"].([]any)
	if len(parts) != 2 || parts[1].(map[string]any)["type"] != "image_url" {
		t.Fatalf("expected image_url part in user message, got %#v", parts)
	}
	if parts[1].(map[string]any)["image_url"].(map[string]any)["url"] != "data:image/png;base64,CHAT_IMG" {
		t.Fatalf("unexpected image_url payload: %#v", parts[1])
	}
}

func TestRewriteResponsesToolImagesMultiTurnHistoryPreservesOrderAndUserImages(t *testing.T) {
	raw := []byte(`{
		"model": "subq-savant-1.4-free",
		"input": [
			{"type": "message", "role": "user", "content": [{"type": "input_text", "text": "Inspect a.png"}]},
			{"type": "function_call", "call_id": "call_1", "name": "view_image", "arguments": "{\"path\":\"a.png\"}"},
			{"type": "function_call_output", "call_id": "call_1", "output": [{"type": "input_image", "image_url": "data:image/png;base64,TURN1_TOOL_IMG"}]},
			{"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "I see a red button."}]},
			{"type": "message", "role": "user", "content": [{"type": "input_text", "text": "Now compare with this one"}, {"type": "input_image", "image_url": "data:image/png;base64,TURN2_USER_IMG"}]}
		]
	}`)
	rewritten, stats, err := rewriteResponsesToolImagesToUserMessages(raw)
	if err != nil {
		t.Fatalf("rewriteResponsesToolImagesToUserMessages: %v", err)
	}
	if stats.RewrittenOutputs != 1 || stats.LiftedImages != 1 {
		t.Fatalf("unexpected rewrite stats: %+v", stats)
	}
	var doc map[string]any
	if err := json.Unmarshal(rewritten, &doc); err != nil {
		t.Fatal(err)
	}
	inp := doc["input"].([]any)
	// Order must be:
	// 0: turn-1 user
	// 1: function_call (call_1)
	// 2: function_call_output (call_1, string)
	// 3: synthetic user message with TURN1_TOOL_IMG (flushed BEFORE turn-1 assistant!)
	// 4: turn-1 assistant
	// 5: turn-2 user with TURN2_USER_IMG untouched!
	if len(inp) != 6 {
		t.Fatalf("expected 6 items, got %d: %#v", len(inp), inp)
	}
	if inp[2].(map[string]any)["type"] != "function_call_output" {
		t.Fatalf("expected item 2 to be function_call_output, got %#v", inp[2])
	}
	if _, isStr := inp[2].(map[string]any)["output"].(string); !isStr {
		t.Fatalf("expected item 2 output to be string, got %#v", inp[2])
	}
	lifted := inp[3].(map[string]any)
	if lifted["role"] != "user" || lifted["content"].([]any)[1].(map[string]any)["image_url"] != "data:image/png;base64,TURN1_TOOL_IMG" {
		t.Fatalf("expected synthetic user image message at index 3 before assistant reply, got %#v", lifted)
	}
	if inp[4].(map[string]any)["role"] != "assistant" {
		t.Fatalf("expected turn-1 assistant reply at index 4, got %#v", inp[4])
	}
	turn2User := inp[5].(map[string]any)
	if turn2User["role"] != "user" || turn2User["content"].([]any)[1].(map[string]any)["image_url"] != "data:image/png;base64,TURN2_USER_IMG" {
		t.Fatalf("expected turn-2 normal user image preserved verbatim at index 5, got %#v", turn2User)
	}
}

func TestProviderProxyStripsProxySecretsFromHeadersAndQuery(t *testing.T) {
	home := t.TempDir()
	codexDir := filepath.Join(home, ".codex")
	if err := os.MkdirAll(codexDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(codexDir, "auth.json"), []byte(`{"OPENAI_API_KEY":"real_codex_key"}`), 0o600); err != nil {
		t.Fatal(err)
	}

	type seenReq struct {
		path      string
		rawQuery  string
		auth      string
		xAPIKey   string
		xGoogKey  string
		proxyHdr  string
	}
	var mu sync.Mutex
	var got []seenReq
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		got = append(got, seenReq{
			path:     r.URL.Path,
			rawQuery: r.URL.RawQuery,
			auth:     r.Header.Get("Authorization"),
			xAPIKey:  r.Header.Get("x-api-key"),
			xGoogKey: r.Header.Get("x-goog-api-key"),
			proxyHdr: r.Header.Get(proxyTokenHeader),
		})
		mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusOK)
		_, _ = io.WriteString(w, `{"ok":true}`)
	}))
	defer upstream.Close()

	settings := domain.DefaultRuntimeSettings()
	settings.Runtimes["codex"] = domain.RuntimeConfig{Env: []domain.EnvVar{{Key: "CODEX_HOME", Value: codexDir}}}
	settings.ModelProviders = []domain.CustomModelProvider{
		{
			ID:       "acme",
			Name:     "Acme API Key Provider",
			Enabled:  true,
			API:      domain.ProviderAPIOpenAIResponses,
			BaseURL:  upstream.URL,
			APIKey:   "real_provider_secret",
			Agents:   []string{"codex", "dim", "claude"},
		},
	}

	px, err := newProviderProxy(func() domain.RuntimeSettings { return settings.Clone() }, home)
	if err != nil {
		t.Fatal(err)
	}
	defer px.Close()
	px.codexAPIUpstream = upstream.URL

	tok := px.Token()
	cases := []struct {
		name      string
		method    string
		path      string
		rawQuery  string
		authHdr   string
		body      string
		wantAuth  string
		wantQuery string
	}{
		{
			name:      "codex_responses_compat_api_key_mode",
			method:    http.MethodPost,
			path:      "/_kephal/codex-provider/acme/responses",
			rawQuery:  "key=" + tok + "&foo=bar",
			authHdr:   "x-api-key",
			body:      `{"model":"gpt-5.4","input":[]}`,
			wantAuth:  "Bearer real_provider_secret",
			wantQuery: "foo=bar",
		},
		{
			name:      "custom_provider_api_key_mode",
			method:    http.MethodPost,
			path:      "/_kephal/provider/acme/anthropic/v1/messages",
			rawQuery:  "key=" + tok + "&alt=sse",
			authHdr:   "x-api-key",
			body:      `{"model":"claude-sonnet"}`,
			wantAuth:  "Bearer real_provider_secret",
			wantQuery: "alt=sse",
		},
		{
			name:      "dim_tier_api_key_mode",
			method:    http.MethodPost,
			path:      "/_kephal/dim-tier/acme/priority/v1/responses",
			rawQuery:  "key=" + tok + "&trace=1",
			authHdr:   "x-goog-api-key",
			body:      `{"model":"gpt-5.4"}`,
			wantAuth:  "Bearer real_provider_secret",
			wantQuery: "trace=1",
		},
		{
			name:      "codex_chat_non_responses_direct_forward",
			method:    http.MethodGet,
			path:      "/_kephal/codex-chat/acme/models",
			rawQuery:  "key=" + tok + "&limit=5",
			authHdr:   "x-goog-api-key",
			wantAuth:  "Bearer real_provider_secret",
			wantQuery: "limit=5",
		},
		{
			name:      "pi_codex_bridge",
			method:    http.MethodGet,
			path:      "/_kephal/pi-codex/v1/models",
			rawQuery:  "key=" + tok + "&keep=yes",
			authHdr:   "x-api-key",
			wantAuth:  "Bearer real_codex_key",
			wantQuery: "keep=yes",
		},
		{
			name:      "codex_responses_bridge",
			method:    http.MethodPost,
			path:      "/_kephal/codex-responses/responses",
			rawQuery:  "key=" + tok + "&keep=yes",
			authHdr:   "x-goog-api-key",
			body:      `{"model":"gpt-5.4"}`,
			wantAuth:  "Bearer real_codex_key",
			wantQuery: "keep=yes",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			mu.Lock()
			before := len(got)
			mu.Unlock()

			var body io.Reader
			if tc.body != "" {
				body = strings.NewReader(tc.body)
			}
			req, err := http.NewRequest(tc.method, px.BaseURL()+tc.path+"?"+tc.rawQuery, body)
			if err != nil {
				t.Fatal(err)
			}
			req.Header.Set("Content-Type", "application/json")
			req.Header.Set(tc.authHdr, tok)
			// Also attach the other key header to verify BOTH are stripped unconditionally.
			req.Header.Set("x-api-key", tok)
			req.Header.Set("x-goog-api-key", tok)

			resp, err := http.DefaultClient.Do(req)
			if err != nil {
				t.Fatal(err)
			}
			respBody, _ := io.ReadAll(resp.Body)
			_ = resp.Body.Close()
			if resp.StatusCode != http.StatusOK {
				t.Fatalf("status=%d body=%s", resp.StatusCode, respBody)
			}

			mu.Lock()
			defer mu.Unlock()
			if len(got) != before+1 {
				t.Fatalf("expected 1 upstream request, got %d", len(got)-before)
			}
			sr := got[before]
			if sr.auth != tc.wantAuth {
				t.Fatalf("upstream Authorization = %q, want %q", sr.auth, tc.wantAuth)
			}
			if sr.xAPIKey != "" || sr.xGoogKey != "" || sr.proxyHdr != "" {
				t.Fatalf("proxy auth headers leaked upstream: x-api-key=%q x-goog-api-key=%q proxy=%q", sr.xAPIKey, sr.xGoogKey, sr.proxyHdr)
			}
			if strings.Contains(sr.rawQuery, tok) {
				t.Fatalf("proxy token leaked in upstream query: %q", sr.rawQuery)
			}
			if sr.rawQuery != tc.wantQuery {
				t.Fatalf("upstream query = %q, want %q", sr.rawQuery, tc.wantQuery)
			}
		})
	}

	// Malformed query containing the proxy secret must be dropped rather than forwarded raw.
	if sq := px.sanitizeForwardQuery("key=" + tok + "&bad=%ZZ"); sq != "" {
		t.Fatalf("expected malformed query containing proxy token to be dropped, got %q", sq)
	}
}
