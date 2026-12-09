package dim

import (
	"bufio"
	"context"
	"fmt"
	"net"
	"os"
	"path/filepath"
	goruntime "runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

type mockSink struct {
	mu           sync.Mutex
	boundSess    string
	boundModel   string
	startedTurns []string
	updates      []agent.Update
	approvals    []agent.ApprovalRequest
	resolvedIDs  []string
	approvalHook func(agent.ApprovalRequest)
}

func (s *mockSink) Bound(providerID, model string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.boundSess = providerID
	s.boundModel = model
	return nil
}

func (s *mockSink) Started(turnID string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.startedTurns = append(s.startedTurns, turnID)
	return nil
}

func (s *mockSink) Update(u agent.Update) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.updates = append(s.updates, u)
	return nil
}

func (s *mockSink) Approval(req agent.ApprovalRequest) error {
	s.mu.Lock()
	s.approvals = append(s.approvals, req)
	hook := s.approvalHook
	s.mu.Unlock()
	if hook != nil {
		hook(req)
	}
	return nil
}

func (s *mockSink) ApprovalResolved(id, state string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.resolvedIDs = append(s.resolvedIDs, id)
	return nil
}

func (s *mockSink) combinedText(kind string) string {
	s.mu.Lock()
	defer s.mu.Unlock()
	var b strings.Builder
	for _, u := range s.updates {
		if u.Kind == kind && u.Append {
			b.WriteString(u.Text)
		}
	}
	return b.String()
}

type recordedCall struct {
	Method string
	Params map[string]any
}

type mockDimServer struct {
	ln       net.Listener
	endpoint string

	mu           sync.Mutex
	conns        []net.Conn
	writeMu      sync.Mutex
	calls        []recordedCall
	maxProtocol  uint32
	features     []string
	sessionSeq   atomic.Int64
	deletedSess  []string
	attachedSess []string
	missingSess  string
	onCall       func(conn net.Conn, reqID json.RawMessage, method string, params map[string]any, send func(method string, p any))
}

func startMockDimServer(t *testing.T, name string, maxProto uint32) *mockDimServer {
	t.Helper()
	ln, ep := listenTestEndpoint(t, name)
	s := &mockDimServer{
		ln:          ln,
		endpoint:    ep,
		maxProtocol: maxProto,
		features:    []string{"session.create", "session.history", "session.input.withdraw"},
	}
	go s.acceptLoop()
	t.Cleanup(func() {
		s.mu.Lock()
		for _, c := range s.conns {
			_ = c.Close()
		}
		s.mu.Unlock()
	})
	return s
}

func (s *mockDimServer) acceptLoop() {
	for {
		conn, err := s.ln.Accept()
		if err != nil {
			return
		}
		s.mu.Lock()
		s.conns = append(s.conns, conn)
		s.mu.Unlock()
		go s.serveConn(conn)
	}
}

func (s *mockDimServer) sendJSON(conn net.Conn, payload any) {
	b, err := json.Marshal(payload)
	if err != nil {
		return
	}
	b = append(b, '\n')
	s.writeMu.Lock()
	_, _ = conn.Write(b)
	s.writeMu.Unlock()
}

func (s *mockDimServer) notify(conn net.Conn, method string, params any) {
	s.sendJSON(conn, map[string]any{
		"jsonrpc": "2.0",
		"method":  method,
		"params":  params,
	})
}

func (s *mockDimServer) replyOK(conn net.Conn, id json.RawMessage, result any) {
	s.sendJSON(conn, map[string]any{
		"jsonrpc": "2.0",
		"id":      id,
		"result":  result,
	})
}

func (s *mockDimServer) replyErr(conn net.Conn, id json.RawMessage, code int, appCode, msg string) {
	errObj := map[string]any{
		"code":    code,
		"message": msg,
	}
	if appCode != "" {
		errObj["data"] = map[string]any{"appError": appCode}
	}
	s.sendJSON(conn, map[string]any{
		"jsonrpc": "2.0",
		"id":      id,
		"error":   errObj,
	})
}

func (s *mockDimServer) serveConn(conn net.Conn) {
	reader := bufio.NewReaderSize(conn, 64*1024)
	for {
		line, err := reader.ReadBytes('\n')
		if len(strings.TrimSpace(string(line))) > 0 {
			var env rpcEnvelope
			if json.Unmarshal(line, &env) == nil && env.Method != "" {
				var p map[string]any
				if len(env.Params) > 0 {
					_ = json.Unmarshal(env.Params, &p)
				}
				s.mu.Lock()
				s.calls = append(s.calls, recordedCall{Method: env.Method, Params: p})
				hook := s.onCall
				s.mu.Unlock()

				s.dispatchCall(conn, env.ID, env.Method, p, hook)
			}
		}
		if err != nil {
			return
		}
	}
}

func (s *mockDimServer) dispatchCall(
	conn net.Conn,
	id json.RawMessage,
	method string,
	params map[string]any,
	hook func(net.Conn, json.RawMessage, string, map[string]any, func(string, any)),
) {
	switch method {
	case "hello":
		verF, _ := params["protocolVersion"].(float64)
		ver := uint32(verF)
		if ver > s.maxProtocol {
			s.replyErr(conn, id, -32000, "protocol_version", "unsupported protocol version")
			return
		}
		s.replyOK(conn, id, map[string]any{
			"instanceId":      "mock-inst",
			"serverVersion":   "0.1.0-alpha.30",
			"protocolVersion": ver,
			"daemonProfile":   map[string]any{"kind": "product"},
			"features":        s.features,
		})
	case "session.create":
		sid := fmt.Sprintf("sess-%d", s.sessionSeq.Add(1))
		if hook != nil {
			hook(conn, id, method, params, func(m string, p any) { s.notify(conn, m, p) })
			return
		}
		s.replyOK(conn, id, map[string]any{
			"sessionId": sid,
			"model":     map[string]any{"providerId": "anthropic", "modelId": "claude-sonnet-4-6"},
			"sequence":  1,
		})
	case "session.attach":
		sid, _ := params["sessionId"].(string)
		s.mu.Lock()
		unknown := sid == s.missingSess
		if !unknown {
			s.attachedSess = append(s.attachedSess, sid)
		}
		s.mu.Unlock()
		if unknown {
			s.replyErr(conn, id, -32000, "session_not_found", "session not found")
			return
		}
		if hook != nil {
			hook(conn, id, method, params, func(m string, p any) { s.notify(conn, m, p) })
			return
		}
		s.replyOK(conn, id, map[string]any{
			"sessionId":     sid,
			"cwd":           "/tmp",
			"model":         map[string]any{"providerId": "anthropic", "modelId": "claude-sonnet-4-6"},
			"sequence":      5,
			"defaultBranch": map[string]any{"branchId": "main", "sequence": 5},
		})
	case "session.delete":
		sid, _ := params["sessionId"].(string)
		s.mu.Lock()
		s.deletedSess = append(s.deletedSess, sid)
		s.mu.Unlock()
		s.replyOK(conn, id, map[string]any{"deleted": true})
	case "session.mcp_temporary.attach", "session.mcp_temporary.renew", "session.mcp_temporary.detach":
		if hook != nil {
			hook(conn, id, method, params, func(m string, p any) { s.notify(conn, m, p) })
			return
		}
		s.replyOK(conn, id, map[string]any{})
	case "session.permission.get":
		s.replyOK(conn, id, map[string]any{
			"version": 1,
			"policy":  map[string]any{"preset": "workspace-write"},
		})
	case "session.permission.update", "session.model.update":
		s.replyOK(conn, id, map[string]any{})
	case "session.context.usage":
		if hook != nil {
			hook(conn, id, method, params, func(m string, p any) { s.notify(conn, m, p) })
			return
		}
		s.replyOK(conn, id, map[string]any{
			"contextWindow":        200000,
			"outputTokens":         8192,
			"thresholdTokens":      160000,
			"estimatedInputTokens": 4200,
			"baselineSource":       "provider_baseline",
		})
	default:
		if hook != nil {
			hook(conn, id, method, params, func(m string, p any) { s.notify(conn, m, p) })
			return
		}
		s.replyOK(conn, id, map[string]any{})
	}
}

