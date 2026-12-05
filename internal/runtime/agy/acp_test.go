package agy

import (
	"bufio"
	"context"
	"fmt"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

// The test binary doubles as a fake `agy acp` server when AKIVLI_FAKE_ACP is set.
func TestMain(m *testing.M) {
	if os.Getenv("AKIVLI_FAKE_ACP") == "1" {
		runFakeACPServer()
		os.Exit(0)
	}
	os.Exit(m.Run())
}

func TestACPFallbackUsesCurrentBuiltinMCPNames(t *testing.T) {
	spec := agent.Spec{
		Tools: &agent.ToolAccess{Executable: "kephal"},
	}
	servers := buildACPFallbackMCPServers(spec)
	if len(servers) != 1 || servers[0].(map[string]any)["name"] != "kephal" {
		t.Fatalf("unexpected workspace MCP fallback: %+v", servers)
	}

	spec.Profile = &agent.RuntimeProfile{MCPServers: []domain.MCPServerConfig{
		{ID: "kephal", Command: "kephal"},
		{ID: "kephal_computer", Command: "kephal", Args: []string{"computer-mcp"}},
		{ID: "custom", Command: "custom"},
	}}
	servers = buildACPFallbackMCPServers(spec)
	if len(servers) != 2 || servers[0].(map[string]any)["name"] != "kephal" || servers[1].(map[string]any)["name"] != "kephal_computer" {
		t.Fatalf("unexpected named MCP fallbacks: %+v", servers)
	}
}

func runFakeACPServer() {
	scenario := os.Getenv("AKIVLI_FAKE_ACP_SCENARIO")
	logPath := os.Getenv("AKIVLI_FAKE_ACP_LOG")
	var logMu sync.Mutex
	logf := func(format string, a ...any) {
		if logPath == "" {
			return
		}
		logMu.Lock()
		defer logMu.Unlock()
		f, err := os.OpenFile(logPath, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
		if err != nil {
			return
		}
		fmt.Fprintf(f, format+"\n", a...)
		f.Close()
	}
	var outMu sync.Mutex
	send := func(v any) {
		b, _ := json.Marshal(v)
		outMu.Lock()
		os.Stdout.Write(append(b, '\n'))
		outMu.Unlock()
	}
	state := map[string]string{"model": "gemini-4-neon", "thought_level": "high", "mode": "default"}
	opts := func(vals ...string) []map[string]string {
		out := make([]map[string]string, 0, len(vals))
		for _, v := range vals {
			out = append(out, map[string]string{"value": v, "name": v})
		}
		return out
	}
	configOptions := func() []map[string]any {
		return []map[string]any{
			{"id": "model", "category": "model", "type": "select", "currentValue": state["model"], "options": opts("gemini-4-neon", "claude-sonnet-5-5")},
			{"id": "thought_level", "category": "thought_level", "type": "select", "currentValue": state["thought_level"], "options": opts("low", "medium", "high", "xhigh")},
			{"id": "mode", "category": "mode", "type": "select", "currentValue": state["mode"], "options": opts("default", "accept-edits", "auto", "plan")},
		}
	}
	initialConfigOptions := func() []map[string]any {
		if scenario == "empty-model-catalog" || scenario == "empty-catalog-recovers-on-set-model" {
			return []map[string]any{
				{"id": "mode", "category": "mode", "type": "select", "currentValue": state["mode"], "options": opts("default", "accept-edits", "auto", "plan")},
			}
		}
		return configOptions()
	}
	update := func(sid string, u map[string]any) {
		send(map[string]any{"jsonrpc": "2.0", "method": "session/update", "params": map[string]any{"sessionId": sid, "update": u}})
	}
	responses := make(chan json.RawMessage, 4)
	cancels := make(chan struct{}, 4)
	type fakeSteerReq struct {
		id   json.RawMessage
		text string
	}
	steers := make(chan fakeSteerReq, 4)
	var promptMu sync.Mutex
	promptCount := 0
	sc := bufio.NewScanner(os.Stdin)
	sc.Buffer(make([]byte, 64<<10), 8<<20)
	for sc.Scan() {
		var m rpcMsg
		if json.Unmarshal(sc.Bytes(), &m) != nil {
			continue
		}
		if m.Method == "" {
			responses <- m.Result
			continue
		}
		logf("%s %s", m.Method, string(m.Params))
		reply := func(result any) { send(map[string]any{"jsonrpc": "2.0", "id": m.ID, "result": result}) }
		switch m.Method {
		case "initialize":
			reply(map[string]any{"protocolVersion": 1})
		case "session/new":
			reply(map[string]any{"sessionId": "sess-1", "configOptions": initialConfigOptions()})
		case "session/resume":
			var p struct {
				SessionID string `json:"sessionId"`
			}
			_ = json.Unmarshal(m.Params, &p)
			if p.SessionID == "transient-error" {
				send(map[string]any{"jsonrpc": "2.0", "id": m.ID, "error": map[string]any{"code": -32603, "message": "temporary backend timeout"}})
				continue
			}
			if p.SessionID != "sess-1" {
				send(map[string]any{"jsonrpc": "2.0", "id": m.ID, "error": map[string]any{"code": -32603, "message": "Failed to read session " + p.SessionID + "; retry, or load it with session/load"}})
				continue
			}
			reply(map[string]any{"sessionId": "sess-1", "configOptions": initialConfigOptions()})
		case "session/load":
			var p struct {
				SessionID string `json:"sessionId"`
			}
			_ = json.Unmarshal(m.Params, &p)
			if p.SessionID == "transient-error" {
				send(map[string]any{"jsonrpc": "2.0", "id": m.ID, "error": map[string]any{"code": -32603, "message": "temporary backend timeout"}})
				continue
			}
			send(map[string]any{"jsonrpc": "2.0", "id": m.ID, "error": map[string]any{"code": -32002, "message": "Session not found: " + p.SessionID}})
		case "session/set_config_option":
			var p struct {
				ConfigID string `json:"configId"`
				Value    string `json:"value"`
			}
			_ = json.Unmarshal(m.Params, &p)
			if scenario == "empty-model-catalog" && p.ConfigID == "model" {
				send(map[string]any{"jsonrpc": "2.0", "id": m.ID, "error": map[string]any{"code": -32602, "message": "Unknown model ID: " + p.Value}})
				continue
			}
			state[p.ConfigID] = p.Value
			reply(map[string]any{"configOptions": configOptions()})
		case "session/cancel":
			cancels <- struct{}{}
		case "session/prompt":
			var p struct {
				SessionID string `json:"sessionId"`
				Prompt    []struct {
					Text string `json:"text"`
				} `json:"prompt"`
			}
			_ = json.Unmarshal(m.Params, &p)
			sid, id := p.SessionID, m.ID
			promptText := ""
			if len(p.Prompt) > 0 {
				promptText = p.Prompt[0].Text
			}
			promptMu.Lock()
			promptCount++
			callNum := promptCount
			promptMu.Unlock()
			if callNum > 1 && (scenario == "steer" || scenario == "steer-double" || scenario == "steer-reject" || scenario == "steer-cancel") {
				steers <- fakeSteerReq{id: id, text: promptText}
				continue
			}
			go func() {
				if scenario == "executor-model-error" {
					update(sid, map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]string{"type": "text", "text": "\n⚠ failed to construct executor: unknown model key MODEL_PLACEHOLDER_M535: model not found\n"}})
					send(map[string]any{"jsonrpc": "2.0", "id": id, "result": map[string]any{"stopReason": "end_turn"}})
					return
				}
				update(sid, map[string]any{"sessionUpdate": "agent_thought_chunk", "content": map[string]string{"type": "text", "text": "Checking the "}})
				update(sid, map[string]any{"sessionUpdate": "agent_thought_chunk", "content": map[string]string{"type": "text", "text": "workspace."}})
				update(sid, map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]string{"type": "text", "text": "Let me look."}})
				update(sid, map[string]any{"sessionUpdate": "tool_call", "toolCallId": "call_1", "name": "run_command", "kind": "execute", "title": "echo hi", "status": "in_progress", "rawInput": map[string]any{"CommandLine": "echo hi"}})
				switch scenario {
				case "steer":
					s1 := <-steers
					// Hand off turn lease from initial prompt to steer prompt without cancelling call_1.
					send(map[string]any{"jsonrpc": "2.0", "id": id, "result": map[string]any{"stopReason": "end_turn"}})
					update(sid, map[string]any{"sessionUpdate": "tool_call_update", "toolCallId": "call_1", "status": "completed", "rawOutput": map[string]any{"output": "hi\n", "exit_code": 0}})
					update(sid, map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]string{"type": "text", "text": "Steered: " + s1.text}})
					send(map[string]any{"jsonrpc": "2.0", "id": s1.id, "result": map[string]any{"stopReason": "end_turn", "usage": map[string]int{"inputTokens": 500, "outputTokens": 100, "totalTokens": 600}}})
					return
				case "steer-double":
					s1 := <-steers
					send(map[string]any{"jsonrpc": "2.0", "id": id, "result": map[string]any{"stopReason": "end_turn"}})
					s2 := <-steers
					send(map[string]any{"jsonrpc": "2.0", "id": s1.id, "result": map[string]any{"stopReason": "end_turn"}})
					update(sid, map[string]any{"sessionUpdate": "tool_call_update", "toolCallId": "call_1", "status": "completed", "rawOutput": map[string]any{"output": "hi\n", "exit_code": 0}})
					update(sid, map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]string{"type": "text", "text": "Double: " + s1.text + " + " + s2.text}})
					send(map[string]any{"jsonrpc": "2.0", "id": s2.id, "result": map[string]any{"stopReason": "end_turn"}})
					return
				case "steer-reject":
					steer := <-steers
					update(sid, map[string]any{"sessionUpdate": "tool_call_update", "toolCallId": "call_1", "status": "completed", "rawOutput": map[string]any{"output": "hi\n", "exit_code": 0}})
					update(sid, map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]string{"type": "text", "text": "Original finished cleanly."}})
					send(map[string]any{"jsonrpc": "2.0", "id": id, "result": map[string]any{"stopReason": "end_turn"}})
					// Let the original result reach the turn loop before the rejected steer.
					time.Sleep(50 * time.Millisecond)
					send(map[string]any{"jsonrpc": "2.0", "id": steer.id, "error": map[string]any{"code": -32603, "message": "prompt already active"}})
					return
				case "steer-cancel":
					s1 := <-steers
					send(map[string]any{"jsonrpc": "2.0", "id": id, "result": map[string]any{"stopReason": "end_turn"}})
					<-cancels
					send(map[string]any{"jsonrpc": "2.0", "id": s1.id, "result": map[string]any{"stopReason": "cancelled"}})
					return
				case "permission":
					send(map[string]any{"jsonrpc": "2.0", "id": "perm-1", "method": "session/request_permission", "params": map[string]any{
						"sessionId": sid,
						"toolCall":  map[string]any{"toolCallId": "call_1", "name": "run_command", "kind": "execute", "title": "echo hi", "status": "pending", "rawInput": map[string]any{"CommandLine": "echo hi"}},
						"options":   []map[string]string{{"optionId": "allow", "name": "Allow", "kind": "allow_once"}, {"optionId": "deny", "name": "Deny", "kind": "reject_once"}},
					}})
					res := <-responses
					logf("permission-response %s", string(res))
				case "subagent-readonly-perm":
					send(map[string]any{"jsonrpc": "2.0", "id": "ro-1", "method": "session/request_permission", "params": map[string]any{
						"sessionId": sid,
						"toolCall":  map[string]any{"toolCallId": "call_ro", "name": "read_file", "kind": "read", "title": "read_file", "status": "pending"},
						"options":   []map[string]string{{"optionId": "allow", "name": "Allow", "kind": "allow_once"}, {"optionId": "deny", "name": "Deny", "kind": "reject_once"}},
					}})
					logf("ro-perm-1 %s", string(<-responses))
					send(map[string]any{"jsonrpc": "2.0", "id": "ro-2", "method": "session/request_permission", "params": map[string]any{
						"sessionId": sid,
						"toolCall":  map[string]any{"toolCallId": "call_exec", "name": "run_command", "kind": "execute", "title": "rm -rf .", "status": "pending"},
						"options":   []map[string]string{{"optionId": "allow", "name": "Allow", "kind": "allow_once"}, {"optionId": "deny", "name": "Deny", "kind": "reject_once"}},
					}})
					logf("ro-perm-2 %s", string(<-responses))
					send(map[string]any{"jsonrpc": "2.0", "id": "ro-3", "method": "session/request_permission", "params": map[string]any{
						"sessionId": sid,
						"toolCall":  map[string]any{"toolCallId": "call_write", "name": "write_file", "kind": "edit", "title": "write_file", "status": "pending"},
						"options":   []map[string]string{{"optionId": "allow", "name": "Allow", "kind": "allow_once"}},
					}})
					logf("ro-perm-3 %s", string(<-responses))
					update(sid, map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]string{"type": "text", "text": "ro checked"}})
					send(map[string]any{"jsonrpc": "2.0", "id": id, "result": map[string]any{"stopReason": "end_turn"}})
					return
				case "question":
					send(map[string]any{"jsonrpc": "2.0", "id": "ask-1", "method": "session/ask_question", "params": map[string]any{
						"sessionId": sid,
						"questions": []map[string]any{
							{"question": "Choose modules", "is_multi_select": true, "options": []string{"Sync", "Ask"}},
						},
					}})
					res := <-responses
					logf("question-response %s", string(res))
				case "cancel":
					<-cancels
					send(map[string]any{"jsonrpc": "2.0", "id": id, "result": map[string]any{"stopReason": "cancelled"}})
					return
				case "large":
					// Exceed the former 8 MiB bufio.Scanner cap in a single tool_call_update frame.
					bigOut := strings.Repeat("L", 5<<20)
					update(sid, map[string]any{
						"sessionUpdate": "tool_call_update",
						"toolCallId":    "call_1",
						"status":        "completed",
						"rawOutput":     map[string]any{"output": bigOut, "exit_code": 0},
						"content":       []map[string]any{{"type": "content", "content": map[string]string{"type": "text", "text": bigOut}}},
					})
					update(sid, map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]string{"type": "text", "text": "Large frame handled."}})
					send(map[string]any{"jsonrpc": "2.0", "id": id, "result": map[string]any{"stopReason": "end_turn"}})
					return
				case "network-warning":
					update(sid, map[string]any{
						"sessionUpdate": "tool_call_update",
						"toolCallId":    "call_1",
						"status":        "completed",
						"rawOutput":     map[string]any{"output": "hi\n", "exit_code": 0},
					})
					update(sid, map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]string{"type": "text", "text": "\n⚠ There was a network issue connecting to the server, please try again.\n"}})
					send(map[string]any{"jsonrpc": "2.0", "id": id, "result": map[string]any{"stopReason": "end_turn"}})
					return
				case "normal-warning":
					update(sid, map[string]any{
						"sessionUpdate": "tool_call_update",
						"toolCallId":    "call_1",
						"status":        "completed",
						"rawOutput":     map[string]any{"output": "hi\n", "exit_code": 0},
					})
					update(sid, map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]string{"type": "text", "text": "⚠ 注意：不要删除该配置文件。"}})
					send(map[string]any{"jsonrpc": "2.0", "id": id, "result": map[string]any{"stopReason": "end_turn"}})
					return
				case "normal-multiline-warning":
					update(sid, map[string]any{
						"sessionUpdate": "tool_call_update",
						"toolCallId":    "call_1",
						"status":        "completed",
						"rawOutput":     map[string]any{"output": "hi\n", "exit_code": 0},
					})
					update(sid, map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]string{"type": "text", "text": "⚠ 注意：不要删除该配置文件。\n当触发 rate limit 时请稍等。"}})
					send(map[string]any{"jsonrpc": "2.0", "id": id, "result": map[string]any{"stopReason": "end_turn"}})
					return
				case "verification-required":
					update(sid, map[string]any{
						"sessionUpdate": "tool_call_update",
						"toolCallId":    "call_1",
						"status":        "completed",
						"rawOutput":     map[string]any{"output": "hi\n", "exit_code": 0},
					})
					update(sid, map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]string{"type": "text", "text": "\n⚠ Verification Required\n"}})
					send(map[string]any{"jsonrpc": "2.0", "id": id, "result": map[string]any{"stopReason": "end_turn"}})
					return
				case "verification-required-trailing-ws":
					update(sid, map[string]any{
						"sessionUpdate": "tool_call_update",
						"toolCallId":    "call_1",
						"status":        "completed",
						"rawOutput":     map[string]any{"output": "hi\n", "exit_code": 0},
					})
					update(sid, map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]string{"type": "text", "text": "\n⚠ Verification Required\n"}})
					update(sid, map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]string{"type": "text", "text": "\n"}})
					send(map[string]any{"jsonrpc": "2.0", "id": id, "result": map[string]any{"stopReason": "end_turn"}})
					return
				case "verification-required-url":
					update(sid, map[string]any{
						"sessionUpdate": "tool_call_update",
						"toolCallId":    "call_1",
						"status":        "completed",
						"rawOutput":     map[string]any{"output": "hi\n", "exit_code": 0},
					})
					update(sid, map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]string{"type": "text", "text": "\n⚠ Verification Required\nPlease verify your account in your browser to continue:\nhttps://accounts.google.com/verify\n"}})
					send(map[string]any{"jsonrpc": "2.0", "id": id, "result": map[string]any{"stopReason": "end_turn"}})
					return
				}
				update(sid, map[string]any{
					"sessionUpdate": "tool_call_update",
					"toolCallId":    "call_1",
					"status":        "completed",
					"rawOutput":     map[string]any{"output": "hi\n", "exit_code": 0},
					"content":       []map[string]any{{"type": "content", "content": map[string]string{"type": "text", "text": "hi\n"}}},
				})
				update(sid, map[string]any{"sessionUpdate": "plan", "entries": []map[string]string{{"content": "Inspect", "status": "completed"}, {"content": "Report", "status": "in_progress"}}})
				update(sid, map[string]any{"sessionUpdate": "agent_thought_chunk", "content": map[string]string{"type": "text", "text": "Output looks right."}})
				update(sid, map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]string{"type": "text", "text": "All good."}})
				update(sid, map[string]any{"sessionUpdate": "usage_update", "used": 1234, "size": 1048576})
				send(map[string]any{"jsonrpc": "2.0", "id": id, "result": map[string]any{"stopReason": "end_turn", "usage": map[string]int{
					"inputTokens": 1000, "outputTokens": 200, "cachedReadTokens": 34, "cachedWriteTokens": 0, "thoughtTokens": 150, "totalTokens": 1234,
				}}})
			}()
		default:
			if len(m.ID) > 0 {
				send(map[string]any{"jsonrpc": "2.0", "id": m.ID, "error": map[string]any{"code": -32601, "message": "not found"}})
			}
		}
	}
}

