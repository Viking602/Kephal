package agy

import (
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

func writeJSONLLine(t *testing.T, path string, rec any) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatalf("mkdir %s: %v", filepath.Dir(path), err)
	}
	b, err := json.Marshal(rec)
	if err != nil {
		t.Fatalf("marshal jsonl: %v", err)
	}
	f, err := os.OpenFile(path, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		t.Fatalf("open %s: %v", path, err)
	}
	defer func() { _ = f.Close() }()
	if _, err := f.Write(append(b, '\n')); err != nil {
		t.Fatalf("write %s: %v", path, err)
	}
}

func pathToFileURI(p string) string {
	slash := filepath.ToSlash(p)
	if !strings.HasPrefix(slash, "/") {
		slash = "/" + slash
	}
	return (&url.URL{Scheme: "file", Path: slash}).String()
}

func TestACPInvokeSubagentTracksBackgroundLifecycleAndChildSteps(t *testing.T) {
	brainRoot := t.TempDir()
	origRootFn := agyTranscriptRootFn
	agyTranscriptRootFn = func() string { return brainRoot }
	t.Cleanup(func() { agyTranscriptRootFn = origRootFn })

	const (
		parentID = "parent-conv-1"
		oldChild = "old-child-0"
		child1ID = "child-conv-1"
		child2ID = "child-conv-2"
	)
	parentLog := filepath.Join(brainRoot, parentID, ".system_generated", "logs", "transcript_full.jsonl")
	child1Log := filepath.Join(brainRoot, child1ID, ".system_generated", "logs", "transcript_full.jsonl")
	child2Log := filepath.Join(brainRoot, child2ID, ".system_generated", "logs", "transcript.jsonl")

	// Seed prior turn records before this turn starts; seedExisting must ignore them.
	writeJSONLLine(t, parentLog, map[string]any{
		"step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE",
		"tool_calls": []map[string]any{{"name": "invoke_subagent", "args": map[string]any{"Role": "Old Auditor", "TypeName": "research", "Prompt": "Old prompt"}}},
	})
	writeJSONLLine(t, parentLog, map[string]any{
		"step_index": 2, "type": "GENERIC", "status": "DONE",
		"content": fmt.Sprintf("Created At: 2026-12-06T17:00:00+08:00\nCreated the following subagent:\n{\"conversationId\":%q,\"logAbsoluteUri\":%q}\n", oldChild, pathToFileURI(filepath.Join(brainRoot, oldChild, ".system_generated", "logs", "transcript.jsonl"))),
	})
	writeJSONLLine(t, parentLog, map[string]any{
		"step_index": 3, "type": "SYSTEM_MESSAGE", "status": "DONE",
		"content": fmt.Sprintf("<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-06T09:01:00Z sender=%s priority=MESSAGE_PRIORITY_HIGH content=Old done\n</SYSTEM_MESSAGE>", oldChild),
	})

	sink := newRecordingSink()
	turn := newACPTurn(&acpConn{sessionID: parentID}, agent.Spec{
		Thread: domain.Thread{ID: "thr-agy-sub", Model: "gemini-4-neon"},
	}, sink)
	turn.model = "gemini-4-neon"
	turn.subagents.seedExisting(parentID)

	// 1. AGY emits 2 parallel invoke_subagent calls and immediately marks BOTH "completed"
	//    on ACP with no rawOutput/content (exact wire behavior of `agy acp`).
	turn.update(json.RawMessage(`{
		"sessionUpdate": "tool_call", "toolCallId": "call_sub_1", "name": "invoke_subagent",
		"kind": "other", "title": "Run invoke_subagent", "status": "in_progress",
		"rawInput": {"Role": "Store Lock Auditor", "TypeName": "research", "Prompt": "Audit store locks"}
	}`))
	turn.update(json.RawMessage(`{
		"sessionUpdate": "tool_call_update", "toolCallId": "call_sub_1", "name": "invoke_subagent",
		"kind": "other", "title": "Run invoke_subagent", "status": "completed",
		"rawInput": {"Role": "Store Lock Auditor", "TypeName": "research", "Prompt": "Audit store locks"}
	}`))
	turn.update(json.RawMessage(`{
		"sessionUpdate": "tool_call", "toolCallId": "call_sub_2", "name": "invoke_subagent",
		"kind": "other", "title": "Run invoke_subagent", "status": "in_progress",
		"rawInput": {"Role": "UI Queue Auditor", "TypeName": "research", "Prompt": "Audit UI writeLoop"}
	}`))
	turn.update(json.RawMessage(`{
		"sessionUpdate": "tool_call_update", "toolCallId": "call_sub_2", "name": "invoke_subagent",
		"kind": "other", "title": "Run invoke_subagent", "status": "completed",
		"rawInput": {"Role": "UI Queue Auditor", "TypeName": "research", "Prompt": "Audit UI writeLoop"}
	}`))

	_, byID := sink.entries()
	for _, cid := range []string{"call_sub_1", "call_sub_2"} {
		if byID[cid].Status != "inProgress" {
			t.Fatalf("%s should stay inProgress after spawn completion, got %+v", cid, byID[cid])
		}
		if !strings.Contains(byID[cid].Text, `"background":true`) {
			t.Fatalf("%s missing background flag: %s", cid, byID[cid].Text)
		}
	}

	// 2. Parent emits waiting text followed by usage_update (end of planner step before reactive wait).
	turn.update(json.RawMessage(`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"正在等待各子模块审计结果汇总。"}}`))
	turn.update(json.RawMessage(`{"sessionUpdate":"usage_update","used":12000,"size":1048576}`))

	_, byID = sink.entries()
	if byID["msg-1"].Status != "completed" {
		t.Fatalf("waiting assistant entry msg-1 must close to completed on usage_update, got %+v", byID["msg-1"])
	}

	// 3. Parent transcript records both spawns, and child transcripts record live steps
	//    (child1 uses transcript_full.jsonl; child2 uses compact double-encoded transcript.jsonl).
	// Regular read_file output containing `"conversationId"` must NOT be mistaken for a spawn.
	writeJSONLLine(t, parentLog, map[string]any{
		"step_index": 9, "type": "GENERIC", "status": "DONE",
		"content": "Created At: 2026-12-06T17:24:59+08:00\nShowing lines 1-5 of 5\n1: {\"conversationId\":\"not-a-subagent\"}\n",
	})
	writeJSONLLine(t, parentLog, map[string]any{
		"step_index": 10, "type": "PLANNER_RESPONSE", "status": "DONE",
		"tool_calls": []map[string]any{
			{"name": "invoke_subagent", "args": map[string]any{"Role": "Store Lock Auditor", "TypeName": "research", "Prompt": "Audit store locks"}},
			{"name": "invoke_subagent", "args": map[string]any{"Role": "UI Queue Auditor", "TypeName": "research", "Prompt": "Audit UI writeLoop"}},
		},
	})
	writeJSONLLine(t, parentLog, map[string]any{
		"step_index": 11, "type": "GENERIC", "status": "DONE",
		"content": fmt.Sprintf("Created At: 2026-12-06T17:25:00+08:00\nCompleted At: 2026-12-06T17:25:01+08:00\nCreated the following subagent:\n{\n  \"conversationId\": %q,\n  \"logAbsoluteUri\": %q\n}\n", child1ID, pathToFileURI(filepath.Join(brainRoot, child1ID, ".system_generated", "logs", "transcript.jsonl"))),
	})
	writeJSONLLine(t, parentLog, map[string]any{
		"step_index": 12, "type": "GENERIC", "status": "DONE",
		"content": fmt.Sprintf("Created At: 2026-12-06T17:25:00+08:00\nCompleted At: 2026-12-06T17:25:01+08:00\nCreated the following subagent:\n{\n  \"conversationId\": %q,\n  \"logAbsoluteUri\": %q\n}\n", child2ID, pathToFileURI(child2Log)),
	})

	writeJSONLLine(t, child1Log, map[string]any{
		"step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE",
		"tool_calls": []map[string]any{
			{"name": "read_file", "args": map[string]any{"Path": `D:\code\Akivili\internal\store\runs.go`}},
			{"name": "run_command", "args": map[string]any{"CommandLine": "go test ./internal/store", "toolSummary": "Run store tests"}},
		},
	})
	writeJSONLLine(t, child1Log, map[string]any{"step_index": 2, "type": "GENERIC", "status": "DONE", "content": "ok"})
	writeJSONLLine(t, child2Log, map[string]any{
		"step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE",
		"tool_calls": []map[string]any{
			{"name": "read_file", "args": map[string]any{"Path": `"D:\\code\\Akivili\\internal\\ui\\ui.go"`}},
		},
	})

	turn.syncBackgroundSubagents()
	_, byID = sink.entries()

	var doc1, doc2 map[string]any
	if err := json.Unmarshal([]byte(byID["call_sub_1"].Text), &doc1); err != nil {
		t.Fatalf("call_sub_1 invalid JSON: %v\n%s", err, byID["call_sub_1"].Text)
	}
	if err := json.Unmarshal([]byte(byID["call_sub_2"].Text), &doc2); err != nil {
		t.Fatalf("call_sub_2 invalid JSON: %v\n%s", err, byID["call_sub_2"].Text)
	}
	if doc1["conversationId"] != child1ID || doc2["conversationId"] != child2ID {
		t.Fatalf("unexpected bound conversationIds: sub1=%v sub2=%v", doc1["conversationId"], doc2["conversationId"])
	}
	if doc1["_stepCount"] != float64(2) || doc2["_stepCount"] != float64(1) {
		t.Fatalf("unexpected step counts: sub1=%v sub2=%v", doc1["_stepCount"], doc2["_stepCount"])
	}
	if !strings.Contains(byID["call_sub_1"].Text, "Run store tests") || !strings.Contains(byID["call_sub_2"].Text, "ui.go") {
		t.Fatalf("missing child step targets: sub1=%s\nsub2=%s", byID["call_sub_1"].Text, byID["call_sub_2"].Text)
	}

	// 4. Child 1 completes via SYSTEM_MESSAGE (while a shell task SYSTEM_MESSAGE is ignored).
	writeJSONLLine(t, parentLog, map[string]any{
		"step_index": 13, "type": "SYSTEM_MESSAGE", "status": "DONE",
		"content": fmt.Sprintf("<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-06T09:27:00Z sender=%s/task-9 priority=MESSAGE_PRIORITY_HIGH content=bg shell done\n</SYSTEM_MESSAGE>", parentID),
	})
	writeJSONLLine(t, parentLog, map[string]any{
		"step_index": 14, "type": "SYSTEM_MESSAGE", "status": "DONE",
		"content": fmt.Sprintf("The following is a <SYSTEM_MESSAGE>\n\n<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-06T09:27:05Z sender=%s priority=MESSAGE_PRIORITY_HIGH content=# Store Audit\nFound lock contention in `runs.go`.\n</SYSTEM_MESSAGE>", child1ID),
	})
	turn.syncBackgroundSubagents()
	_, byID = sink.entries()

	if byID["call_sub_1"].Status != "completed" {
		t.Fatalf("call_sub_1 should complete after SYSTEM_MESSAGE, got %+v", byID["call_sub_1"])
	}
	if !strings.Contains(byID["call_sub_1"].Text, "Found lock contention") {
		t.Fatalf("call_sub_1 missing final report output: %s", byID["call_sub_1"].Text)
	}
	if byID["call_sub_2"].Status != "inProgress" {
		t.Fatalf("call_sub_2 should remain inProgress, got %+v", byID["call_sub_2"])
	}

	// 5. Parent kills child 2 via manage_subagents -> transitions to interrupted.
	turn.update(json.RawMessage(fmt.Sprintf(`{
		"sessionUpdate": "tool_call", "toolCallId": "call_kill", "name": "manage_subagents",
		"kind": "other", "status": "completed",
		"rawInput": {"Action": "kill", "ConversationIds": [%q]}
	}`, child2ID)))
	_, byID = sink.entries()
	if byID["call_sub_2"].Status != "interrupted" {
		t.Fatalf("call_sub_2 should be interrupted after manage_subagents kill, got %+v", byID["call_sub_2"])
	}

	// 6. Parent follows up with child 1 via send_message -> reactivates to inProgress until next reply.
	turn.update(json.RawMessage(fmt.Sprintf(`{
		"sessionUpdate": "tool_call", "toolCallId": "call_msg", "name": "send_message",
		"kind": "other", "status": "completed",
		"rawInput": {"Recipient": %q, "Message": "Check WAL mode too"}
	}`, child1ID)))
	_, byID = sink.entries()
	if byID["call_sub_1"].Status != "inProgress" {
		t.Fatalf("call_sub_1 should reactivate on send_message, got %+v", byID["call_sub_1"])
	}
	writeJSONLLine(t, parentLog, map[string]any{
		"step_index": 15, "type": "SYSTEM_MESSAGE", "status": "DONE",
		"content": fmt.Sprintf("<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-06T09:28:00Z sender=%s priority=MESSAGE_PRIORITY_HIGH content=WAL checked.\n</SYSTEM_MESSAGE>", child1ID),
	})
	turn.syncBackgroundSubagents()
	_, byID = sink.entries()
	if byID["call_sub_1"].Status != "completed" || !strings.Contains(byID["call_sub_1"].Text, "WAL checked.") {
		t.Fatalf("call_sub_1 should complete follow-up cleanly, got %+v", byID["call_sub_1"])
	}
}