func (s *mockDimServer) recordedMethods() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]string, 0, len(s.calls))
	for _, c := range s.calls {
		out = append(out, c.Method)
	}
	return out
}

func TestNegotiateHelloStepDownToV3(t *testing.T) {
	srv := startMockDimServer(t, "hello-v3", 3)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	client, err := negotiateHello(ctx, srv.endpoint)
	if err != nil {
		t.Fatalf("negotiateHello failed: %v", err)
	}
	defer client.Close()

	if client.ProtocolVersion() != 3 {
		t.Fatalf("expected negotiated protocolVersion 3, got %d", client.ProtocolVersion())
	}
}

func TestStreamProgressRuneOffsetMergeCJKAndEmoji(t *testing.T) {
	srv := startMockDimServer(t, "cjk-stream", 4)
	srv.onCall = func(conn net.Conn, id json.RawMessage, method string, params map[string]any, send func(string, any)) {
		if method == "session.create" {
			srv.replyOK(conn, id, map[string]any{
				"sessionId": "sess-cjk",
				"model":     map[string]any{"providerId": "anthropic", "modelId": "claude-sonnet-4-6"},
				"sequence":  1,
			})
			return
		}
		if method != "session.submit" {
			srv.replyOK(conn, id, map[string]any{})
			return
		}
		sid := params["sessionId"].(string)
		srv.replyOK(conn, id, map[string]any{"event": map[string]any{"id": "inp-1"}})
		go func() {
			emitEvent := func(evType, evName string, data any) {
				send("session.event", map[string]any{
					"sessionId": sid,
					"branchId":  "main",
					"event": map[string]any{
						"id": "ev", "sequence": 1, "create_at": 1,
						"type": evType, "name": evName, "data": data,
					},
				})
			}
			emitEvent("turn", "start", map[string]any{"turn_id": "turn-1"})
			emitEvent("input", "consumed", map[string]any{"input_id": "inp-1"})
			emitEvent("step", "model-start", map[string]any{"turn_id": "turn-1", "request_id": "req-1"})
			// Thinking streamed via progress then committed in step/thinking.
			send("session.model.progress", map[string]any{
				"sessionId": sid, "branchId": "main", "requestId": "req-1",
				"thinking": "思考中🤔", "thinkingOffset": 0,
			})
			emitEvent("step", "thinking", map[string]any{"turn_id": "turn-1", "request_id": "req-1", "delta": "思考中🤔"})
			// Partial CJK+emoji progress followed by committed prefix, plus overlapping progress.
			send("session.model.progress", map[string]any{
				"sessionId": sid, "branchId": "main", "requestId": "req-1",
				"text": "你好🚀世界", "textOffset": 0,
			})
			emitEvent("step", "text", map[string]any{"turn_id": "turn-1", "request_id": "req-1", "delta": "你好🚀"})
			// Next progress advances offset to 3 runes ("你好🚀"), buffer has "世界!".
			send("session.model.progress", map[string]any{
				"sessionId": sid, "branchId": "main", "requestId": "req-1",
				"text": "世界!", "textOffset": 3,
			})
			emitEvent("step", "text", map[string]any{"turn_id": "turn-1", "request_id": "req-1", "delta": "世界!完成"})
			emitEvent("turn", "end", map[string]any{"turn_id": "turn-1", "status": "completed", "reason": "done"})
		}()
	}

	ad := NewAdapter("")
	ad.EndpointOverride = srv.endpoint
	defer ad.Close()

	sink := &mockSink{}
	ctrl := make(chan agent.Control, 4)
	ctx := agent.WithDataDir(context.Background(), t.TempDir())
	out := ad.Execute(ctx, agent.Spec{
		Thread: domain.Thread{ID: "t1", Runtime: "dim", Worktree: t.TempDir()},
		Run:    domain.Run{ID: "r1", Input: "hello"},
	}, sink, ctrl)

	if out.State != domain.Completed {
		t.Fatalf("expected Completed, got %s (%s)", out.State, out.Detail)
	}
	if got := sink.combinedText("reasoning"); got != "思考中🤔" {
		t.Fatalf("reasoning mismatch: got %q, want %q", got, "思考中🤔")
	}
	if got := sink.combinedText("assistant"); got != "你好🚀世界!完成" {
		t.Fatalf("assistant mismatch: got %q, want %q", got, "你好🚀世界!完成")
	}
	methods := srv.recordedMethods()
	attach := slices.Index(methods, "session.attach")
	submit := slices.Index(methods, "session.submit")
	if attach <= slices.Index(methods, "session.create") || submit <= attach || slices.Index(methods, "session.detach") <= submit {
		t.Fatalf("expected create, attach, submit, and detach in order, got %v", methods)
	}
}