type recordingSink struct {
	mu        sync.Mutex
	bound     []string
	started   []string
	updates   []agent.Update
	approvals chan agent.ApprovalRequest
	resolved  []string
}

func newRecordingSink() *recordingSink {
	return &recordingSink{approvals: make(chan agent.ApprovalRequest, 4)}
}

func (s *recordingSink) Bound(id, model string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.bound = append(s.bound, id+"|"+model)
	return nil
}
func (s *recordingSink) Started(id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.started = append(s.started, id)
	return nil
}
func (s *recordingSink) Update(u agent.Update) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.updates = append(s.updates, u)
	return nil
}
func (s *recordingSink) Approval(a agent.ApprovalRequest) error {
	s.approvals <- a
	return nil
}
func (s *recordingSink) ApprovalResolved(id, state string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.resolved = append(s.resolved, id+"|"+state)
	return nil
}

// entries folds the update stream the way the store does: appends concatenate text, the
// last status wins.
func (s *recordingSink) entries() (order []string, byID map[string]agent.Update) {
	s.mu.Lock()
	defer s.mu.Unlock()
	byID = map[string]agent.Update{}
	for _, u := range s.updates {
		prev, seen := byID[u.ID]
		if !seen {
			order = append(order, u.ID)
		}
		if u.Append && seen {
			prev.Text += u.Text
			if u.Status != "" {
				prev.Status = u.Status
			}
			byID[u.ID] = prev
			continue
		}
		if seen && u.Text == "" {
			u.Text = prev.Text
		}
		byID[u.ID] = u
	}
	return order, byID
}