func TestACPInvokeSubagentFailureTurnEndCleanupAndBudget(t *testing.T) {
	brainRoot := t.TempDir()
	origRootFn := agyTranscriptRootFn
	agyTranscriptRootFn = func() string { return brainRoot }
	t.Cleanup(func() { agyTranscriptRootFn = origRootFn })

	const (
		parentID = "parent-conv-2"
		childID  = "child-conv-big"
	)
	parentLog := filepath.Join(brainRoot, parentID, ".system_generated", "logs", "transcript_full.jsonl")
	childLog := filepath.Join(brainRoot, childID, ".system_generated", "logs", "transcript_full.jsonl")

	sink := newRecordingSink()
	turn := newACPTurn(&acpConn{sessionID: parentID}, agent.Spec{
		Thread: domain.Thread{ID: "thr-agy-edge", Model: "gemini-4-neon"},
	}, sink)

	// 1. Spawn error must immediately fail (never stick inProgress).
	turn.update(json.RawMessage(`{
		"sessionUpdate": "tool_call", "toolCallId": "call_fail", "name": "invoke_subagent",
		"status": "failed", "rawInput": {"Role": "Bad", "TypeName": "missing"},
		"rawOutput": {"error": "unknown subagent type"}
	}`))
	_, byID := sink.entries()
	if byID["call_fail"].Status != "failed" {
		t.Fatalf("failed invoke_subagent must not stay inProgress, got %+v", byID["call_fail"])
	}

	// 2. Oversized report output must stay valid JSON under acpSubagentJSONBudget.
	turn.update(json.RawMessage(`{
		"sessionUpdate": "tool_call", "toolCallId": "call_big", "name": "invoke_subagent",
		"status": "completed", "rawInput": {"Role": "Big Report", "TypeName": "research", "Prompt": "Audit"}
	}`))
	writeJSONLLine(t, parentLog, map[string]any{
		"step_index": 1, "type": "GENERIC", "status": "DONE",
		"content": fmt.Sprintf("Created the following subagent:\n{\"conversationId\":%q,\"logAbsoluteUri\":%q}\n", childID, pathToFileURI(childLog)),
	})
	writeJSONLLine(t, childLog, map[string]any{
		"step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE",
		"tool_calls": []map[string]any{{"name": "grep_search", "args": map[string]any{"Query": "SetMaxOpenConns"}}},
	})
	huge := strings.Repeat("详细审计发现条目-line\n", 4000)
	writeJSONLLine(t, parentLog, map[string]any{
		"step_index": 2, "type": "SYSTEM_MESSAGE", "status": "DONE",
		"content": fmt.Sprintf("<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-06T09:30:00Z sender=%s priority=MESSAGE_PRIORITY_HIGH content=%s\n</SYSTEM_MESSAGE>", childID, huge),
	})
	turn.syncBackgroundSubagents()
	_, byID = sink.entries()
	if len(byID["call_big"].Text) > acpSubagentJSONBudget {
		t.Fatalf("subagent JSON exceeded budget: %d > %d", len(byID["call_big"].Text), acpSubagentJSONBudget)
	}
	var parsed map[string]any
	if err := json.Unmarshal([]byte(byID["call_big"].Text), &parsed); err != nil {
		t.Fatalf("truncated subagent text must remain valid JSON: %v", err)
	}

	// 3. Unresolved background subagent closes cleanly on turn.end("interrupted") while preserving _steps.
	turn.update(json.RawMessage(`{
		"sessionUpdate": "tool_call", "toolCallId": "call_open", "name": "invoke_subagent",
		"status": "completed", "rawInput": {"Role": "Open Sub", "TypeName": "research", "Prompt": "Keep looking"}
	}`))
	turn.end("interrupted")
	_, byID = sink.entries()
	if byID["call_open"].Status != "interrupted" {
		t.Fatalf("open background subagent should close as interrupted on turn end, got %+v", byID["call_open"])
	}
	if !strings.Contains(byID["call_open"].Text, `"background":true`) {
		t.Fatalf("turn end overwrote enriched subagent JSON: %s", byID["call_open"].Text)
	}
}