func TestToolsApprovalAskUserSteerUsageAndTempMCP(t *testing.T) {
	srv := startMockDimServer(t, "full-flow", 4)
	t.Setenv("TEST_DIM_BEARER", "secret-tok-123")

	var mu sync.Mutex
	var approvalDecided, questionAnswered, steeredReceived string
	var mcpServers map[string]any
	token := strings.Repeat("kephal-test-token", 3)

	srv.onCall = func(conn net.Conn, id json.RawMessage, method string, params map[string]any, send func(string, any)) {
		switch method {
		case "session.create":
			srv.replyOK(conn, id, map[string]any{
				"sessionId": "sess-main",
				"model":     map[string]any{"providerId": "openai", "modelId": "gpt-5"},
				"sequence":  1,
			})
		case "session.mcp_temporary.attach":
			mu.Lock()
			mcpServers, _ = params["servers"].(map[string]any)
			mu.Unlock()
			srv.replyOK(conn, id, map[string]any{})
		case "session.submit":
			sid, _ := params["sessionId"].(string)
			mode, _ := params["mode"].(string)
			if mode == "steer" {
				mu.Lock()
				if user, ok := params["user"].(map[string]any); ok {
					if blocks, ok := user["content"].([]any); ok && len(blocks) > 0 {
						if b0, ok := blocks[0].(map[string]any); ok {
							steeredReceived, _ = b0["text"].(string)
						}
					}
				}
				mu.Unlock()
				srv.replyOK(conn, id, map[string]any{"event": map[string]any{"id": "inp-steer"}})
				send("session.event", map[string]any{
					"sessionId": sid, "branchId": "main",
					"event": map[string]any{
						"id": "e-cons", "sequence": 20, "create_at": 1,
						"type": "input", "name": "consumed",
						"data": map[string]any{"input_id": "inp-steer"},
					},
				})
				return
			}
			srv.replyOK(conn, id, map[string]any{"event": map[string]any{"id": "inp-main"}})
			go func() {
				emitEvent := func(evType, evName string, data any) {
					send("session.event", map[string]any{
						"sessionId": sid, "branchId": "main",
						"event": map[string]any{
							"id": "ev-" + evName, "sequence": 2, "create_at": 1,
							"type": evType, "name": evName, "data": data,
						},
					})
				}
				emitEvent("turn", "start", map[string]any{"turn_id": "turn-full"})
				emitEvent("input", "consumed", map[string]any{"input_id": "inp-main"})
				send("session.model.progress", map[string]any{
					"sessionId": sid, "branchId": "main", "turnId": "turn-full", "requestId": "r1",
					"tools": []any{map[string]any{"callId": "c-exec", "name": "exec", "arguments": `{"command":`}},
				})
				emitEvent("step", "tool-use-start", map[string]any{
					"turn_id": "turn-full", "request_id": "r1", "call_id": "c-exec", "name": "exec",
				})
				send("approval.request", map[string]any{
					"sessionId": sid, "branchId": "main", "requestId": "appr-1",
					"call":   map[string]any{"name": "exec", "input": map[string]any{"command": "go test"}},
					"reason": "Run tests in workspace",
				})
			}()
		case "approval.respond":
			reqID, _ := params["requestId"].(string)
			dec, _ := params["decision"].(string)
			mu.Lock()
			approvalDecided = reqID + ":" + dec
			mu.Unlock()
			srv.replyOK(conn, id, map[string]any{})
			sid, _ := params["sessionId"].(string)
			go func() {
				send("session.event", map[string]any{
					"sessionId": sid, "branchId": "main",
					"event": map[string]any{
						"id": "ev-tr", "sequence": 3, "create_at": 1,
						"type": "step", "name": "tool-result",
						"data": map[string]any{
							"turn_id": "turn-full", "request_id": "r1", "call_event_id": "ev-tc",
							"results": []any{
								map[string]any{
									"call_id": "c-exec",
									"result": map[string]any{
										"content": "ok\n",
										"effects": []any{map[string]any{"kind": "commandRun", "command": "go test", "exitCode": 2}},
									},
								},
							},
						},
					},
				})
				send("session.event", map[string]any{
					"sessionId": sid, "branchId": "main",
					"event": map[string]any{
						"id": "ev-ask", "sequence": 4, "create_at": 1,
						"type": "step", "name": "tool-call",
						"data": map[string]any{
							"turn_id": "turn-full", "request_id": "r2",
							"calls": []any{
								map[string]any{
									"id": "c-ask", "name": "ask_user",
									"input": map[string]any{
										"questions": []any{
											map[string]any{
												"id": "q1", "header": "Scope", "question": "Proceed?",
												"options": []any{
													map[string]any{"label": "Yes"},
													map[string]any{"label": "No"},
												},
											},
										},
									},
								},
							},
						},
					},
				})
			}()
		case "session.question.respond":
			mu.Lock()
			b, _ := json.Marshal(params["answers"])
			questionAnswered = string(b)
			mu.Unlock()
			srv.replyOK(conn, id, map[string]any{})
			sid, _ := params["sessionId"].(string)
			go func() {
				send("session.event", map[string]any{
					"sessionId": sid, "branchId": "main",
					"event": map[string]any{
						"id": "ev-ask-res", "sequence": 5, "create_at": 1,
						"type": "step", "name": "tool-result",
						"data": map[string]any{
							"turn_id": "turn-full", "request_id": "r2", "call_event_id": "ev-ask",
							"results": []any{map[string]any{"call_id": "c-ask", "result": map[string]any{"content": "answered"}}},
						},
					},
				})
				send("session.event", map[string]any{
					"sessionId": sid, "branchId": "main",
					"event": map[string]any{
						"id": "ev-usage", "sequence": 6, "create_at": 1,
						"type": "model", "name": "usage",
						"data": map[string]any{
							"turn_id": "turn-full", "request_id": "r2",
							"usage": map[string]any{"promptTokens": 1200, "completionTokens": 300, "totalTokens": 1500, "cacheReadTokens": 400},
						},
					},
				})
				send("session.event", map[string]any{
					"sessionId": sid, "branchId": "main",
					"event": map[string]any{
						"id": "ev-end", "sequence": 7, "create_at": 1,
						"type": "turn", "name": "end",
						"data": map[string]any{"turn_id": "turn-full", "status": "completed", "reason": "done"},
					},
				})
			}()
		case "session.context.usage":
			srv.replyOK(conn, id, map[string]any{
				"contextWindow":        200000,
				"outputTokens":         8192,
				"thresholdTokens":      160000,
				"estimatedInputTokens": 4200,
				"baselineSource":       "provider_baseline",
			})
		default:
			srv.replyOK(conn, id, map[string]any{})
		}
	}

	ad := NewAdapter("")
	ad.EndpointOverride = srv.endpoint
	defer ad.Close()

	ctrl := make(chan agent.Control, 8)
	sink := &mockSink{
		approvalHook: func(req agent.ApprovalRequest) {
			if req.Method == "item/tool/requestUserInput" {
				ctrl <- agent.Control{Kind: "steer", Text: "check stderr too"}
				ctrl <- agent.Control{Kind: "approval", ID: req.ID, Decision: `answer:{"q1":["Yes","custom detail"]}`}
			} else {
				ctrl <- agent.Control{Kind: "approval", ID: req.ID, Decision: "allow_once"}
			}
		},
	}

	ctx := agent.WithDataDir(context.Background(), t.TempDir())
	out := ad.Execute(ctx, agent.Spec{
		Thread: domain.Thread{ID: "t-full", Runtime: "dim", Worktree: t.TempDir(), PermissionMode: domain.ModeAutoAcceptEdits},
		Run:    domain.Run{ID: "r-full", Input: "run checks"},
		Tools:  &agent.ToolAccess{Token: token, ThreadID: "t-full"},
		Profile: &agent.RuntimeProfile{
			MCPServers: []domain.MCPServerConfig{
				{ID: domain.BuiltinWorkspaceMCPID, Command: "kephal", Args: []string{"mcp"}},
				{ID: domain.BuiltinComputerMCPID, Command: "kephal", Args: []string{"computer-mcp"}},
				{ID: domain.BuiltinBrowserMCPID, Command: "kephal", Args: []string{"browser-mcp"}},
				{ID: "local-mcp", Command: "npx", Args: []string{"-y", "mcp"}, Env: map[string]string{"FOO": "bar"}},
				{ID: "remote-mcp", Transport: domain.MCPTransportHTTP, URL: "https://mcp.example.com", BearerTokenEnv: "TEST_DIM_BEARER"},
			},
		},
	}, sink, ctrl)

	if out.State != domain.Completed {
		t.Fatalf("expected Completed, got %s (%s)", out.State, out.Detail)
	}
	mu.Lock()
	defer mu.Unlock()
	for _, id := range []string{domain.BuiltinWorkspaceMCPID, domain.BuiltinComputerMCPID, domain.BuiltinBrowserMCPID} {
		server, _ := mcpServers[id].(map[string]any)
		env, _ := server["env"].(map[string]any)
		if env[agent.ToolTokenEnv] != token || env[agent.ThreadIDEnv] != "t-full" {
			t.Fatalf("expected current tool grant and thread ID in %s environment", id)
		}
	}
	local, _ := mcpServers["local-mcp"].(map[string]any)
	localEnv, _ := local["env"].(map[string]any)
	if len(localEnv) != 1 || localEnv["FOO"] != "bar" {
		t.Fatal("expected third-party stdio MCP to receive only its configured environment overrides")
	}
	remote, _ := mcpServers["remote-mcp"].(map[string]any)
	headers, _ := remote["headers"].(map[string]any)
	if len(headers) != 1 || headers["Authorization"] != "Bearer secret-tok-123" {
		t.Fatal("expected HTTP MCP to receive only its configured bearer authorization")
	}
	if !slices.Contains(srv.recordedMethods(), "session.mcp_temporary.detach") {
		t.Fatalf("expected session.mcp_temporary.detach, calls=%v", srv.recordedMethods())
	}
	if approvalDecided != "appr-1:allow" {
		t.Fatalf("expected approval decision appr-1:allow, got %q", approvalDecided)
	}
	if steeredReceived != "check stderr too" {
		t.Fatalf("expected steer text captured, got %q", steeredReceived)
	}
	if !strings.Contains(questionAnswered, `"selected":["Yes"]`) || !strings.Contains(questionAnswered, `"custom":"custom detail"`) {
		t.Fatalf("unexpected ask_user answer payload: %s", questionAnswered)
	}

	var sawToolProgress, sawFailedExec, sawUsage bool
	for _, u := range sink.updates {
		if u.ID == "tool-c-exec" && u.Status == "inProgress" && u.Text == `{"command":` {
			sawToolProgress = true
		}
		if u.ID == "tool-c-exec" && u.ExitCode != nil && *u.ExitCode == 2 && u.Status == "failed" {
			sawFailedExec = true
		}
		if u.ID == "usage" {
			if m, ok := domain.ParseUsage(u.Text); ok && m.ContextTokens == 4200 && m.ContextWindow == 200000 {
				sawUsage = true
			}
		}
	}
	if !sawToolProgress {
		t.Fatal("expected streamed tool arguments before tool execution")
	}
	if !sawFailedExec {
		t.Fatalf("expected commandRun exitCode=2 to produce failed tool update, updates=%+v", sink.updates)
	}
	if !sawUsage {
		t.Fatalf("expected structured usage metrics with contextTokens=4200, updates=%+v", sink.updates)
	}
}