func fakeACPSpec(t *testing.T, scenario string, thread domain.Thread) (agent.Spec, string) {
	t.Helper()
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	logPath := t.TempDir() + string(os.PathSeparator) + "acp.log"
	if thread.Worktree == "" {
		thread.Worktree = t.TempDir()
	}
	return agent.Spec{
		Thread: thread,
		Run:    domain.Run{Input: "check the workspace"},
		Config: domain.RuntimeConfig{
			Executable: exe,
			Env: []domain.EnvVar{
				{Key: "AKIVLI_FAKE_ACP", Value: "1"},
				{Key: "AKIVLI_FAKE_ACP_SCENARIO", Value: scenario},
				{Key: "AKIVLI_FAKE_ACP_LOG", Value: logPath},
			},
		},
	}, logPath
}

func readLog(t *testing.T, path string) string {
	t.Helper()
	b, _ := os.ReadFile(path)
	return string(b)
}

func TestACPAdapterStreamsReasoningToolsAndUsage(t *testing.T) {
	a := NewACPAdapter("")
	defer a.Close()
	spec, logPath := fakeACPSpec(t, "", domain.Thread{ID: "thread-1", Model: "claude-sonnet-5-5", Effort: domain.EffortMedium, PermissionMode: domain.ModeAuto})
	sink := newRecordingSink()
	out := a.Execute(t.Context(), spec, sink, make(chan agent.Control))
	if out.State != domain.Completed {
		t.Fatalf("outcome = %+v", out)
	}
	order, byID := sink.entries()
	want := []string{"think-1", "msg-2", "call_1", "agy-plan", "think-3", "msg-4"}
	got := []string{}
	for _, id := range order {
		if !strings.HasPrefix(id, "acp-") && id != "usage" {
			got = append(got, id)
		}
	}
	if strings.Join(got, ",") != strings.Join(want, ",") {
		t.Fatalf("entry order = %v, want %v", got, want)
	}
	if r := byID["think-1"]; r.Kind != "reasoning" || r.Text != "Checking the workspace." || r.Status != "completed" {
		t.Fatalf("reasoning entry = %+v", r)
	}
	if r := byID["think-3"]; r.Kind != "reasoning" || r.Text != "Output looks right." {
		t.Fatalf("second reasoning entry = %+v", r)
	}
	if m := byID["msg-4"]; m.Kind != "assistant" || m.Text != "All good." || m.Status != "completed" {
		t.Fatalf("final message = %+v", m)
	}
	tool := byID["call_1"]
	if tool.Kind != "tool" || tool.Title != "run_command" || tool.Status != "completed" ||
		tool.Text != `{"CommandLine":"echo hi"}`+"\nhi\n" || tool.ExitCode == nil || *tool.ExitCode != 0 {
		t.Fatalf("tool entry = %+v", tool)
	}
	if !strings.Contains(byID["agy-plan"].Text, `"step":"Report"`) {
		t.Fatalf("plan entry = %+v", byID["agy-plan"])
	}
	var usage domain.UsageMetrics
	if err := json.Unmarshal([]byte(byID["usage"].Text), &usage); err != nil {
		t.Fatalf("usage json: %v (%s)", err, byID["usage"].Text)
	}
	if usage.InputTokens != 1000 || usage.OutputTokens != 200 || usage.CacheReadTokens != 34 || usage.ContextTokens != 1234 || usage.ContextWindow != 1048576 {
		t.Fatalf("usage = %+v", usage)
	}
	if len(sink.bound) == 0 || sink.bound[0] != "sess-1|claude-sonnet-5-5" {
		t.Fatalf("bound = %v", sink.bound)
	}
	log := readLog(t, logPath)
	for _, wantCall := range []string{
		`session/set_config_option {"configId":"model","sessionId":"sess-1","value":"claude-sonnet-5-5"}`,
		`session/set_config_option {"configId":"thought_level","sessionId":"sess-1","value":"medium"}`,
		`session/set_config_option {"configId":"mode","sessionId":"sess-1","value":"auto"}`,
	} {
		if !strings.Contains(log, wantCall) {
			t.Fatalf("missing %q in server log:\n%s", wantCall, log)
		}
	}

	// A follow-up turn reuses the warm process and the bound session: no new handshake.
	spec.Thread.ProviderID = "sess-1"
	out = a.Execute(t.Context(), spec, newRecordingSink(), make(chan agent.Control))
	if out.State != domain.Completed {
		t.Fatalf("second outcome = %+v", out)
	}
	log = readLog(t, logPath)
	if n := strings.Count(log, "initialize "); n != 1 {
		t.Fatalf("expected one initialize across warm turns, got %d:\n%s", n, log)
	}
	if strings.Count(log, "session/prompt ") != 2 {
		t.Fatalf("expected two prompts:\n%s", log)
	}
}