func TestACPUsageUpdatePreservesHeldWarningAndClosesWaitingMessage(t *testing.T) {
	sink := newRecordingSink()
	turn := newACPTurn(&acpConn{sessionID: "sess-warn"}, agent.Spec{
		Thread: domain.Thread{ID: "thr-warn", Model: "gemini-4-neon"},
	}, sink)

	// Background run_command + waiting message + usage_update + completion + final reply.
	turn.update(json.RawMessage(`{
		"sessionUpdate": "tool_call", "toolCallId": "call_cmd", "name": "run_command",
		"kind": "execute", "title": "go test ./...", "status": "in_progress",
		"rawInput": {"CommandLine": "go test ./..."}
	}`))
	turn.update(json.RawMessage(`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Waiting for tests..."}}`))
	turn.update(json.RawMessage(`{"sessionUpdate":"usage_update","used":4500,"size":1048576}`))
	_, byID := sink.entries()
	if byID["msg-1"].Status != "completed" {
		t.Fatalf("waiting message should settle on usage_update, got %+v", byID["msg-1"])
	}
	turn.update(json.RawMessage(`{
		"sessionUpdate": "tool_call_update", "toolCallId": "call_cmd", "status": "completed",
		"rawOutput": {"output": "PASS\n", "exit_code": 0}
	}`))
	turn.update(json.RawMessage(`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\n\nAll tests passed."}}`))
	turn.update(json.RawMessage(`{"sessionUpdate":"usage_update","used":5200,"size":1048576}`))
	_, byID = sink.entries()
	if byID["msg-2"].Status != "completed" || !strings.Contains(byID["msg-2"].Text, "All tests passed.") {
		t.Fatalf("post-completion reply should open fresh msg-2, got %+v", byID["msg-2"])
	}

	// Held terminal warning banner must NOT be flushed prematurely by usage_update.
	turn.update(json.RawMessage(`{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\n⚠ There was a network issue connecting to the server, please try again.\n"}}`))
	turn.update(json.RawMessage(`{"sessionUpdate":"usage_update","used":5300,"size":1048576}`))
	if turn.heldWarningMsg == "" {
		t.Fatal("usage_update must not flush a held terminal warning banner")
	}
}