func TestCancelMultiplexResumeAndEphemeralCleanup(t *testing.T) {
	srv := startMockDimServer(t, "multi", 4)
	srv.missingSess = "stale-sid"
	submitted := make(chan struct{})
	srv.onCall = func(conn net.Conn, id json.RawMessage, method string, params map[string]any, send func(string, any)) {
		if method == "session.create" {
			sid := fmt.Sprintf("sess-%d", srv.sessionSeq.Add(1))
			srv.replyOK(conn, id, map[string]any{
				"sessionId": sid,
				"model":     map[string]any{"providerId": "anthropic", "modelId": "claude-haiku-4-5"},
				"sequence":  1,
			})
			return
		}
		if method == "session.stop" {
			// Stopping a branch before its queued input starts has no turn/end.
			srv.replyOK(conn, id, map[string]any{})
			return
		}
		if method == "session.submit" {
			sid, _ := params["sessionId"].(string)
			srv.replyOK(conn, id, map[string]any{"event": map[string]any{"id": "inp-x"}})
			// Only auto-complete sessions created for quick title check (detected via test below or keep alive unless stopped).
			if strings.Contains(fmt.Sprint(params["user"]), "make title") {
				go func() {
					sendTestTurnStart(send, sid, "main", "t-ttl", "inp-x")
					send("session.event", map[string]any{
						"sessionId": sid, "branchId": "main",
						"event": map[string]any{
							"id": "e1", "sequence": 2, "create_at": 1,
							"type": "step", "name": "text",
							"data": map[string]any{"turn_id": "t-ttl", "request_id": "r1", "delta": "Title"},
						},
					})
					send("session.event", map[string]any{
						"sessionId": sid, "branchId": "main",
						"event": map[string]any{
							"id": "e2", "sequence": 3, "create_at": 1,
							"type": "turn", "name": "end",
							"data": map[string]any{"turn_id": "t-ttl", "status": "completed", "reason": "done"},
						},
					})
				}()
			} else {
				close(submitted)
			}
			return
		}
		srv.replyOK(conn, id, map[string]any{})
	}

	ad := NewAdapter("")
	ad.EndpointOverride = srv.endpoint
	defer ad.Close()
	dataDir := t.TempDir()
	ctx := agent.WithDataDir(context.Background(), dataDir)

	// 1. Unknown stale ProviderID falls back to session.create & executes cancel cleanly.
	ctrlCancel := make(chan agent.Control, 2)
	sink1 := &mockSink{}
	var wg sync.WaitGroup
	var out1 agent.Outcome
	wg.Add(1)
	go func() {
		defer wg.Done()
		out1 = ad.Execute(ctx, agent.Spec{
			Thread: domain.Thread{ID: "t-canc", Runtime: "dim", ProviderID: "stale-sid", Worktree: dataDir},
			Run:    domain.Run{ID: "r-canc", Input: "long work"},
			Profile: &agent.RuntimeProfile{
				MCPServers: []domain.MCPServerConfig{{ID: domain.BuiltinWorkspaceMCPID, Command: "kephal", Args: []string{"mcp"}}},
			},
		}, sink1, ctrlCancel)
	}()

	select {
	case <-submitted:
	case <-time.After(5 * time.Second):
		t.Fatal("the cancellable turn never submitted input")
	}
	ctrlCancel <- agent.Control{Kind: "cancel"}

	// 2. Concurrent ephemeral title run shares same RPC pipe and deletes its session on finish.
	sinkTitle := &mockSink{}
	outTitle := ad.Execute(ctx, agent.Spec{
		Thread:  domain.Thread{ID: "t-title", Runtime: "dim", Role: "title", Worktree: dataDir},
		Run:     domain.Run{ID: "r-title", Input: "make title"},
		Profile: &agent.RuntimeProfile{CleanStartup: true, MCPServers: []domain.MCPServerConfig{{ID: "ignored", Command: "x"}}},
	}, sinkTitle, make(chan agent.Control))
	wg.Wait()

	if out1.State != domain.Interrupted || out1.Detail != "Dim session interrupted." {
		t.Fatalf("expected the stop reply to confirm interruption, got %s (%s)", out1.State, out1.Detail)
	}
	if outTitle.State != domain.Completed || sinkTitle.combinedText("assistant") != "Title" {
		t.Fatalf("unexpected ephemeral title outcome: %+v text=%q", outTitle, sinkTitle.combinedText("assistant"))
	}
	srv.mu.Lock()
	deleted := len(srv.deletedSess)
	conns := len(srv.conns)
	srv.mu.Unlock()
	if deleted != 1 {
		t.Fatalf("expected ephemeral title session deleted once, got %d", deleted)
	}
	if conns != 1 {
		t.Fatalf("expected shared multiplexed daemon connection count=1, got %d", conns)
	}
	if slices.Contains(srv.recordedMethods(), "session.mcp_temporary.attach") {
		t.Fatalf("expected title and missing-grant sessions to skip MCP attach, calls=%v", srv.recordedMethods())
	}
}