func TestACPAdapterResumesSessionInNewProcess(t *testing.T) {
	a := NewACPAdapter("")
	defer a.Close()
	spec, logPath := fakeACPSpec(t, "", domain.Thread{ID: "thread-2", ProviderID: "sess-1"})
	out := a.Execute(t.Context(), spec, newRecordingSink(), make(chan agent.Control))
	if out.State != domain.Completed {
		t.Fatalf("outcome = %+v", out)
	}
	if log := readLog(t, logPath); !strings.Contains(log, `session/resume {"cwd":`) || strings.Contains(log, "session/new") {
		t.Fatalf("expected session/resume only:\n%s", log)
	}

	spec.Thread.ID, spec.Thread.ProviderID = "thread-3", "missing-session"
	out = a.Execute(t.Context(), spec, newRecordingSink(), make(chan agent.Control))
	if out.State != domain.Failed || !out.SessionNotFound || !strings.Contains(out.Detail, "missing-session") {
		t.Fatalf("unknown session outcome = %+v", out)
	}

	spec.Thread.ID, spec.Thread.ProviderID = "thread-3b", "transient-error"
	out = a.Execute(t.Context(), spec, newRecordingSink(), make(chan agent.Control))
	if out.State != domain.Failed || out.SessionNotFound {
		t.Fatalf("transient error must not set SessionNotFound, got %+v", out)
	}
}

func TestACPAdapterRoutesPermissionRequestsToApprovals(t *testing.T) {
	a := NewACPAdapter("")
	defer a.Close()
	spec, logPath := fakeACPSpec(t, "permission", domain.Thread{ID: "thread-4"})
	sink := newRecordingSink()
	controls := make(chan agent.Control, 2)
	done := make(chan agent.Outcome, 1)
	go func() { done <- a.Execute(t.Context(), spec, sink, controls) }()
	var appr agent.ApprovalRequest
	select {
	case appr = <-sink.approvals:
	case <-time.After(20 * time.Second):
		t.Fatal("no approval request")
	}
	if appr.ItemID != "call_1" || appr.Method != "item/commandExecution/requestApproval" || !strings.Contains(appr.Summary, "echo hi") {
		t.Fatalf("approval = %+v", appr)
	}
	controls <- agent.Control{Kind: "approval", ID: appr.ID, Decision: "accept"}
	out := <-done
	if out.State != domain.Completed {
		t.Fatalf("outcome = %+v", out)
	}
	if log := readLog(t, logPath); !strings.Contains(log, `permission-response {"outcome":{"optionId":"allow","outcome":"selected"}}`) {
		t.Fatalf("permission response not sent:\n%s", log)
	}
	if len(sink.resolved) != 1 || !strings.HasSuffix(sink.resolved[0], "|resolved") {
		t.Fatalf("resolved = %v", sink.resolved)
	}
}

