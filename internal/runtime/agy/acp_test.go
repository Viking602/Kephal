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

	"vortex/internal/domain"
	agent "vortex/internal/runtime"
)

// The test binary doubles as a fake `agy acp` server when AKIVLI_FAKE_ACP is set.
func TestMain(m *testing.M) {
	if os.Getenv("AKIVLI_FAKE_ACP") == "1" {
		runFakeACPServer()
		os.Exit(0)
	}
	os.Exit(m.Run())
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
	configOptions := func() []map[string]any {
		opts := func(vals ...string) []map[string]string {
			out := make([]map[string]string, 0, len(vals))
			for _, v := range vals {
				out = append(out, map[string]string{"value": v, "name": v})
			}
			return out
		}
		return []map[string]any{
			{"id": "model", "category": "model", "type": "select", "currentValue": state["model"], "options": opts("gemini-4-neon", "claude-sonnet-5-5")},
			{"id": "thought_level", "category": "thought_level", "type": "select", "currentValue": state["thought_level"], "options": opts("low", "medium", "high", "xhigh")},
			{"id": "mode", "category": "mode", "type": "select", "currentValue": state["mode"], "options": opts("default", "accept-edits", "auto", "plan")},
		}
	}
	update := func(sid string, u map[string]any) {
		send(map[string]any{"jsonrpc": "2.0", "method": "session/update", "params": map[string]any{"sessionId": sid, "update": u}})
	}
	responses := make(chan json.RawMessage, 4)
	cancels := make(chan struct{}, 4)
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
			reply(map[string]any{"sessionId": "sess-1", "configOptions": configOptions()})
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
			reply(map[string]any{"sessionId": "sess-1", "configOptions": configOptions()})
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
			state[p.ConfigID] = p.Value
			reply(map[string]any{"configOptions": configOptions()})
		case "session/cancel":
			cancels <- struct{}{}
		case "session/prompt":
			var p struct {
				SessionID string `json:"sessionId"`
			}
			_ = json.Unmarshal(m.Params, &p)
			sid, id := p.SessionID, m.ID
			go func() {
				update(sid, map[string]any{"sessionUpdate": "agent_thought_chunk", "content": map[string]string{"type": "text", "text": "Checking the "}})
				update(sid, map[string]any{"sessionUpdate": "agent_thought_chunk", "content": map[string]string{"type": "text", "text": "workspace."}})
				update(sid, map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]string{"type": "text", "text": "Let me look."}})
				update(sid, map[string]any{"sessionUpdate": "tool_call", "toolCallId": "call_1", "name": "run_command", "kind": "execute", "title": "echo hi", "status": "in_progress", "rawInput": map[string]any{"CommandLine": "echo hi"}})
				switch scenario {
				case "permission":
					send(map[string]any{"jsonrpc": "2.0", "id": "perm-1", "method": "session/request_permission", "params": map[string]any{
						"sessionId": sid,
						"toolCall":  map[string]any{"toolCallId": "call_1", "name": "run_command", "kind": "execute", "title": "echo hi", "status": "pending", "rawInput": map[string]any{"CommandLine": "echo hi"}},
						"options":   []map[string]string{{"optionId": "allow", "name": "Allow", "kind": "allow_once"}, {"optionId": "deny", "name": "Deny", "kind": "reject_once"}},
					}})
					res := <-responses
					logf("permission-response %s", string(res))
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
func (s *recordingSink) Started(string) error { return nil }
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
