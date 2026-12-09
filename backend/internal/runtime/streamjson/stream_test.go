package streamjson_test

import (
	"context"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
	"kephal/internal/runtime/agy"
	"kephal/internal/runtime/claude"
	"kephal/internal/runtime/streamjson"
)

type captureSink struct {
	updates []agent.Update
}

func (s *captureSink) Bound(string, string) error              { return nil }
func (s *captureSink) Started(string) error                    { return nil }
func (s *captureSink) Update(u agent.Update) error             { s.updates = append(s.updates, u); return nil }
func (s *captureSink) Approval(agent.ApprovalRequest) error    { return nil }
func (s *captureSink) ApprovalResolved(string, string) error   { return nil }

func writeFakeStreamCLI(t *testing.T, lines []string) string {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("shell fixture requires POSIX /bin/sh")
	}
	dir := t.TempDir()
	outFile := filepath.Join(dir, "events.jsonl")
	if err := os.WriteFile(outFile, []byte(strings.Join(lines, "\n")+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	script := filepath.Join(dir, "fake-cli.sh")
	body := "#!/bin/sh\nread -r _input\ncat '" + outFile + "'\n"
	if err := os.WriteFile(script, []byte(body), 0o755); err != nil {
		t.Fatal(err)
	}
	return script
}

func TestAGYMultiStepOrderingNeverOverwritesPreToolAssistant(t *testing.T) {
	cli := writeFakeStreamCLI(t, []string{
		`{"event":"init","conversation_id":"conv-1","init":{"model":"gemini-4-neon"}}`,
		`{"event":"step_update","step_update":{"conversation_id":"conv-1","step_index":1,"step_type":"agent_response","text_delta":"我先读取关键文件。","state":"RUNNING"}}`,
		`{"event":"step_update","step_update":{"conversation_id":"conv-1","step_index":2,"step_type":"tool","tool_name":"read_file","state":"RUNNING","tool_info":{"parameters":{"Path":"/repo/a.go"}}}}`,
		`{"event":"step_update","step_update":{"conversation_id":"conv-1","step_index":3,"step_type":"tool","tool_name":"read_file","state":"DONE","tool_info":{"parameters":{"Path":"/repo/b.go"},"output":"ok"}}}`,
		`{"event":"step_update","step_update":{"conversation_id":"conv-1","step_index":4,"step_type":"agent_response","text_delta":"## 分析结论\n","state":"RUNNING"}}`,
		// Late DONE for earlier parallel tool step-2 must NOT split the in-flight step-4 answer!
		`{"event":"step_update","step_update":{"conversation_id":"conv-1","step_index":2,"step_type":"tool","tool_name":"read_file","state":"DONE","tool_info":{"parameters":{"Path":"/repo/a.go"},"output":"ok"}}}`,
		`{"event":"step_update","step_update":{"conversation_id":"conv-1","step_index":4,"step_type":"agent_response","text_delta":"一切正常。","state":"DONE"}}`,
		`{"event":"result","result":{"conversation_id":"conv-1","status":"SUCCESS","response":"## 分析结论\n一切正常。","usage":{"input_tokens":100,"output_tokens":50,"total_tokens":150}}}`,
	})

	adapter := streamjson.Adapter{Codec: agy.Codec{}, Command: "agy", Executable: cli}
	sink := &captureSink{}
	outcome := adapter.Execute(context.Background(), agent.Spec{
		Thread: domain.Thread{ID: "thr-1", Worktree: t.TempDir(), Runtime: "agy"},
		Run:    domain.Run{ID: "run-1", Input: "分析代码"},
	}, sink, make(chan agent.Control))
	if outcome.State != domain.Completed {
		t.Fatalf("expected completed outcome, got %+v", outcome)
	}

	// Emulate store Seq assignment: first time an ID appears establishes its chronological Seq.
	type rec struct {
		id, kind, text, status string
	}
	var ordered []*rec
	byID := map[string]*rec{}
	for _, u := range sink.updates {
		if u.Kind == "usage" {
			continue
		}
		r, ok := byID[u.ID]
		if !ok {
			r = &rec{id: u.ID, kind: u.Kind}
			byID[u.ID] = r
			ordered = append(ordered, r)
		}
		if u.Status != "" {
			r.status = u.Status
		}
		if u.Append {
			r.text += u.Text
		} else if u.Text != "" {
			r.text = u.Text
		}
	}

	if len(ordered) != 4 {
		t.Fatalf("expected 4 distinct chronological entries (preamble, 2 tools, final answer), got %d: %+v", len(ordered), ordered)
	}
	if ordered[0].kind != "assistant" || ordered[0].text != "我先读取关键文件。" {
		t.Fatalf("entry 0 should be preamble assistant, got %+v", ordered[0])
	}
	if ordered[1].kind != "tool" || ordered[2].kind != "tool" {
		t.Fatalf("entries 1 & 2 should be tools, got %+v, %+v", ordered[1], ordered[2])
	}
	if ordered[3].kind != "assistant" || ordered[3].status != "completed" || ordered[3].text != "## 分析结论\n一切正常。" {
		t.Fatalf("entry 3 should be the final assistant report strictly AFTER tools (and deduplicated with result), got %+v", ordered[3])
	}
}

func TestClaudeMultiStepToolLoopSeparatesPostToolAssistantFromPreamble(t *testing.T) {
	cli := writeFakeStreamCLI(t, []string{
		`{"type":"system","subtype":"init","session_id":"cl-1","model":"claude-sonnet-4-6"}`,
		`{"type":"stream_event","session_id":"cl-1","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"先读一下文件。"}}}`,
		`{"type":"assistant","session_id":"cl-1","message":{"content":[{"type":"text","text":"先读一下文件。"},{"type":"tool_use","id":"toolu_1","name":"Read","input":{"file_path":"/repo/main.go"}}]}}`,
		`{"type":"user","session_id":"cl-1","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"package main"}]}}`,
		`{"type":"stream_event","session_id":"cl-1","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"这是最终分析结果。"}}}`,
		`{"type":"assistant","session_id":"cl-1","message":{"content":[{"type":"text","text":"这是最终分析结果。"}]}}`,
		`{"type":"result","session_id":"cl-1","subtype":"success","usage":{"input_tokens":50,"output_tokens":30}}`,
	})

	adapter := streamjson.Adapter{Codec: claude.Codec{}, Command: "claude", Executable: cli}
	sink := &captureSink{}
	outcome := adapter.Execute(context.Background(), agent.Spec{
		Thread: domain.Thread{ID: "thr-cl", Worktree: t.TempDir(), Runtime: "claude"},
		Run:    domain.Run{ID: "run-cl", Input: "分析"},
	}, sink, make(chan agent.Control))
	if outcome.State != domain.Completed {
		t.Fatalf("expected completed outcome, got %+v", outcome)
	}

	type rec struct {
		id, kind, text string
	}
	var ordered []*rec
	byID := map[string]*rec{}
	for _, u := range sink.updates {
		if u.Kind == "usage" {
			continue
		}
		r, ok := byID[u.ID]
		if !ok {
			r = &rec{id: u.ID, kind: u.Kind}
			byID[u.ID] = r
			ordered = append(ordered, r)
		}
		if u.Append {
			r.text += u.Text
		} else if u.Text != "" {
			r.text = u.Text
		}
	}

	if len(ordered) != 3 {
		t.Fatalf("expected 3 entries (preamble, tool, final), got %d: %+v", len(ordered), ordered)
	}
	if ordered[0].kind != "assistant" || ordered[0].text != "先读一下文件。" {
		t.Fatalf("expected preamble first, got %+v", ordered[0])
	}
	if ordered[1].kind != "tool" {
		t.Fatalf("expected tool second, got %+v", ordered[1])
	}
	if ordered[2].kind != "assistant" || ordered[2].text != "这是最终分析结果。" {
		t.Fatalf("expected final answer strictly after tool, got %+v", ordered[2])
	}
}

func TestClaudeSubagentPreservesMetadataAndTracksNestedChildSteps(t *testing.T) {
	cli := writeFakeStreamCLI(t, []string{
		`{"type":"system","subtype":"init","session_id":"cl-sub","model":"claude-opus-4-6"}`,
		`{"type":"assistant","session_id":"cl-sub","message":{"content":[{"type":"tool_use","id":"toolu_agent_1","name":"Agent","input":{"description":"分析鉴权与路由守卫","subagent_type":"Explore","model":"claude-sonnet-4-6","isolation":"worktree","prompt":"检查 src/router/guard.ts 中的鉴权边界"}}]}}`,
		// Nested child subagent events must NOT pollute the parent timeline!
		`{"type":"stream_event","session_id":"cl-sub","parent_tool_use_id":"toolu_agent_1","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"CHILD LEAK TEXT"}}}`,
		`{"type":"assistant","session_id":"cl-sub","parent_tool_use_id":"toolu_agent_1","message":{"content":[{"type":"text","text":"CHILD ASSISTANT LEAK"},{"type":"tool_use","id":"toolu_child_read","name":"Read","input":{"file_path":"/repo/src/router/guard.ts"}}]}}`,
		`{"type":"assistant","session_id":"cl-sub","parent_tool_use_id":"toolu_agent_1","message":{"content":[{"type":"tool_use","id":"toolu_child_grep","name":"Grep","input":{"pattern":"postMessage"}}]}}`,
		`{"type":"user","session_id":"cl-sub","parent_tool_use_id":"toolu_agent_1","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_child_read","content":"export function guard() {}"}]}}`,
		// Parent receives final subagent result as Anthropic content blocks
		`{"type":"user","session_id":"cl-sub","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_agent_1","content":[{"type":"text","text":"已完成排查：发现 guard.ts 缺少 event.origin 校验。"}]}]}}`,
		`{"type":"assistant","session_id":"cl-sub","message":{"content":[{"type":"text","text":"根据子代理分析，建议优先修复 guard.ts。"}]}}`,
		`{"type":"result","session_id":"cl-sub","subtype":"success","usage":{"input_tokens":80,"output_tokens":40}}`,
	})

	adapter := streamjson.Adapter{Codec: claude.Codec{}, Command: "claude", Executable: cli}
	sink := &captureSink{}
	outcome := adapter.Execute(context.Background(), agent.Spec{
		Thread: domain.Thread{ID: "thr-sub", Worktree: t.TempDir(), Runtime: "claude"},
		Run:    domain.Run{ID: "run-sub", Input: "分析鉴权"},
	}, sink, make(chan agent.Control))
	if outcome.State != domain.Completed {
		t.Fatalf("expected completed outcome, got %+v", outcome)
	}

	type rec struct {
		id, kind, title, status, text string
	}
	var ordered []*rec
	byID := map[string]*rec{}
	for _, u := range sink.updates {
		if u.Kind == "usage" {
			continue
		}
		r, ok := byID[u.ID]
		if !ok {
			r = &rec{id: u.ID, kind: u.Kind}
			byID[u.ID] = r
			ordered = append(ordered, r)
		}
		if u.Title != "" {
			r.title = u.Title
		}
		if u.Status != "" {
			r.status = u.Status
		}
		if u.Append {
			r.text += u.Text
		} else if u.Text != "" {
			r.text = u.Text
		}
	}

	if len(ordered) != 2 {
		t.Fatalf("expected exactly 2 parent entries (subagent tool + final assistant), got %d: %+v", len(ordered), ordered)
	}
	sub := ordered[0]
	if sub.kind != "tool" || sub.title != "Agent" || sub.status != "completed" {
		t.Fatalf("unexpected subagent entry: %+v", sub)
	}
	for _, want := range []string{"分析鉴权与路由守卫", "Explore", "claude-sonnet-4-6", `"_stepCount":2`, "guard.ts", "已完成排查：发现 guard.ts 缺少 event.origin 校验。"} {
		if !strings.Contains(sub.text, want) {
			t.Fatalf("expected subagent entry to retain %q, got:\n%s", want, sub.text)
		}
	}
	if strings.Contains(sub.text, "CHILD LEAK") || strings.Contains(ordered[1].text, "CHILD") {
		t.Fatalf("child subagent text leaked into parent timeline: %+v", ordered)
	}
	if ordered[1].kind != "assistant" || !strings.Contains(ordered[1].text, "优先修复 guard.ts") {
		t.Fatalf("unexpected final assistant entry: %+v", ordered[1])
	}
}