func TestProbeModelsAndQuota(t *testing.T) {
	srv := startMockDimServer(t, "probe", 4)
	srv.onCall = func(conn net.Conn, id json.RawMessage, method string, params map[string]any, send func(string, any)) {
		switch method {
		case "provider.models.query":
			if params["after"] == nil {
				srv.replyOK(conn, id, map[string]any{
					"models": []any{
						map[string]any{
							"providerId": "anthropic", "providerName": "Anthropic", "disabled": false,
							"preferences": map[string]any{"reasoningEffort": "high"},
							"model": map[string]any{
								"id": "claude-sonnet-4-6", "name": "Claude Sonnet 4.6",
								"capabilities": map[string]any{"contextWindow": 200000, "reasoning": true},
								"metadata":     map[string]any{"reasoning": map[string]any{"supported": true, "effortOptions": []string{"low", "high"}}},
							},
						},
					},
					"next": map[string]any{"providerId": "anthropic", "modelId": "claude-sonnet-4-6"},
				})
				return
			}
			srv.replyOK(conn, id, map[string]any{
				"models": []any{
					map[string]any{
						"providerId": "openai", "providerName": "OpenAI", "disabled": false,
						"model": map[string]any{
							"id": "gpt-5", "name": "GPT-5",
							"capabilities": map[string]any{"contextWindow": 400000, "reasoning": true},
						},
					},
				},
			})
		case "account.providers":
			srv.replyOK(conn, id, []any{
				map[string]any{"providerId": "dim", "displayName": "Dim Cloud", "loginMethods": []string{"browser"}},
			})
		case "account.status":
			srv.replyOK(conn, id, map[string]any{
				"credentialEpoch": "e1", "generation": 1,
				"account": map[string]any{"issuer": "https://dim.sh", "subject": "u1", "email": "dev@example.com", "name": "Dev"},
			})
		case "account.usage":
			srv.replyOK(conn, id, map[string]any{
				"plan":    map[string]any{"name": "Pro", "status": "active"},
				"credits": map[string]any{"usedUnits": 250, "totalUnits": 1000, "remainingUnits": 750},
				"windows": []any{
					map[string]any{"durationHours": 5, "tokenUsed": 100, "tokenCap": 500, "expiresAt": "2030-01-01T00:00:00Z"},
				},
			})
		case "session.context.usage":
			srv.replyOK(conn, id, map[string]any{
				"contextWindow":        200000,
				"outputTokens":         8192,
				"thresholdTokens":      160000,
				"estimatedInputTokens": 4200,
				"baselineSource":       "provider_baseline",
			})
		default:
			srv.replyOK(conn, id, map[string]any{})
		}
	}

	ad := NewAdapter("")
	ad.EndpointOverride = srv.endpoint
	defer ad.Close()

	ctx := agent.WithQuotaProbe(agent.WithDataDir(context.Background(), t.TempDir()))
	info := ad.ProbeWith(ctx, domain.RuntimeConfig{})
	if !info.Available || len(info.Models) != 2 {
		t.Fatalf("expected 2 models from paginated probe, got avail=%v models=%+v diag=%s", info.Available, info.Models, info.Diagnostic)
	}
	if info.Models[0].ID != "anthropic/claude-sonnet-4-6" || info.Models[0].ContextWindow.Max != 200000 {
		t.Fatalf("unexpected first model: %+v", info.Models[0])
	}
	if info.Account == nil || !info.Account.LoggedIn || info.Account.Email != "dev@example.com" || info.Account.Plan != "Pro" || info.Account.Endpoint != "" {
		t.Fatalf("unexpected account info: %+v", info.Account)
	}
	if info.Quota == nil || len(info.Quota.Buckets) != 2 {
		t.Fatalf("unexpected quota info: %+v", info.Quota)
	}

	// Non-quota probe checks login status without invoking account.usage or stamping OAuth issuer as custom endpoint.
	baseInfo := ad.ProbeWith(agent.WithDataDir(context.Background(), t.TempDir()), domain.RuntimeConfig{})
	if !baseInfo.Available || baseInfo.Account == nil || !baseInfo.Account.LoggedIn || baseInfo.Account.Email != "dev@example.com" || baseInfo.Quota != nil {
		t.Fatalf("unexpected status-only non-quota Dim probe: acc=%+v quota=%+v", baseInfo.Account, baseInfo.Quota)
	}

	// Signed-out Dim instance (0 providers) explicitly reports LoggedIn=false.
	srvSignedOut := startMockDimServer(t, "probe-logged-out", 4)
	srvSignedOut.onCall = func(conn net.Conn, id json.RawMessage, method string, params map[string]any, send func(string, any)) {
		switch method {
		case "provider.models.query":
			srvSignedOut.replyOK(conn, id, map[string]any{"models": []any{}})
		case "account.providers":
			srvSignedOut.replyOK(conn, id, []any{})
		default:
			srvSignedOut.replyOK(conn, id, map[string]any{})
		}
	}
	adOut := NewAdapter("")
	adOut.EndpointOverride = srvSignedOut.endpoint
	defer adOut.Close()
	outInfo := adOut.ProbeWith(agent.WithQuotaProbe(agent.WithDataDir(context.Background(), t.TempDir())), domain.RuntimeConfig{})
	if outInfo.Account == nil || outInfo.Account.LoggedIn || outInfo.Quota != nil {
		t.Fatalf("expected explicit LoggedIn=false and nil Quota when signed out, got acc=%+v quota=%+v", outInfo.Account, outInfo.Quota)
	}
}