func TestACPAdapterCancelSendsSessionCancel(t *testing.T) {
	a := NewACPAdapter("")
	defer a.Close()
	spec, logPath := fakeACPSpec(t, "cancel", domain.Thread{ID: "thread-5"})
	sink := newRecordingSink()
	controls := make(chan agent.Control, 1)
	done := make(chan agent.Outcome, 1)
	go func() { done <- a.Execute(t.Context(), spec, sink, controls) }()
	deadline := time.Now().Add(20 * time.Second)
	for {
		_, byID := sink.entries()
		if _, ok := byID["call_1"]; ok {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("tool call never arrived")
		}
		time.Sleep(20 * time.Millisecond)
	}
	controls <- agent.Control{Kind: "cancel"}
	out := <-done
	if out.State != domain.Interrupted || out.Detail != "AGY confirmed interruption." {
		t.Fatalf("outcome = %+v", out)
	}
	if log := readLog(t, logPath); !strings.Contains(log, "session/cancel ") {
		t.Fatalf("session/cancel not sent:\n%s", log)
	}
}

func TestACPPreviewAndConfigMapping(t *testing.T) {
	a := NewACPAdapter("agy")
	p := a.Preview(domain.Thread{Model: "gemini-4-neon", Effort: domain.EffortHigh, PermissionMode: domain.ModeFullAccess}, domain.RuntimeConfig{ExtraArgs: "--sandbox"})
	if strings.Join(p.Args, " ") != "acp --dangerously-skip-permissions --sandbox" {
		t.Fatalf("args = %v", p.Args)
	}
	if p.RPCParams["protocol"] != "acp" || p.RPCParams["model"] != "gemini-4-neon" || p.RPCParams["thought_level"] != "high" {
		t.Fatalf("rpc params = %v", p.RPCParams)
	}
	if d := desiredACPConfig(domain.Thread{Model: "gemini-pro-orchestrator-neon", Effort: domain.EffortHigh}, domain.RuntimeConfig{}); d.Effort != "" || !d.Orchestrator {
		t.Fatalf("orchestrator models must not get a thinking level: %+v", d)
	}
	if base, eff, ok := splitAGYVariantID("gemini-4-neon-xhigh"); !ok || base != "gemini-4-neon" || eff != domain.EffortXHigh {
		t.Fatalf("split = %q %q %v", base, eff, ok)
	}
	if lvl := pickThoughtLevel(domain.EffortMax, map[string]bool{"low": true, "high": true}); lvl != "high" {
		t.Fatalf("max effort should fall back to the highest offered level, got %q", lvl)
	}
	if d := simpleUnifiedDiff("a.go", "x\ny\nz\n", "x\nY\nz\n"); d != "--- a/a.go\n+++ b/a.go\n@@ -2,1 +2,1 @@\n-y\n+Y" {
		t.Fatalf("diff = %q", d)
	}
}

func TestACPToolUpdateContentArrayDiffAndExitCode(t *testing.T) {
	sink := newRecordingSink()
	turn := newACPTurn(&acpConn{sessionID: "s1"}, agent.Spec{}, sink)

	// 1. tool_call_update carries `"content": [...]` (array), unlike agent_*_chunk's object.
	turn.update(json.RawMessage(`{"sessionUpdate":"tool_call","toolCallId":"c1","name":"run_command","kind":"execute","status":"in_progress","rawInput":{"CommandLine":"go test ./..."}}`))
	turn.update(json.RawMessage(`{"sessionUpdate":"tool_call_update","toolCallId":"c1","status":"completed","rawOutput":{"output":"FAIL pkg\n","exit_code":1},"content":[{"type":"content","content":{"type":"text","text":"FAIL pkg\n"}}]}`))

	// 2. edit_file with both rawOutput and a diff block preserves the unified diff.
	turn.update(json.RawMessage(`{"sessionUpdate":"tool_call","toolCallId":"c2","name":"edit_file","kind":"edit","status":"in_progress","rawInput":{"Path":"a.go"}}`))
	turn.update(json.RawMessage(`{"sessionUpdate":"tool_call_update","toolCallId":"c2","status":"completed","rawOutput":{"ok":true},"content":[{"type":"diff","path":"a.go","oldText":"x\ny\n","newText":"x\nY\n"}]}`))

	_, byID := sink.entries()
	c1 := byID["c1"]
	if c1.Status != "failed" || c1.ExitCode == nil || *c1.ExitCode != 1 || !strings.Contains(c1.Text, "FAIL pkg") {
		t.Fatalf("c1 = %+v", c1)
	}
	c2 := byID["c2"]
	if c2.Status != "completed" || !strings.Contains(c2.Text, "@@ -2,1 +2,1 @@") || !strings.Contains(c2.Text, "+Y") {
		t.Fatalf("c2 = %+v", c2)
	}
}

