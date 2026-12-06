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