func TestResolveNpmShimUnwrapping(t *testing.T) {
	tmp := t.TempDir()
	binDir := filepath.Join(tmp, "bin")
	platPkg := dimPlatformPackageDir()
	binName := "dimcode"
	if goruntime.GOOS == "windows" {
		binName = "dimcode.exe"
	}
	nativeBin := filepath.Join(binDir, "node_modules", "dimcode", "node_modules", platPkg, "bin", binName)
	webIdx := filepath.Join(binDir, "node_modules", "dimcode", "node_modules", "dimcode-web", "web", "index.html")
	mjsPath := filepath.Join(binDir, "node_modules", "dimcode", "bin", "dimcode.mjs")
	defPlugins := filepath.Join(binDir, "node_modules", "dimcode", "node_modules", platPkg, "default-plugins.json")

	for _, p := range []string{nativeBin, webIdx, mjsPath, defPlugins} {
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte("mock"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	// Make web index sibling to platPkg as well as hoisted.
	altWeb := filepath.Join(binDir, "node_modules", "dimcode", "node_modules", platPkg, "web", "index.html")
	_ = os.MkdirAll(filepath.Dir(altWeb), 0o755)
	_ = os.WriteFile(altWeb, []byte("<html></html>"), 0o644)

	cmdShim := filepath.Join(binDir, "dimcode.cmd")
	shimContent := "@ECHO off\r\nnode \"%~dp0\\node_modules\\dimcode\\bin\\dimcode.mjs\" %*\r\n"
	if err := os.WriteFile(cmdShim, []byte(shimContent), 0o755); err != nil {
		t.Fatal(err)
	}

	got, ok := unwrapDimWrapper(cmdShim, nil)
	if !ok || filepath.Clean(got) != filepath.Clean(nativeBin) {
		t.Fatalf("expected unwrap to %q, got ok=%v path=%q", nativeBin, ok, got)
	}
	webDir, dp := discoverDimCompanions(got)
	if webDir == "" || dp == "" {
		t.Fatalf("expected companion web & default-plugins discovered, got web=%q dp=%q", webDir, dp)
	}
}

func TestCustomProviderStartupConnection(t *testing.T) {
	srv := startMockDimServer(t, "custom-startup", 4)
	var createParams map[string]any
	srv.onCall = func(conn net.Conn, id json.RawMessage, method string, params map[string]any, send func(string, any)) {
		switch method {
		case "session.create":
			createParams = params
			srv.replyOK(conn, id, map[string]any{
				"sessionId": "sess-custom",
				"model":     map[string]any{"providerId": "", "modelId": "deepseek-reasoner"},
				"sequence":  1,
			})
		case "session.submit":
			sid := params["sessionId"].(string)
			srv.replyOK(conn, id, map[string]any{"event": map[string]any{"id": "inp-custom"}})
			go func() {
				sendTestTurnStart(send, sid, "main", "turn-custom", "inp-custom")
				send("session.event", map[string]any{
					"sessionId": sid, "branchId": "main",
					"event": map[string]any{
						"id": "ev-end", "sequence": 1, "create_at": 1,
						"type": "turn", "name": "end",
						"data": map[string]any{"turn_id": "turn-custom", "status": "completed", "reason": "done"},
					},
				})
			}()
		default:
			srv.replyOK(conn, id, map[string]any{})
		}
	}

	ad := NewAdapter("")
	ad.EndpointOverride = srv.endpoint
	defer ad.Close()

	t.Setenv("DIM_DS_KEY", "sk-dim-resolved")
	sink := &mockSink{}
	ctrl := make(chan agent.Control, 4)
	ctx := agent.WithDataDir(context.Background(), t.TempDir())
	out := ad.Execute(ctx, agent.Spec{
		Thread: domain.Thread{
			ID:       "t-custom",
			Runtime:  "dim",
			Model:    "deepseek/deepseek-reasoner",
			Worktree: t.TempDir(),
		},
		Run: domain.Run{ID: "r-custom", Input: "hello"},
		ModelProviders: []domain.CustomModelProvider{
			{
				ID:      "deepseek",
				Name:    "DeepSeek",
				API:     domain.ProviderAPIOpenAICompletions,
				BaseURL: "https://api.deepseek.com/v1",
				APIKey:  "$DIM_DS_KEY",
				Headers: map[string]string{
					"Authorization": "Bearer conflicting",
					"X-Custom-Org":  "acme",
				},
				Enabled: true,
				Agents:  []string{"dim", "pi"},
				Models: []domain.CustomModelEntry{
					{ID: "deepseek-reasoner", Name: "DeepSeek R1", Enabled: true, Reasoning: true, ContextWindow: 128000, MaxTokens: 16384},
				},
			},
		},
	}, sink, ctrl)
	if out.State != domain.Completed {
		t.Fatalf("expected completed outcome, got %+v", out)
	}
	if sink.boundModel != "deepseek/deepseek-reasoner" {
		t.Fatalf("expected bound model deepseek/deepseek-reasoner, got %q", sink.boundModel)
	}
	modelWire, _ := createParams["model"].(map[string]any)
	if modelWire["modelId"] != "deepseek-reasoner" {
		t.Fatalf("expected bare modelId deepseek-reasoner, got %+v", modelWire)
	}
	if p, hasProv := modelWire["provider"]; hasProv && p != "" {
		t.Fatalf("Dim startup connection must omit explicit model.provider, got %+v", modelWire)
	}
	startup, _ := createParams["startup"].(map[string]any)
	connWire, _ := startup["connection"].(map[string]any)
	if connWire["apiFormat"] != "openai-compatible" || connWire["baseUrl"] != "https://api.deepseek.com/v1" || connWire["apiKey"] != "sk-dim-resolved" {
		t.Fatalf("unexpected startup.connection: %+v", connWire)
	}
	hdrs, _ := connWire["headers"].(map[string]any)
	if _, hasAuth := hdrs["Authorization"]; hasAuth {
		t.Fatalf("expected conflicting Authorization header omitted, got %+v", hdrs)
	}
	if hdrs["X-Custom-Org"] != "acme" {
		t.Fatalf("expected custom header preserved, got %+v", hdrs)
	}
}

func TestMagpieStartupConnectionForDim(t *testing.T) {
	magpie := (domain.CustomModelProvider{
		ID:      "magpie",
		Name:    "Magpie",
		API:     domain.ProviderAPIMagpie,
		BaseURL: "http://127.0.0.1:3425/v1",
		Enabled: true,
		Models: []domain.CustomModelEntry{
			{ID: "group/daily-coding", Name: "Daily Coding", Enabled: true, Reasoning: true, ContextWindow: 200_000, MaxTokens: 16384},
			{ID: "claude/claude-opus-4-6", Name: "Claude Opus 4.6", Enabled: true, Reasoning: true, ContextWindow: 200_000, MaxTokens: 16384, NativeEndpoints: []string{"/v1/messages"}},
		},
	}).Clone()

	sel, startup, bound, ctxWin := resolveDimCustomModel(agent.Spec{
		ModelProviders: []domain.CustomModelProvider{magpie},
	}, "magpie/group/daily-coding")
	if bound != "magpie/group/daily-coding" || ctxWin != 200_000 {
		t.Fatalf("unexpected Magpie bound/ctxWin: bound=%q ctx=%d", bound, ctxWin)
	}
	if sel == nil || sel.ModelID != "group/daily-coding" || sel.Provider != "" {
		t.Fatalf("unexpected Dim model selection: %+v", sel)
	}
	if startup == nil || startup.Connection == nil {
		t.Fatalf("expected startup.connection populated for Magpie")
	}
	conn := startup.Connection
	if conn.APIFormat != "openai-responses" || conn.BaseURL != "http://127.0.0.1:3425/v1" || conn.APIKey != "magpie-dim" {
		t.Fatalf("unexpected Magpie Dim connection: %+v", conn)
	}

	// Anthropic-native Magpie model routes directly over Dim's native anthropic apiFormat at root.
	selAnt, startupAnt, boundAnt, _ := resolveDimCustomModel(agent.Spec{
		ModelProviders: []domain.CustomModelProvider{magpie},
	}, "magpie/claude/claude-opus-4-6")
	if boundAnt != "magpie/claude/claude-opus-4-6" || selAnt == nil || selAnt.ModelID != "claude/claude-opus-4-6" {
		t.Fatalf("unexpected Anthropic-native Magpie Dim selection: sel=%+v bound=%q", selAnt, boundAnt)
	}
	if startupAnt == nil || startupAnt.Connection == nil || startupAnt.Connection.APIFormat != "anthropic" || startupAnt.Connection.BaseURL != "http://127.0.0.1:3425" || startupAnt.Connection.APIKey != "magpie-dim" {
		t.Fatalf("expected Anthropic-native Magpie model to route via anthropic root in Dim, got %+v", startupAnt)
	}

	// Unified multi-protocol OpenCode Go routes each model to its native API/endpoint and injects session + User-Agent headers.
	oc := (domain.CustomModelProvider{
		ID:      "opencode-go",
		Name:    "OpenCode Go",
		API:     domain.ProviderAPIMulti,
		BaseURL: domain.OpenCodeGoBaseURLForAPI(domain.ProviderAPIMulti),
		APIKey:  "oc_sk_secret",
		Enabled: true,
		Agents:  []string{"codex", "claude", "pi", "dim"},
		Models: []domain.CustomModelEntry{
			{ID: "kimi-k3.1-pro", Name: "Kimi K3.1 Pro", Enabled: true, Reasoning: true, ContextWindow: 1_048_576, MaxTokens: 1_048_576, NativeEndpoints: []string{"/v1/chat/completions"}},
			{ID: "claude-haiku-5-5", Name: "Claude Haiku 5.5", Enabled: true, Reasoning: true, ContextWindow: 1_000_000, MaxTokens: 128_000, NativeEndpoints: []string{"/v1/messages"}},
		},
	}).Clone()
	_, startupOC, boundOC, _ := resolveDimCustomModel(agent.Spec{
		Thread:         domain.Thread{ID: "thr-12345"},
		ModelProviders: []domain.CustomModelProvider{oc},
	}, "opencode-go/kimi-k3.1-pro")
	if boundOC != "opencode-go/kimi-k3.1-pro" || startupOC == nil || startupOC.Connection == nil {
		t.Fatalf("unexpected OpenCode Go Dim resolution: bound=%q startup=%+v", boundOC, startupOC)
	}
	if startupOC.Connection.APIFormat != "openai-compatible" || startupOC.Connection.BaseURL != "https://opencode.ai/inference/go/openai/v1" {
		t.Fatalf("expected kimi-k3.1-pro to route via openai-compatible /openai/v1, got %+v", startupOC.Connection)
	}
	if startupOC.Connection.Headers["x-opencode-session"] != "ses_thr-12345" || startupOC.Connection.Headers["User-Agent"] != "Kephal/1.0" {
		t.Fatalf("expected OpenCode Go session & user-agent headers, got %+v", startupOC.Connection.Headers)
	}
	_, startupOCAnth, _, _ := resolveDimCustomModel(agent.Spec{
		Thread:         domain.Thread{ID: "thr-12345"},
		ModelProviders: []domain.CustomModelProvider{oc},
	}, "opencode-go/claude-haiku-5-5")
	if startupOCAnth == nil || startupOCAnth.Connection == nil || startupOCAnth.Connection.APIFormat != "anthropic" || startupOCAnth.Connection.BaseURL != "https://opencode.ai/inference/go/anthropic" {
		t.Fatalf("expected claude-haiku-5-5 to route via anthropic /anthropic, got %+v", startupOCAnth)
	}
	if startupOCAnth.Connection.Headers["x-opencode-session"] != "ses_thr-12345" {
		t.Fatalf("expected x-opencode-session on Anthropic OpenCode Go route, got %+v", startupOCAnth.Connection.Headers)
	}

	// OpenCode Go in OAuth mode routes through Kephal's local proxy while preserving x-opencode-session.
	ocOAuth := oc.Clone()
	ocOAuth.AuthMode = domain.ProviderAuthOAuth
	ocOAuth.APIKey = ""
	_, startupOAuth, boundOAuth, _ := resolveDimCustomModel(agent.Spec{
		Thread:         domain.Thread{ID: "thr-oauth-1"},
		ModelProviders: []domain.CustomModelProvider{ocOAuth},
		ProxyBaseURL:   "http://127.0.0.1:51234",
		ProxyToken:     "tok-dim-oauth",
	}, "opencode-go/kimi-k3.1-pro")
	if boundOAuth != "opencode-go/kimi-k3.1-pro" || startupOAuth == nil || startupOAuth.Connection == nil {
		t.Fatalf("unexpected Dim OpenCode Go OAuth resolution: bound=%q startup=%+v", boundOAuth, startupOAuth)
	}
	if startupOAuth.Connection.BaseURL != "http://127.0.0.1:51234/_kephal/provider/opencode-go/openai-completions" ||
		startupOAuth.Connection.APIKey != "tok-dim-oauth" ||
		startupOAuth.Connection.Headers["X-Kephal-Proxy-Token"] != "tok-dim-oauth" ||
		startupOAuth.Connection.Headers["x-opencode-session"] != "ses_thr-oauth-1" {
		t.Fatalf("unexpected Dim OpenCode Go OAuth proxy connection: %+v", startupOAuth.Connection)
	}
}

func TestDimServiceTierParsingAndMagpieProxyRouting(t *testing.T) {
	// 1. Native Dim catalog metadata.serviceTier maps priority -> Fast, ultrafast -> Ultrafast.
	tiers, def := mapDimServiceTiers(&modelServiceTierWire{
		Supported: true,
		Default:   "default",
		Options:   []string{"default", "priority", "ultrafast"},
	}, "priority")
	if len(tiers) != 3 || tiers[0].Tier != domain.TierStandard || tiers[1].Tier != domain.TierFast || tiers[2].Tier != domain.TierUltrafast || def != domain.TierFast {
		t.Fatalf("unexpected mapped Dim service tiers: tiers=%+v def=%q", tiers, def)
	}

	// 2. Magpie Codex model with Fast/Ultrafast routes via /_kephal/dim-tier proxy when proxy is available.
	magpie := (domain.CustomModelProvider{
		ID:      "magpie",
		Name:    "Magpie",
		API:     domain.ProviderAPIMagpie,
		BaseURL: "http://127.0.0.1:3425",
		Enabled: true,
		Models: []domain.CustomModelEntry{
			{
				ID:      "codex/gpt-6.2-sol",
				Name:    "GPT-6.2-Sol",
				Enabled: true,
				ServiceTiers: []domain.ServiceTierOption{
					{Tier: domain.TierStandard, Name: "Standard"},
					{Tier: domain.TierFast, Name: "Fast"},
					{Tier: domain.TierUltrafast, Name: "Ultrafast"},
				},
			},
			{
				ID:              "yylx/claude-opus-5-5",
				Name:            "Claude Opus 5.5",
				Enabled:         true,
				NativeEndpoints: []string{"/v1/messages"},
			},
		},
	}).Clone()

	spec := agent.Spec{
		ModelProviders: []domain.CustomModelProvider{magpie},
		ProxyBaseURL:   "http://127.0.0.1:45678",
		ProxyToken:     "tok-dim-123",
	}

	_, stUltra, _, _, activeUltra := resolveDimCustomModelWithTier(spec, "magpie/codex/gpt-6.2-sol", domain.TierUltrafast)
	if activeUltra != domain.TierUltrafast || stUltra == nil || stUltra.Connection == nil {
		t.Fatalf("expected Ultrafast active for Magpie Codex model in Dim, got tier=%q startup=%+v", activeUltra, stUltra)
	}
	if stUltra.Connection.BaseURL != "http://127.0.0.1:45678/_kephal/dim-tier/magpie/ultrafast" || stUltra.Connection.Headers["X-Kephal-Proxy-Token"] != "tok-dim-123" {
		t.Fatalf("expected Dim Magpie Ultrafast routed through dim-tier proxy, got %+v", stUltra.Connection)
	}

	_, stFast, _, _, activeFast := resolveDimCustomModelWithTier(spec, "magpie/codex/gpt-6.2-sol", domain.TierFast)
	if activeFast != domain.TierFast || stFast.Connection.BaseURL != "http://127.0.0.1:45678/_kephal/dim-tier/magpie/priority" {
		t.Fatalf("expected Dim Magpie Fast routed with wire tier priority, got tier=%q conn=%+v", activeFast, stFast.Connection)
	}

	_, stStd, _, _, activeStd := resolveDimCustomModelWithTier(spec, "magpie/codex/gpt-6.2-sol", domain.TierStandard)
	if activeStd != domain.TierStandard || stStd.Connection.BaseURL != "http://127.0.0.1:3425/v1" {
		t.Fatalf("expected Standard speed to bypass proxy directly to Magpie, got tier=%q conn=%+v", activeStd, stStd.Connection)
	}

	// Anthropic-native model stays direct even if Ultrafast is requested.
	_, stAnth, _, _, activeAnth := resolveDimCustomModelWithTier(spec, "magpie/yylx/claude-opus-5-5", domain.TierUltrafast)
	if activeAnth != domain.TierStandard || stAnth.Connection.BaseURL != "http://127.0.0.1:3425" {
		t.Fatalf("expected Anthropic-native Magpie model to ignore speed tier and stay direct, got tier=%q conn=%+v", activeAnth, stAnth.Connection)
	}

	// 3. Preview reports serviceTier in modelPreferences.
	ad := NewAdapter("dimcode")
	prev := ad.Preview(domain.Thread{Runtime: "dim", Model: "openai-codex/gpt-6.2-sol", ServiceTier: domain.TierUltrafast}, domain.RuntimeConfig{})
	mp, _ := prev.RPCParams["modelPreferences"].(map[string]any)
	if mp["serviceTier"] != "ultrafast" {
		t.Fatalf("expected Dim preview modelPreferences.serviceTier=ultrafast, got %+v", prev.RPCParams)
	}
}

func TestDimBridgedCodexStartupConnection(t *testing.T) {
	spec := agent.Spec{
		ProxyBaseURL: "http://127.0.0.1:45678",
		ProxyToken:   "tok-codex-999",
	}

	selStd, stStd, boundStd, _, tierStd := resolveDimCustomModelWithTier(spec, "openai-codex/gpt-6.2-sol", domain.TierStandard)
	if selStd == nil || selStd.ModelID != "gpt-6.2-sol" || boundStd != "openai-codex/gpt-6.2-sol" || tierStd != domain.TierStandard {
		t.Fatalf("unexpected Standard bridged Codex selection: sel=%+v bound=%q tier=%q", selStd, boundStd, tierStd)
	}
	if stStd == nil || stStd.Connection == nil || stStd.Connection.APIFormat != "openai-responses" ||
		stStd.Connection.BaseURL != "http://127.0.0.1:45678/_kephal/codex-responses" ||
		stStd.Connection.Headers["X-Kephal-Proxy-Token"] != "tok-codex-999" {
		t.Fatalf("unexpected Standard bridged Codex startup.connection: %+v", stStd)
	}

	_, stFast, _, _, tierFast := resolveDimCustomModelWithTier(spec, "openai-codex/gpt-6.2-sol", domain.TierFast)
	if tierFast != domain.TierFast || stFast == nil || stFast.Connection == nil ||
		stFast.Connection.BaseURL != "http://127.0.0.1:45678/_kephal/codex-responses/tier/priority" {
		t.Fatalf("expected Fast bridged Codex routed via priority tier, got tier=%q startup=%+v", tierFast, stFast)
	}

	_, stUltra, _, _, tierUltra := resolveDimCustomModelWithTier(spec, "openai/gpt-6.2-sol", domain.TierUltrafast)
	if tierUltra != domain.TierUltrafast || stUltra == nil || stUltra.Connection == nil ||
		stUltra.Connection.BaseURL != "http://127.0.0.1:45678/_kephal/codex-responses/tier/ultrafast" {
		t.Fatalf("expected Ultrafast bridged OpenAI routed via ultrafast tier, got tier=%q startup=%+v", tierUltra, stUltra)
	}
}

func TestDimProbeClearsModelsWhenLoggedOut(t *testing.T) {
	srv := startMockDimServer(t, "probe-logged-out", 4)
	srv.onCall = func(conn net.Conn, id json.RawMessage, method string, params map[string]any, send func(string, any)) {
		switch method {
		case "account.providers":
			srv.replyOK(conn, id, map[string]any{
				"providers": []any{
					map[string]any{"provider": "dimcode-api-oauth", "authenticated": false},
				},
			})
		case "models.list":
			srv.replyOK(conn, id, map[string]any{
				"models": []any{
					map[string]any{"providerId": "dim", "modelId": "dim-pro-1", "displayName": "Dim Pro 1"},
				},
			})
		default:
			srv.replyOK(conn, id, map[string]any{})
		}
	}

	ad := NewAdapter("")
	ad.EndpointOverride = srv.endpoint
	defer ad.Close()

	info := ad.Probe(agent.WithDataDir(context.Background(), t.TempDir()))
	if info.Account != nil && info.Account.LoggedIn {
		t.Fatalf("expected logged-out Dim probe account, got %+v", info.Account)
	}
	if len(info.Models) != 0 {
		t.Fatalf("expected logged-out Dim probe to omit native models, got %+v", info.Models)
	}
}