func TestACPAskQuestionRoundTrip(t *testing.T) {
	a := NewACPAdapter("")
	defer a.Close()

	spec, logPath := fakeACPSpec(t, "question", domain.Thread{ID: "thr-ask"})
	sink := newRecordingSink()
	controls := make(chan agent.Control, 4)

	done := make(chan agent.Outcome, 1)
	go func() {
		done <- a.Execute(context.Background(), spec, sink, controls)
	}()

	var req agent.ApprovalRequest
	select {
	case req = <-sink.approvals:
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for ACP question approval")
	}
	if req.Method != "item/tool/requestUserInput" {
		t.Fatalf("expected item/tool/requestUserInput, got %q", req.Method)
	}
	if !strings.Contains(req.Summary, `"multiSelect":true`) || !strings.Contains(req.Summary, `"label":"Sync"`) {
		t.Fatalf("unexpected question summary: %s", req.Summary)
	}

	controls <- agent.Control{Kind: "approval", ID: req.ID, Decision: `answer:{"q1":["Sync","Ask"]}`}

	select {
	case out := <-done:
		if out.State != domain.Completed {
			t.Fatalf("expected completed outcome, got %+v", out)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for ACP turn completion")
	}

	log := readLog(t, logPath)
	if !strings.Contains(log, "question-response") || !strings.Contains(log, `"Sync"`) || !strings.Contains(log, `"Ask"`) {
		t.Fatalf("expected ACP server to receive structured answers, log:\n%s", log)
	}
}

func TestACPAdapterHandlesLargeSessionUpdateOver8MiB(t *testing.T) {
	a := NewACPAdapter("")
	defer a.Close()

	spec, _ := fakeACPSpec(t, "large", domain.Thread{ID: "thr-large"})
	sink := newRecordingSink()
	out := a.Execute(t.Context(), spec, sink, make(chan agent.Control))
	if out.State != domain.Completed {
		t.Fatalf("expected completed outcome for >10 MiB frame, got %+v", out)
	}
	_, byID := sink.entries()
	tool := byID["call_1"]
	if tool.Status != "completed" || len(tool.Text) < 5<<20 {
		t.Fatalf("large tool update truncated or failed: status=%q len=%d", tool.Status, len(tool.Text))
	}
	if msg := byID["msg-3"]; msg.Kind != "assistant" || msg.Text != "Large frame handled." {
		t.Fatalf("follow-up assistant message = %+v", msg)
	}
}

func TestACPDetectsTerminalNetworkWarningChunkAsRetryableFailure(t *testing.T) {
	a := NewACPAdapter("")
	defer a.Close()

	spec, _ := fakeACPSpec(t, "network-warning", domain.Thread{ID: "thr-net-warn"})
	sink := newRecordingSink()
	out := a.Execute(t.Context(), spec, sink, make(chan agent.Control))
	if out.State != domain.Failed || !out.Retryable {
		t.Fatalf("expected Failed+Retryable outcome for ACP network warning banner, got %+v", out)
	}
	if out.Detail != "There was a network issue connecting to the server, please try again." {
		t.Fatalf("unexpected outcome detail: %q", out.Detail)
	}
	order, byID := sink.entries()
	for _, id := range order {
		if e := byID[id]; e.Kind == "assistant" && strings.Contains(e.Text, "network issue") {
			t.Fatalf("terminal ACP network warning must not leak as a normal assistant bubble: %+v", e)
		}
	}
}

func TestACPAllowsNormalWarningMarkdownWithoutFalsePositive(t *testing.T) {
	for _, tc := range []struct {
		name     string
		scenario string
		wantText string
	}{
		{name: "single-line", scenario: "normal-warning", wantText: "注意：不要删除该配置文件"},
		{name: "multi-line-mentions-rate-limit-on-line-2", scenario: "normal-multiline-warning", wantText: "当触发 rate limit 时请稍等"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			a := NewACPAdapter("")
			defer a.Close()

			spec, _ := fakeACPSpec(t, tc.scenario, domain.Thread{ID: "thr-norm-warn-" + tc.name})
			sink := newRecordingSink()
			out := a.Execute(t.Context(), spec, sink, make(chan agent.Control))
			if out.State != domain.Completed {
				t.Fatalf("expected normal markdown warning to complete cleanly, got %+v", out)
			}
			order, byID := sink.entries()
			found := false
			for _, id := range order {
				if e := byID[id]; e.Kind == "assistant" && strings.Contains(e.Text, tc.wantText) {
					found = true
				}
			}
			if !found {
				t.Fatalf("expected normal markdown warning text preserved in assistant output, got %+v", byID)
			}
		})
	}
}

func TestACPDetectsVerificationRequiredAsNonRetryableFailureAndEvictsConn(t *testing.T) {
	t.Run("bare-banner-enriches-and-evicts", func(t *testing.T) {
		a := NewACPAdapter("")
		defer a.Close()

		spec, logPath := fakeACPSpec(t, "verification-required", domain.Thread{
			ID:         "thr-verif-1",
			ProviderID: "sess-1",
			Model:      "gemini-4-neon",
		})
		sink := newRecordingSink()
		out := a.Execute(t.Context(), spec, sink, make(chan agent.Control))
		if out.State != domain.Failed || out.Retryable {
			t.Fatalf("expected Failed+NonRetryable outcome for Verification Required, got %+v", out)
		}
		if !out.SilentRetry || !agent.ShouldSilentRetry(out) || agent.ShouldAutoRetry(out) {
			t.Fatalf("expected bare Verification Required to qualify for SilentRetry only, got %+v", out)
		}
		if out.Detail != agyVerificationRequiredMsg {
			t.Fatalf("detail = %q, want %q", out.Detail, agyVerificationRequiredMsg)
		}
		if !agent.IsAuthOrVerificationError(out.Detail) {
			t.Fatalf("expected enriched detail to classify as auth/verification error: %q", out.Detail)
		}
		order, byID := sink.entries()
		for _, id := range order {
			if e := byID[id]; e.Kind == "assistant" && strings.Contains(e.Text, "Verification Required") {
				t.Fatalf("Verification Required banner must not leak as a completed assistant bubble: %+v", e)
			}
		}

		// Follow-up turn must start a fresh ACP process (evicted on auth/verification error).
		_ = a.Execute(t.Context(), spec, newRecordingSink(), make(chan agent.Control))
		log := readLog(t, logPath)
		if n := strings.Count(log, "initialize "); n != 2 {
			t.Fatalf("expected ACP connection evicted on Verification Required (2 initialize handshakes), got %d:\n%s", n, log)
		}
	})

	t.Run("trailing-whitespace-chunk-does-not-leak-warning", func(t *testing.T) {
		a := NewACPAdapter("")
		defer a.Close()

		spec, _ := fakeACPSpec(t, "verification-required-trailing-ws", domain.Thread{ID: "thr-verif-ws"})
		sink := newRecordingSink()
		out := a.Execute(t.Context(), spec, sink, make(chan agent.Control))
		if out.State != domain.Failed || out.Retryable || !out.SilentRetry {
			t.Fatalf("expected Failed+NonRetryable+SilentRetry with trailing whitespace chunk, got %+v", out)
		}
		if out.Detail != agyVerificationRequiredMsg {
			t.Fatalf("detail = %q, want %q", out.Detail, agyVerificationRequiredMsg)
		}
	})

	t.Run("multiline-banner-preserves-verification-url", func(t *testing.T) {
		a := NewACPAdapter("")
		defer a.Close()

		spec, _ := fakeACPSpec(t, "verification-required-url", domain.Thread{ID: "thr-verif-url"})
		sink := newRecordingSink()
		out := a.Execute(t.Context(), spec, sink, make(chan agent.Control))
		if out.State != domain.Failed || out.Retryable || out.SilentRetry {
			t.Fatalf("expected Failed+NonRetryable+NoSilentRetry for multiline verification banner with URL, got %+v", out)
		}
		if !strings.Contains(out.Detail, "https://accounts.google.com/verify") {
			t.Fatalf("expected verification URL preserved in detail, got %q", out.Detail)
		}
		order, byID := sink.entries()
		for _, id := range order {
			if e := byID[id]; e.Kind == "assistant" && strings.Contains(e.Text, "Verification Required") {
				t.Fatalf("multiline verification banner must not leak into assistant bubble: %+v", e)
			}
		}
	})
}

func TestACPDetectsExecutorModelNotFoundWarningAndEvictsConn(t *testing.T) {
	a := NewACPAdapter("")
	defer a.Close()

	spec, logPath := fakeACPSpec(t, "executor-model-error", domain.Thread{
		ID:         "thr-exec-err",
		ProviderID: "sess-1",
		Model:      "gemini-4-neon",
	})
	sink := newRecordingSink()
	out := a.Execute(t.Context(), spec, sink, make(chan agent.Control))
	if out.State != domain.Failed || !out.Retryable {
		t.Fatalf("expected Failed+Retryable outcome for AGY executor model error, got %+v", out)
	}
	if !strings.Contains(out.Detail, "failed to construct executor: unknown model key MODEL_PLACEHOLDER_M535") {
		t.Fatalf("unexpected outcome detail: %q", out.Detail)
	}
	order, byID := sink.entries()
	for _, id := range order {
		if e := byID[id]; e.Kind == "assistant" && strings.Contains(e.Text, "MODEL_PLACEHOLDER_M535") {
			t.Fatalf("terminal AGY executor warning must not leak as a normal assistant bubble: %+v", e)
		}
	}

	// Follow-up turn must spawn a fresh ACP process instead of reusing the degraded pooled one.
	out2 := a.Execute(t.Context(), spec, newRecordingSink(), make(chan agent.Control))
	if out2.State != domain.Failed || !out2.Retryable {
		t.Fatalf("second outcome = %+v", out2)
	}
	log := readLog(t, logPath)
	if n := strings.Count(log, "initialize "); n != 2 {
		t.Fatalf("expected degraded ACP connection to be evicted (2 initialize handshakes), got %d:\n%s", n, log)
	}
}

func TestACPFailsFastWhenModelCatalogUnavailable(t *testing.T) {
	for _, tc := range []struct {
		name   string
		thread domain.Thread
	}{
		{
			name:   "explicit-model-on-resume",
			thread: domain.Thread{ID: "thr-empty-cat-1", ProviderID: "sess-1", Model: "gemini-4-neon", Effort: domain.EffortXHigh},
		},
		{
			name:   "default-model-on-new-session",
			thread: domain.Thread{ID: "thr-empty-cat-2", Model: ""},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			a := NewACPAdapter("")
			defer a.Close()

			spec, logPath := fakeACPSpec(t, "empty-model-catalog", tc.thread)
			sink := newRecordingSink()
			out := a.Execute(t.Context(), spec, sink, make(chan agent.Control))
			if out.State != domain.Failed || !out.Retryable {
				t.Fatalf("expected Failed+Retryable when model catalog unavailable, got %+v", out)
			}
			if out.Detail != agyModelCatalogUnavailableMsg {
				t.Fatalf("detail = %q, want %q", out.Detail, agyModelCatalogUnavailableMsg)
			}
			log := readLog(t, logPath)
			if strings.Contains(log, "session/prompt") {
				t.Fatalf("must fail fast before session/prompt when model catalog is empty:\n%s", log)
			}
			order, byID := sink.entries()
			for _, id := range order {
				if id == "acp-model" {
					t.Fatalf("must not emit misleading acp-model rejection warning when catalog is empty: %+v", byID[id])
				}
			}
			if len(sink.bound) != 0 {
				t.Fatalf("must not bind degraded session before prompt, bound=%v", sink.bound)
			}

			// Verify degraded process was evicted from the pool (a second call initializes fresh).
			_ = a.Execute(t.Context(), spec, newRecordingSink(), make(chan agent.Control))
			log = readLog(t, logPath)
			if n := strings.Count(log, "initialize "); n != 2 {
				t.Fatalf("expected evicted process to spawn fresh initialize (2), got %d:\n%s", n, log)
			}
		})
	}
}

func TestACPRecoversWhenSetModelPopulatesEmptyCatalog(t *testing.T) {
	a := NewACPAdapter("")
	defer a.Close()

	spec, logPath := fakeACPSpec(t, "empty-catalog-recovers-on-set-model", domain.Thread{
		ID:     "thr-recover-cat",
		Model:  "gemini-4-neon",
		Effort: domain.EffortXHigh,
	})
	sink := newRecordingSink()
	out := a.Execute(t.Context(), spec, sink, make(chan agent.Control))
	if out.State != domain.Completed {
		t.Fatalf("expected turn to recover when session/set_config_option loads model catalog, got %+v", out)
	}
	log := readLog(t, logPath)
	if !strings.Contains(log, `session/set_config_option {"configId":"model","sessionId":"sess-1","value":"gemini-4-neon"}`) {
		t.Fatalf("expected model set_config_option call:\n%s", log)
	}
	if !strings.Contains(log, "session/prompt ") {
		t.Fatalf("expected prompt to execute after catalog recovery:\n%s", log)
	}
}

func TestAGYExecutorErrorsClassifiedAsTransientRetryable(t *testing.T) {
	for _, msg := range []string{
		"failed to construct executor: unknown model key MODEL_PLACEHOLDER_M535: model not found",
		"failed to construct executor: plan model not specified; you must specify a valid model",
		"failed to get load code assist response: EOF",
		agyModelCatalogUnavailableMsg,
	} {
		if !agent.IsTransientRetryableError(msg) {
			t.Fatalf("expected %q to be classified as transient retryable", msg)
		}
	}
	for _, nonRetryable := range []string{
		"AGY ACP error -32000: Authentication required",
		"Verification Required",
		"Verify your account to continue. Please try again.",
		"PERMISSION_DENIED (code 403): Verify your account to continue.",
		"VALIDATION_REQUIRED",
		agyVerificationRequiredMsg,
	} {
		if agent.IsTransientRetryableError(nonRetryable) {
			t.Fatalf("%q must never be classified as transient retryable", nonRetryable)
		}
	}
}

func TestACPAdapterMidTurnSteerWithoutInterruptingToolCall(t *testing.T) {
	a := NewACPAdapter("")
	defer a.Close()

	spec, logPath := fakeACPSpec(t, "steer", domain.Thread{ID: "thr-steer-1", Runtime: "agy"})
	sink := newRecordingSink()
	controls := make(chan agent.Control, 4)
	done := make(chan agent.Outcome, 1)
	go func() { done <- a.Execute(t.Context(), spec, sink, controls) }()

	deadline := time.Now().Add(10 * time.Second)
	for {
		_, byID := sink.entries()
		if _, ok := byID["call_1"]; ok {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("tool call never arrived")
		}
		time.Sleep(15 * time.Millisecond)
	}

	controls <- agent.Control{Kind: "steer", ID: "steer-1", Text: "also check background reconnect"}

	select {
	case out := <-done:
		if out.State != domain.Completed {
			t.Fatalf("expected steered turn to complete without interruption, got %+v", out)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("timed out waiting for steered turn completion")
	}

	if len(sink.started) == 0 || sink.started[0] != "sess-1" {
		t.Fatalf("expected Started to record non-empty session ID, got %v", sink.started)
	}
	_, byID := sink.entries()
	if st := byID["steer-1"]; st.Kind != "steer" || st.Status != "acknowledged" {
		t.Fatalf("steer update = %+v, want acknowledged", st)
	}
	if tool := byID["call_1"]; tool.Status != "completed" {
		t.Fatalf("in-flight tool call must complete without interruption, got %+v", tool)
	}
	foundReply := false
	for _, e := range byID {
		if e.Kind == "assistant" && strings.Contains(e.Text, "Steered: also check background reconnect") {
			foundReply = true
		}
	}
	if !foundReply {
		t.Fatalf("missing steered assistant reply in entries: %+v", byID)
	}
	log := readLog(t, logPath)
	if strings.Contains(log, "session/cancel") {
		t.Fatalf("mid-turn steer must not send session/cancel:\n%s", log)
	}
	if strings.Count(log, "session/prompt ") != 2 {
		t.Fatalf("expected 2 session/prompt RPCs (initial + steer):\n%s", log)
	}
}

func TestACPAdapterDoubleSteerAndRejectedSteerAndCancelAfterSteer(t *testing.T) {
	t.Run("double-steer", func(t *testing.T) {
		a := NewACPAdapter("")
		defer a.Close()
		spec, _ := fakeACPSpec(t, "steer-double", domain.Thread{ID: "thr-steer-dbl", Runtime: "agy"})
		sink := newRecordingSink()
		controls := make(chan agent.Control, 4)
		done := make(chan agent.Outcome, 1)
		go func() { done <- a.Execute(t.Context(), spec, sink, controls) }()

		deadline := time.Now().Add(10 * time.Second)
		for {
			_, byID := sink.entries()
			if _, ok := byID["call_1"]; ok {
				break
			}
			if time.Now().After(deadline) {
				t.Fatal("tool call never arrived")
			}
			time.Sleep(15 * time.Millisecond)
		}
		controls <- agent.Control{Kind: "steer", ID: "s1", Text: "first guidance"}
		controls <- agent.Control{Kind: "steer", ID: "s2", Text: "second guidance"}

		out := <-done
		if out.State != domain.Completed {
			t.Fatalf("outcome = %+v", out)
		}
		_, byID := sink.entries()
		if byID["s1"].Status != "acknowledged" || byID["s2"].Status != "acknowledged" {
			t.Fatalf("expected both steers acknowledged, got s1=%+v s2=%+v", byID["s1"], byID["s2"])
		}
	})

	t.Run("rejected-steer-keeps-active-turn-alive", func(t *testing.T) {
		a := NewACPAdapter("")
		defer a.Close()
		spec, _ := fakeACPSpec(t, "steer-reject", domain.Thread{ID: "thr-steer-rej", Runtime: "agy"})
		sink := newRecordingSink()
		controls := make(chan agent.Control, 4)
		done := make(chan agent.Outcome, 1)
		go func() { done <- a.Execute(t.Context(), spec, sink, controls) }()

		deadline := time.Now().Add(10 * time.Second)
		for {
			_, byID := sink.entries()
			if _, ok := byID["call_1"]; ok {
				break
			}
			if time.Now().After(deadline) {
				t.Fatal("tool call never arrived")
			}
			time.Sleep(15 * time.Millisecond)
		}
		controls <- agent.Control{Kind: "steer", ID: "s-rej", Text: "rejected"}

		out := <-done
		if out.State != domain.Completed {
			t.Fatalf("rejected steer must not fail the active turn, got %+v", out)
		}
		_, byID := sink.entries()
		if byID["s-rej"].Status != "declined" {
			t.Fatalf("expected rejected steer to be marked declined, got %+v", byID["s-rej"])
		}
	})

	t.Run("cancel-after-steer", func(t *testing.T) {
		a := NewACPAdapter("")
		defer a.Close()
		spec, logPath := fakeACPSpec(t, "steer-cancel", domain.Thread{ID: "thr-steer-cancel", Runtime: "agy"})
		sink := newRecordingSink()
		controls := make(chan agent.Control, 4)
		done := make(chan agent.Outcome, 1)
		go func() { done <- a.Execute(t.Context(), spec, sink, controls) }()

		deadline := time.Now().Add(10 * time.Second)
		for {
			_, byID := sink.entries()
			if _, ok := byID["call_1"]; ok {
				break
			}
			if time.Now().After(deadline) {
				t.Fatal("tool call never arrived")
			}
			time.Sleep(15 * time.Millisecond)
		}
		controls <- agent.Control{Kind: "steer", ID: "s-can", Text: "keep going"}
		for {
			_, byID := sink.entries()
			if byID["s-can"].Status == "acknowledged" {
				break
			}
			if time.Now().After(deadline) {
				t.Fatal("steer never acknowledged")
			}
			time.Sleep(15 * time.Millisecond)
		}
		controls <- agent.Control{Kind: "cancel"}
		out := <-done
		if out.State != domain.Interrupted {
			t.Fatalf("expected Interrupted after cancel, got %+v", out)
		}
		if !strings.Contains(readLog(t, logPath), "session/cancel ") {
			t.Fatalf("expected session/cancel in log")
		}
	})
}

func TestACPSubagentReadOnlyConfigAndPermissions(t *testing.T) {
	cfg := domain.RuntimeConfig{Mode: domain.ModeFullAccess, ExtraArgs: "--mode auto"}
	th := domain.Thread{ID: "thr-ro-cfg", Role: "subagent-readonly", PermissionMode: domain.ModeFullAccess}

	args, err := acpArgs(th, cfg)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(strings.Join(args, " "), "--dangerously-skip-permissions") {
		t.Fatalf("subagent-readonly acpArgs must omit --dangerously-skip-permissions: %v", args)
	}
	if d := desiredACPConfig(th, cfg); d.Mode != "plan" {
		t.Fatalf("subagent-readonly desiredACPConfig mode = %q, want plan", d.Mode)
	}
	streamArgs, err := (Codec{}).ArgsFor(th, cfg)
	if err != nil {
		t.Fatal(err)
	}
	joined := strings.Join(streamArgs, " ")
	if strings.Contains(joined, "--dangerously-skip-permissions") || !strings.HasSuffix(joined, "--mode plan") {
		t.Fatalf("Codec.ArgsFor subagent-readonly = %v", streamArgs)
	}

	a := NewACPAdapter("")
	defer a.Close()
	spec, logPath := fakeACPSpec(t, "subagent-readonly-perm", domain.Thread{
		ID:             "thr-ro-perm",
		Role:           "subagent-readonly",
		PermissionMode: domain.ModeFullAccess,
	})
	sink := newRecordingSink()
	out := a.Execute(t.Context(), spec, sink, make(chan agent.Control, 2))
	if out.State != domain.Completed {
		t.Fatalf("unexpected outcome: %+v", out)
	}
	if len(sink.approvals) != 0 {
		t.Fatalf("subagent-readonly must not emit host approvals, got %+v", sink.approvals)
	}
	log := readLog(t, logPath)
	if !strings.Contains(log, `ro-perm-1 {"outcome":{"optionId":"allow","outcome":"selected"}}`) {
		t.Fatalf("expected read_file auto-accepted in log:\n%s", log)
	}
	if !strings.Contains(log, `ro-perm-2 {"outcome":{"optionId":"deny","outcome":"selected"}}`) {
		t.Fatalf("expected run_command auto-declined in log:\n%s", log)
	}
	if !strings.Contains(log, `ro-perm-3 {"outcome":{"outcome":"cancelled"}}`) {
		t.Fatalf("expected single-wrapped cancelled outcome when reject option absent:\n%s", log)
	}
}
