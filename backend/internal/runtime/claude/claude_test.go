package claude

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

func TestReviewUsesStructuredOutputAndNoTools(t *testing.T) {
	codec := Codec{}
	args := codec.Args(domain.Thread{Role: "reviewer", ProviderID: "saved-session"})
	i := slices.Index(args, "--tools")
	if i < 0 || args[i+1] != "" || !slices.Equal(args[len(args)-2:], []string{"--resume", "saved-session"}) {
		t.Fatalf("incorrect reviewer flags: %v", args)
	}
	raw := json.RawMessage(`{"type":"result","subtype":"success","session_id":"saved-session","structured_output":{"decision":"accepted","findings":[]}}`)
	e, err := codec.Decode(raw)
	if err != nil || e.SessionID != "saved-session" || e.Result == nil || e.Result.State != domain.Completed ||
		!bytes.Contains(e.Result.Structured, []byte("accepted")) {
		t.Fatalf("structured review was not mapped: %+v, %v", e, err)
	}
	raw = json.RawMessage(`{"type":"result","subtype":"success","session_id":"saved-session","result":"Not logged in · Please run /login"}`)
	e, err = codec.Decode(raw)
	if err != nil || e.Result == nil || e.Result.State != domain.Failed {
		t.Fatalf("authentication failure was treated as success: %+v, %v", e, err)
	}

	// Reviewer must stay read-only even when runtime default or thread requests bypass.
	revArgs, err := codec.ArgsFor(
		domain.Thread{Role: "reviewer", PermissionMode: domain.ModeBypass, ProviderID: "saved-session"},
		domain.RuntimeConfig{Mode: domain.ModeBypass, ExtraArgs: "--dangerously-skip-permissions"},
	)
	if err != nil {
		t.Fatal(err)
	}
	if slices.Contains(revArgs, "--dangerously-skip-permissions") || slices.Contains(revArgs, "bypassPermissions") {
		t.Fatalf("reviewer must never receive bypass flags: %v", revArgs)
	}
}

func TestLaunchModesBypassAndAuto(t *testing.T) {
	codec := Codec{}

	// Bypass mode + effort
	bypassArgs, err := codec.ArgsFor(
		domain.Thread{PermissionMode: domain.ModeBypass, Effort: domain.EffortXHigh},
		domain.RuntimeConfig{Model: "claude-sonnet-4-6", ExtraArgs: "--max-budget-usd 5"},
	)
	if err != nil {
		t.Fatal(err)
	}
	if !slices.Contains(bypassArgs, "--dangerously-skip-permissions") {
		t.Fatalf("missing --dangerously-skip-permissions: %v", bypassArgs)
	}
	pm := slices.Index(bypassArgs, "--permission-mode")
	if pm < 0 || bypassArgs[pm+1] != "bypassPermissions" {
		t.Fatalf("expected bypassPermissions mode: %v", bypassArgs)
	}
	toolsIdx := slices.Index(bypassArgs, "--tools")
	if toolsIdx < 0 || bypassArgs[toolsIdx+1] != "default" {
		t.Fatalf("expected --tools default in bypass mode: %v", bypassArgs)
	}
	effIdx := slices.Index(bypassArgs, "--effort")
	if effIdx < 0 || bypassArgs[effIdx+1] != "xhigh" {
		t.Fatalf("expected --effort xhigh: %v", bypassArgs)
	}
	if !slices.Contains(bypassArgs, "claude-sonnet-4-6") || !slices.Contains(bypassArgs, "--max-budget-usd") {
		t.Fatalf("missing model or extra args: %v", bypassArgs)
	}

	// Auto-accept-edits mode
	editsArgs, err := codec.ArgsFor(domain.Thread{PermissionMode: domain.ModeAutoAcceptEdits}, domain.RuntimeConfig{})
	if err != nil {
		t.Fatal(err)
	}
	pm = slices.Index(editsArgs, "--permission-mode")
	if pm < 0 || editsArgs[pm+1] != "acceptEdits" {
		t.Fatalf("expected acceptEdits mode: %v", editsArgs)
	}

	// Auto mode
	autoArgs, err := codec.ArgsFor(domain.Thread{PermissionMode: domain.ModeAuto}, domain.RuntimeConfig{})
	if err != nil {
		t.Fatal(err)
	}
	pm = slices.Index(autoArgs, "--permission-mode")
	if pm < 0 || autoArgs[pm+1] != "auto" {
		t.Fatalf("expected auto mode: %v", autoArgs)
	}

	// Supervised (approval-required) mode stays read-only plan
	supArgs, err := codec.ArgsFor(domain.Thread{PermissionMode: domain.ModeApprovalRequired}, domain.RuntimeConfig{})
	if err != nil {
		t.Fatal(err)
	}
	pm = slices.Index(supArgs, "--permission-mode")
	if pm < 0 || supArgs[pm+1] != "plan" {
		t.Fatalf("expected plan mode: %v", supArgs)
	}
}

func TestParseInitModels(t *testing.T) {
	payload := []byte(`{
		"type": "control_response",
		"response": {
			"subtype": "success",
			"request_id": "kephal-probe",
			"response": {
				"models": [
					{
						"value": "default",
						"resolvedModel": "claude-opus-5-5",
						"displayName": "Default (recommended)",
						"description": "Use the default model (currently Opus 5.5) · $4/$20 per Mtok",
						"supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]
					},
					{
						"value": "opus",
						"resolvedModel": "claude-opus-5-5",
						"displayName": "Opus",
						"description": "Opus 5.5 · Best for everyday, complex tasks · $4/$20 per Mtok",
						"supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]
					},
					{
						"value": "claude-fable-5[1m]",
						"resolvedModel": "claude-fable-5",
						"displayName": "Fable",
						"description": "Fable 5 · Most capable for your hardest and longest-running tasks",
						"supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]
					},
					{
						"value": "sonnet",
						"resolvedModel": "claude-sonnet-5-5",
						"displayName": "Sonnet",
						"description": "Sonnet 5.5 · Efficient for routine tasks · $2/$10 per Mtok",
						"supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]
					},
					{
						"value": "haiku",
						"resolvedModel": "claude-haiku-5-5",
						"displayName": "Haiku",
						"description": "Haiku 5.5 · Fastest for quick answers",
						"supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]
					}
				]
			}
		}
	}`)
	models, ok := ParseInitModels(payload)
	if !ok {
		t.Fatal("expected ok=true for control_response")
	}
	if len(models) != 4 {
		t.Fatalf("expected 4 concrete models (skipping default), got %d: %+v", len(models), models)
	}
	if models[0].ID != "opus" || models[0].Name != "Claude Opus 5.5" || models[0].ResolvedID != "claude-opus-5-5" || !models[0].IsDefault {
		t.Fatalf("unexpected opus entry: %+v", models[0])
	}
	if models[1].ID != "claude-fable-5[1m]" || models[1].Name != "Claude Fable 5" || models[1].IsDefault {
		t.Fatalf("unexpected fable entry: %+v", models[1])
	}
	if models[2].ID != "sonnet" || models[2].Name != "Claude Sonnet 5.5" {
		t.Fatalf("unexpected sonnet entry: %+v", models[2])
	}
	if models[3].ID != "haiku" || models[3].Name != "Claude Haiku 5.5" || len(models[3].Efforts) != 5 {
		t.Fatalf("unexpected haiku entry: %+v", models[3])
	}
	if _, ok := ParseInitModels([]byte(`{"type":"system","subtype":"hook_started"}`)); ok {
		t.Fatal("non-control_response should return ok=false")
	}
}

func TestClaudeInputWithAttachmentsEncodesBase64ImageBlock(t *testing.T) {
	dir := t.TempDir()
	imgPath := filepath.Join(dir, "shot.png")
	docPath := filepath.Join(dir, "report.txt")
	if err := os.WriteFile(docPath, []byte("report contents"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(imgPath, []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'}, 0o600); err != nil {
		t.Fatal(err)
	}
	payload := (Codec{}).InputWithAttachments("检查一下UI", []domain.Attachment{
		{ID: "a1", Name: "shot.png", Path: imgPath, MIMEType: "image/png"},
		{ID: "a2", Name: "report.txt", Path: docPath, MIMEType: "text/plain"},
	})
	raw, err := json.Marshal(payload)
	if err != nil {
		t.Fatal(err)
	}
	s := string(raw)
	if !strings.Contains(s, `"type":"image"`) || !strings.Contains(s, `"type":"base64"`) || !strings.Contains(s, `"media_type":"image/png"`) || !strings.Contains(s, "检查一下UI") {
		t.Fatalf("unexpected claude multimodal payload: %s", s)
	}
	if strings.Count(s, `"type":"image"`) != 1 || !strings.Contains(s, "Attached file") || !strings.Contains(s, "report.txt") {
		t.Fatalf("expected the document to be referenced by path: %s", s)
	}
}

func TestClaudeStreamingToolInputDeltaAndSystemEvents(t *testing.T) {
	dec := (Codec{}).NewDecoder()

	// 1. Streaming tool_use via content_block_start + input_json_delta + content_block_stop
	ev1, err := dec.Decode(json.RawMessage(`{"type":"stream_event","session_id":"s1","event":{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_edit_1","name":"Edit"}}}`))
	if err != nil || len(ev1.Updates) != 1 || ev1.Updates[0].ID != "toolu_edit_1" || ev1.Updates[0].Title != "Edit" || ev1.Updates[0].Status != "inProgress" {
		t.Fatalf("expected immediate tool_use start update, got %+v err=%v", ev1, err)
	}

	ev2, err := dec.Decode(json.RawMessage(`{"type":"stream_event","session_id":"s1","event":{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"file_path\":\"internal/ui/chat.go\",\"old_string\":\"a\\n\",\"new_string\":\"a\\nb\\nc\\n\"}"}}}`))
	if err != nil || ev2.DeltaText == "" || len(ev2.Updates) != 1 || !strings.Contains(ev2.Updates[0].Text, "chat.go") {
		t.Fatalf("expected streaming input_json_delta update + DeltaText, got %+v err=%v", ev2, err)
	}

	// 2. TodoWrite converts cleanly to Kind="plan"
	evTodo, err := dec.Decode(json.RawMessage(`{"type":"assistant","session_id":"s1","message":{"content":[{"type":"tool_use","id":"toolu_todo","name":"TodoWrite","input":{"todos":[{"content":"Audit protocols","status":"completed"},{"content":"Design UI","status":"in_progress"}]}}]}}`))
	if err != nil || len(evTodo.Updates) != 1 || evTodo.Updates[0].Kind != "plan" || !strings.Contains(evTodo.Updates[0].Text, "Audit protocols") {
		t.Fatalf("expected TodoWrite to map to Kind=plan, got %+v err=%v", evTodo, err)
	}

	// 3. compact_boundary, rate_limit_event, hook_response, auth_status
	evCompact, err := dec.Decode(json.RawMessage(`{"type":"system","subtype":"compact_boundary","session_id":"s1","compact_metadata":{"trigger":"auto","pre_tokens":120000,"post_tokens":24000}}`))
	if err != nil || len(evCompact.Updates) != 1 || evCompact.Updates[0].Kind != "event" || evCompact.Updates[0].Title != "compact" {
		t.Fatalf("expected compact_boundary event, got %+v err=%v", evCompact, err)
	}
	evRL, err := dec.Decode(json.RawMessage(`{"type":"rate_limit_event","session_id":"s1","rate_limit_info":{"status":"allowed_warning","utilization":0.87,"resetsAt":1795180000,"rateLimitType":"five_hour"}}`))
	if err != nil || len(evRL.Updates) != 1 || evRL.Updates[0].Kind != "event" || evRL.Updates[0].Title != "ratelimit" {
		t.Fatalf("expected rate_limit_event update, got %+v err=%v", evRL, err)
	}
	evHook, err := dec.Decode(json.RawMessage(`{"type":"system","subtype":"hook_response","session_id":"s1","hook_id":"h1","hook_event":"PreToolUse","hook_name":"lint","outcome":"success","output":"ok"}`))
	if err != nil || len(evHook.Updates) != 1 || evHook.Updates[0].Kind != "event" || evHook.Updates[0].Title != "hook" {
		t.Fatalf("expected hook_response event, got %+v err=%v", evHook, err)
	}
	evAuth, err := dec.Decode(json.RawMessage(`{"type":"auth_status","session_id":"s1","isAuthenticating":false,"error":"Token expired"}`))
	if err != nil || len(evAuth.Updates) != 1 || evAuth.Updates[0].Kind != "diagnostic" || evAuth.Updates[0].Title != "auth" {
		t.Fatalf("expected auth_status diagnostic, got %+v err=%v", evAuth, err)
	}
}

func TestClaudeEnvDisablesAutoUpdaterByDefault(t *testing.T) {
	t.Setenv("DISABLE_AUTOUPDATER", "placeholder")
	if err := os.Unsetenv("DISABLE_AUTOUPDATER"); err != nil {
		t.Fatal(err)
	}
	env := claudeEnv(nil)
	if !slices.Contains(env, "DISABLE_AUTOUPDATER=1") {
		t.Fatalf("expected DISABLE_AUTOUPDATER=1 by default, got %v", env)
	}
	overridden := claudeEnv([]domain.EnvVar{{Key: "DISABLE_AUTOUPDATER", Value: "0"}})
	if !slices.Contains(overridden, "DISABLE_AUTOUPDATER=0") || slices.Contains(overridden, "DISABLE_AUTOUPDATER=1") {
		t.Fatalf("expected explicit user override to win, got %v", overridden)
	}
}

func TestClaudeCacheReadAndWriteTokens(t *testing.T) {
	dec := (Codec{}).NewDecoder()

	evStart, err := dec.Decode(json.RawMessage(`{"type":"stream_event","session_id":"s1","event":{"type":"message_start","message":{"model":"claude-opus-5-5","usage":{"input_tokens":320,"cache_read_input_tokens":48000,"cache_creation_input_tokens":1680,"output_tokens":4}}}}`))
	if err != nil || evStart.Usage == nil {
		t.Fatalf("expected message_start usage, got %+v err=%v", evStart, err)
	}
	if evStart.Usage.InputTokens != 320 || evStart.Usage.CacheReadTokens != 48000 || evStart.Usage.CacheWriteTokens != 1680 || evStart.Usage.TotalTokens != 50004 {
		t.Fatalf("unexpected message_start cache breakdown: %+v", evStart.Usage)
	}

	evRes, err := dec.Decode(json.RawMessage(`{"type":"result","subtype":"success","session_id":"s1","usage":{"input_tokens":1200,"cache_read_input_tokens":180000,"cache_creation_input_tokens":4800,"output_tokens":2400}}`))
	if err != nil || evRes.Usage == nil {
		t.Fatalf("expected result usage, got %+v err=%v", evRes, err)
	}
	if evRes.Usage.InputTokens != 1200 || evRes.Usage.CacheReadTokens != 180000 || evRes.Usage.CacheWriteTokens != 4800 || evRes.Usage.OutputTokens != 2400 || evRes.Usage.TotalTokens != 188400 {
		t.Fatalf("unexpected result cache breakdown: %+v", evRes.Usage)
	}
	if hit, ok := evRes.Usage.CacheHitRate(); !ok || hit < 96.7 || hit > 96.8 {
		t.Fatalf("expected ~96.8%% cache hit rate, got %.2f%% (ok=%v)", hit, ok)
	}

	// Multi-step turn: message_start + message_delta (with cache_read) + assistant.message.usage across 2 messages,
	// plus fallback when result omits top-level usage.
	decMulti := (Codec{}).NewDecoder()
	_, err = decMulti.Decode(json.RawMessage(`{"type":"stream_event","session_id":"s2","event":{"type":"message_start","message":{"id":"msg_1","model":"claude-opus-5-5","usage":{"input_tokens":500,"cache_read_input_tokens":20000,"cache_creation_input_tokens":1000,"output_tokens":2}}}}`))
	if err != nil {
		t.Fatal(err)
	}
	evDelta, err := decMulti.Decode(json.RawMessage(`{"type":"stream_event","session_id":"s2","event":{"type":"message_delta","usage":{"output_tokens":120,"cache_read_input_tokens":20000}}}`))
	if err != nil || evDelta.Usage == nil || evDelta.Usage.OutputTokens != 120 || evDelta.Usage.CacheReadTokens != 20000 {
		t.Fatalf("message_delta must preserve cache_read and update output: %+v err=%v", evDelta.Usage, err)
	}
	evAsst, err := decMulti.Decode(json.RawMessage(`{"type":"assistant","session_id":"s2","message":{"id":"msg_2","content":[{"type":"text","text":"Done"}],"usage":{"input_tokens":300,"cache_read_input_tokens":25000,"cache_creation_input_tokens":0,"output_tokens":80}}}`))
	if err != nil || evAsst.Usage == nil {
		t.Fatalf("assistant.message.usage must be decoded and summed across steps: %+v err=%v", evAsst, err)
	}
	if evAsst.Usage.InputTokens != 800 || evAsst.Usage.CacheReadTokens != 45000 || evAsst.Usage.CacheWriteTokens != 1000 || evAsst.Usage.OutputTokens != 200 || !evAsst.Usage.CacheKnown {
		t.Fatalf("unexpected multi-step summed Claude usage: %+v", evAsst.Usage)
	}
	// ContextTokens must reflect the latest single API message (msg_2: 300+25000+80 = 25380), NOT the summed total across steps!
	if evAsst.Usage.ContextTokens != 25380 {
		t.Fatalf("expected multi-step ContextTokens=25380 (latest msg_2), got %+v", evAsst.Usage)
	}

	// Result fallback to modelUsage when top-level usage is absent, capturing contextWindow too
	decMU := (Codec{}).NewDecoder()
	evMU, err := decMU.Decode(json.RawMessage(`{"type":"result","subtype":"success","session_id":"s3","modelUsage":{"claude-opus-5-5":{"inputTokens":400,"outputTokens":100,"cacheReadInputTokens":19600,"cacheCreationInputTokens":0,"contextWindow":1000000}}}`))
	if err != nil || evMU.Usage == nil || evMU.Usage.CacheReadTokens != 19600 || evMU.Usage.InputTokens != 400 || !evMU.Usage.CacheKnown || evMU.Usage.ContextWindow != 1000000 || evMU.Usage.ContextTokens != 20100 {
		t.Fatalf("expected result.modelUsage fallback with contextWindow=1000000, got %+v err=%v", evMU.Usage, err)
	}
}

func TestClaudeThinkingLifecycleAndDeduplication(t *testing.T) {
	dec := (Codec{}).NewDecoder()
	_, err := dec.Decode(json.RawMessage(`{"type":"stream_event","session_id":"s1","event":{"type":"message_start","message":{"id":"msg_1"}}}`))
	if err != nil {
		t.Fatal(err)
	}
	evStart, err := dec.Decode(json.RawMessage(`{"type":"stream_event","session_id":"s1","event":{"type":"content_block_start","index":0,"content_block":{"type":"thinking"}}}`))
	if err != nil || len(evStart.Updates) != 1 || evStart.Updates[0].Kind != "reasoning" || evStart.Updates[0].Status != "inProgress" {
		t.Fatalf("expected inProgress reasoning update on thinking block start, got %+v err=%v", evStart.Updates, err)
	}
	evDelta, err := dec.Decode(json.RawMessage(`{"type":"stream_event","session_id":"s1","event":{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Inspecting handlers"}}}`))
	if err != nil || len(evDelta.Updates) != 1 || evDelta.Updates[0].Text != "Inspecting handlers" || !evDelta.Updates[0].Append {
		t.Fatalf("expected streamed thinking delta, got %+v err=%v", evDelta.Updates, err)
	}
	evStop, err := dec.Decode(json.RawMessage(`{"type":"stream_event","session_id":"s1","event":{"type":"content_block_stop","index":0}}`))
	if err != nil || len(evStop.Updates) != 1 || evStop.Updates[0].Kind != "reasoning" || evStop.Updates[0].Status != "completed" || !evStop.Updates[0].Append {
		t.Fatalf("expected thinking block stop to finalize reasoning status, got %+v err=%v", evStop.Updates, err)
	}
	// Summary assistant frame after streaming must not duplicate the already-streamed thinking block.
	evAsst, err := dec.Decode(json.RawMessage(`{"type":"assistant","session_id":"s1","message":{"id":"msg_1","content":[{"type":"thinking","thinking":"Inspecting handlers"},{"type":"text","text":"Done"}]}}`))
	if err != nil {
		t.Fatal(err)
	}
	for _, u := range evAsst.Updates {
		if u.Kind == "reasoning" {
			t.Fatalf("expected streamed thinking not to be duplicated on assistant summary frame, got %+v", evAsst.Updates)
		}
	}
}

func TestClaudePolymorphicWireFieldsAndTextDedup(t *testing.T) {
	dec := (Codec{}).NewDecoder()

	// 1. type="user" with plain string content (not []block) must decode cleanly without error.
	if _, err := dec.Decode(json.RawMessage(`{"type":"user","session_id":"s1","message":{"role":"user","content":"Hello plain text"}}`)); err != nil {
		t.Fatalf("expected user string content to decode cleanly, got err=%v", err)
	}

	// 2. Top-level API error event with object error payload must emit failed diagnostic.
	evErr, err := dec.Decode(json.RawMessage(`{"type":"error","session_id":"s1","error":{"type":"overloaded_error","message":"Upstream overloaded"}}`))
	if err != nil || len(evErr.Updates) != 1 || evErr.Updates[0].Kind != "diagnostic" || !strings.Contains(evErr.Updates[0].Text, "Upstream overloaded") {
		t.Fatalf("expected object error decoded as diagnostic, got %+v err=%v", evErr.Updates, err)
	}

	// 3. Result error with object entries in errors[] must decode cleanly.
	evRes, err := dec.Decode(json.RawMessage(`{"type":"result","subtype":"error","is_error":true,"session_id":"s1","errors":[{"type":"rate_limit","message":"Too many requests"}]}`))
	if err != nil || evRes.Result == nil || evRes.Result.State != domain.Failed || !strings.Contains(evRes.Result.Detail, "Too many requests") {
		t.Fatalf("expected object errors[] decoded cleanly, got %+v err=%v", evRes.Result, err)
	}

	// 4. Streamed text_delta finalized at content_block_stop must not be duplicated by assistant summary frame.
	if _, err := dec.Decode(json.RawMessage(`{"type":"stream_event","session_id":"s1","event":{"type":"message_start","message":{"id":"msg_t1"}}}`)); err != nil {
		t.Fatal(err)
	}
	if _, err := dec.Decode(json.RawMessage(`{"type":"stream_event","session_id":"s1","event":{"type":"content_block_start","index":0,"content_block":{"type":"text"}}}`)); err != nil {
		t.Fatal(err)
	}
	if _, err := dec.Decode(json.RawMessage(`{"type":"stream_event","session_id":"s1","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Checking files"}}}`)); err != nil {
		t.Fatal(err)
	}
	evStop, err := dec.Decode(json.RawMessage(`{"type":"stream_event","session_id":"s1","event":{"type":"content_block_stop","index":0}}`))
	if err != nil || len(evStop.Updates) != 1 || evStop.Updates[0].Kind != "assistant" || evStop.Updates[0].Status != "completed" {
		t.Fatalf("expected text content_block_stop to finalize status, got %+v err=%v", evStop.Updates, err)
	}
	evAsst, err := dec.Decode(json.RawMessage(`{"type":"assistant","session_id":"s1","message":{"id":"msg_t1","content":[{"type":"text","text":"Checking files"}]}}`))
	if err != nil {
		t.Fatal(err)
	}
	if len(evAsst.Updates) != 0 {
		t.Fatalf("expected already-streamed assistant text not to duplicate, got %+v", evAsst.Updates)
	}
}

func TestParseInitCatalogDecodesModelsAndCommands(t *testing.T) {
	raw := []byte(`{
		"type": "control_response",
		"response": {
			"subtype": "success",
			"response": {
				"commands": [
					{"name": "compact", "description": "Clear conversation history", "argumentHint": "[instructions]"},
					{"name": "sc:analyze", "description": "Deep analysis", "argumentHint": "[target]"},
					{"name": "__internal_debug", "description": "Hidden internal command"}
				],
				"models": [
					{"value": "default", "resolvedModel": "claude-opus-4-6", "displayName": "Default"},
					{"value": "opus", "resolvedModel": "claude-opus-4-6", "displayName": "Opus", "description": "Opus 4.6 · Complex reasoning", "supportedEffortLevels": ["low","medium","high","max"]}
				]
			}
		}
	}`)
	models, cmds, ok := ParseInitCatalog(raw)
	if !ok {
		t.Fatal("expected ParseInitCatalog ok=true")
	}
	if len(models) != 1 || models[0].ID != "opus" || !models[0].IsDefault {
		t.Fatalf("unexpected models: %+v", models)
	}
	if len(cmds) != 2 {
		t.Fatalf("expected 2 non-internal commands, got %+v", cmds)
	}
	if cmds[0].Name != "compact" || cmds[0].Scope != "builtin" {
		t.Fatalf("unexpected first command: %+v", cmds[0])
	}
	if cmds[1].Name != "sc:analyze" || cmds[1].Scope != "plugin" {
		t.Fatalf("unexpected plugin command: %+v", cmds[1])
	}
}

func TestDecodeClaudeControlRequestAskUserQuestionAndResponse(t *testing.T) {
	codec := Codec{}
	raw := json.RawMessage(`{
		"type": "control_request",
		"request_id": "req-ask-1",
		"request": {
			"subtype": "can_use_tool",
			"tool_name": "AskUserQuestion",
			"tool_use_id": "toolu_ask_1",
			"input": {
				"questions": [
					{
						"header": "Target",
						"question": "Which modules should we update?",
						"multiSelect": true,
						"options": [
							{"label": "Sync", "description": "Keep background sessions synced"},
							{"label": "Ask", "description": "Register ask_user tool"}
						]
					}
				]
			}
		}
	}`)
	ev, err := codec.Decode(raw)
	if err != nil {
		t.Fatalf("Decode control_request failed: %v", err)
	}
	if len(ev.ControlRequests) != 1 {
		t.Fatalf("expected 1 control request, got %+v", ev.ControlRequests)
	}
	cr := ev.ControlRequests[0]
	if cr.RequestID != "req-ask-1" || cr.Method != "item/tool/requestUserInput" {
		t.Fatalf("unexpected control request: %+v", cr)
	}
	if !strings.Contains(cr.Summary, `"multiSelect":true`) || !strings.Contains(cr.Summary, `"Sync"`) {
		t.Fatalf("unexpected normalized summary: %s", cr.Summary)
	}

	reply := codec.BuildControlResponse(cr, `answer:{"q1":["Sync","Ask"]}`)
	b, err := json.Marshal(reply)
	if err != nil {
		t.Fatal(err)
	}
	s := string(b)
	if !strings.Contains(s, `"behavior":"allow"`) || !strings.Contains(s, `"Which modules should we update?":"Sync, Ask"`) {
		t.Fatalf("unexpected AskUserQuestion control_response: %s", s)
	}

	declined := codec.BuildControlResponse(cr, "decline")
	db, _ := json.Marshal(declined)
	if !strings.Contains(string(db), `"behavior":"deny"`) {
		t.Fatalf("expected deny on decline, got %s", string(db))
	}
}

func TestTitleArgsIncludeNoSessionPersistenceAndProbeConfigDir(t *testing.T) {
	args := (Codec{}).Args(domain.Thread{Role: "title"})
	if !slices.Contains(args, "--no-session-persistence") {
		t.Fatalf("title args must include --no-session-persistence: %v", args)
	}
	if !slices.Contains(args, "--strict-mcp-config") || !slices.Contains(args, "--setting-sources") {
		t.Fatalf("title args must isolate MCP and settings: %v", args)
	}

	fakeHome := t.TempDir()
	t.Setenv("HOME", fakeHome)
	t.Setenv("USERPROFILE", fakeHome)
	t.Setenv("CLAUDE_CONFIG_DIR", "")
	t.Setenv("ANTHROPIC_API_KEY", "")
	t.Setenv("ANTHROPIC_AUTH_TOKEN", "")
	if err := os.MkdirAll(filepath.Join(fakeHome, ".claude"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(fakeHome, ".claude", ".credentials.json"), []byte(`{"claudeAiOauth":{}}`), 0o600); err != nil {
		t.Fatal(err)
	}

	dataDir := t.TempDir()
	overrides, cleanup := prepareClaudeProbeConfigDir(agent.WithDataDir(context.Background(), dataDir), nil)
	defer cleanup()
	wantDir := filepath.Join(dataDir, "runtime-profiles", "claude", "probe")
	if len(overrides) != 1 || overrides[0].Key != "CLAUDE_CONFIG_DIR" || overrides[0].Value != wantDir {
		t.Fatalf("expected isolated CLAUDE_CONFIG_DIR=%q, got %+v", wantDir, overrides)
	}
	if raw, err := os.ReadFile(filepath.Join(wantDir, ".credentials.json")); err != nil || string(raw) != `{"claudeAiOauth":{}}` {
		t.Fatalf("expected credentials staged into probe dir: body=%q err=%v", raw, err)
	}
}

func TestSubagentReadOnlyArgsRestrictEditToolsAndKeepEffort(t *testing.T) {
	args, err := (Codec{}).ArgsFor(domain.Thread{
		Role:           "subagent-readonly",
		Model:          "claude-opus-4-6",
		Effort:         domain.EffortMax,
		PermissionMode: domain.ModeFullAccess,
		ProviderID:     "sub-sess-1",
	}, domain.RuntimeConfig{ExtraArgs: "--dangerously-skip-permissions --tools Bash,Edit"})
	if err != nil {
		t.Fatal(err)
	}
	// Last occurrences after ExtraArgs must enforce read-only plan mode without Bash/Edit/Write.
	lastVal := func(flag string) (int, string) {
		for i := len(args) - 2; i >= 0; i-- {
			if args[i] == flag {
				return i, args[i+1]
			}
		}
		return -1, ""
	}
	if pmIdx, pmVal := lastVal("--permission-mode"); pmIdx < 0 || pmVal != "plan" {
		t.Fatalf("expected trailing --permission-mode plan, got %v", args)
	}
	if ppIdx, ppVal := lastVal("--permission-prompts"); ppIdx < 0 || ppVal != "none" {
		t.Fatalf("expected trailing --permission-prompts none, got %v", args)
	}
	ti, tv := lastVal("--tools")
	extraToolsIdx := slices.Index(args, "--tools")
	if ti < 0 || tv != "Read,Glob,Grep" || ti <= extraToolsIdx {
		t.Fatalf("expected enforced --tools Read,Glob,Grep after ExtraArgs, got %v", args)
	}
	di, dv := lastVal("--disallowedTools")
	if di < 0 || !strings.Contains(dv, "Bash") || !strings.Contains(dv, "Edit") || !strings.Contains(dv, "Write") {
		t.Fatalf("expected --disallowedTools blocking Bash/Edit/Write, got %v", args)
	}
	ei := slices.Index(args, "--effort")
	if ei < 0 || args[ei+1] != "max" {
		t.Fatalf("expected --effort max, got %v", args)
	}
	ri := slices.Index(args, "--resume")
	if ri < 0 || args[ri+1] != "sub-sess-1" {
		t.Fatalf("expected --resume sub-sess-1, got %v", args)
	}
}

func TestClaudeCustomModelExecutionEnv(t *testing.T) {
	t.Setenv("ANTHROPIC_API_KEY", "sk-global-host-key")
	t.Setenv("ANTHROPIC_AUTH_TOKEN", "")
	t.Setenv("ANTHROPIC_BASE_URL", "")

	providers := []domain.CustomModelProvider{
		(domain.CustomModelProvider{
			ID:      "anthropic-proxy",
			Name:    "Anthropic Proxy",
			API:     domain.ProviderAPIAnthropic,
			BaseURL: "https://claude-proxy.example.com/v1/",
			APIKey:  "$CUSTOM_ANTHROPIC_TOKEN",
			Headers: map[string]string{
				"X-Trace-Id": "trace-42",
				"X-Team":     "core",
			},
			Enabled: true,
			Agents:  []string{"claude", "dim"},
			Models: []domain.CustomModelEntry{
				{ID: "claude-sonnet-4-6", Name: "Claude Sonnet 4.6", Enabled: true, Reasoning: true},
			},
		}).Clone(),
	}

	codec := Codec{}
	cfg := domain.RuntimeConfig{
		Env: []domain.EnvVar{{Key: "CUSTOM_ANTHROPIC_TOKEN", Value: "tok-custom-secret"}},
	}
	th := domain.Thread{
		Runtime: "claude",
		Model:   "anthropic-proxy/claude-sonnet-4-6",
	}

	eff, extraEnv, stripEnv, bound := codec.ResolveCustomModelExecution(th, cfg, providers)
	if eff.Model != "claude-sonnet-4-6" {
		t.Fatalf("expected bare CLI model claude-sonnet-4-6, got %q", eff.Model)
	}
	if bound != "anthropic-proxy/claude-sonnet-4-6" {
		t.Fatalf("expected qualified bound ID anthropic-proxy/claude-sonnet-4-6, got %q", bound)
	}
	args, err := codec.ArgsFor(eff, cfg)
	if err != nil {
		t.Fatal(err)
	}
	if mi := slices.Index(args, "--model"); mi < 0 || args[mi+1] != "claude-sonnet-4-6" {
		t.Fatalf("expected bare --model arg, got %v", args)
	}
	if !slices.Contains(stripEnv, "ANTHROPIC_API_KEY") {
		t.Fatalf("expected global ANTHROPIC_API_KEY in stripEnv, got %v", stripEnv)
	}
	envMap := map[string]string{}
	for _, ev := range extraEnv {
		envMap[ev.Key] = ev.Value
	}
	if envMap["ANTHROPIC_BASE_URL"] != "https://claude-proxy.example.com/v1" {
		t.Fatalf("unexpected ANTHROPIC_BASE_URL: %q", envMap["ANTHROPIC_BASE_URL"])
	}
	if envMap["ANTHROPIC_AUTH_TOKEN"] != "tok-custom-secret" {
		t.Fatalf("unexpected ANTHROPIC_AUTH_TOKEN: %q", envMap["ANTHROPIC_AUTH_TOKEN"])
	}
	if envMap["ANTHROPIC_CUSTOM_HEADERS"] != "X-Team: core\nX-Trace-Id: trace-42" {
		t.Fatalf("unexpected ANTHROPIC_CUSTOM_HEADERS: %q", envMap["ANTHROPIC_CUSTOM_HEADERS"])
	}

	// Built-in Claude model leaves custom env untouched.
	effNative, extraNative, stripNative, boundNative := codec.ResolveCustomModelExecution(
		domain.Thread{Runtime: "claude", Model: "claude-opus-4-6"},
		cfg,
		providers,
	)
	if effNative.Model != "claude-opus-4-6" || len(extraNative) != 0 || len(stripNative) != 0 || boundNative != "" {
		t.Fatalf("expected native claude model untouched, got eff=%+v env=%v strip=%v bound=%q", effNative, extraNative, stripNative, boundNative)
	}

	// Magpie provider routes Claude Code via Anthropic root URL (without /v1) and magpie-claude attribution token.
	magpieProviders := []domain.CustomModelProvider{
		(domain.CustomModelProvider{
			ID:      "magpie",
			Name:    "Magpie (Local Gateway)",
			API:     domain.ProviderAPIMagpie,
			BaseURL: "http://127.0.0.1:3425/v1",
			Enabled: true,
			Models: []domain.CustomModelEntry{
				{ID: "deepseek/deepseek-v4-pro", Name: "DeepSeek V4 Pro", Enabled: true, Reasoning: true},
				{ID: "group/daily-coding", Name: "Daily Coding", Enabled: true, Reasoning: true},
			},
		}).Clone(),
	}
	effMagpie, extraMagpie, stripMagpie, boundMagpie := codec.ResolveCustomModelExecution(
		domain.Thread{Runtime: "claude", Model: "magpie/deepseek/deepseek-v4-pro"},
		cfg,
		magpieProviders,
	)
	if effMagpie.Model != "deepseek/deepseek-v4-pro" || boundMagpie != "magpie/deepseek/deepseek-v4-pro" {
		t.Fatalf("unexpected Claude Magpie resolution: eff=%q bound=%q", effMagpie.Model, boundMagpie)
	}
	if !slices.Contains(stripMagpie, "ANTHROPIC_API_KEY") {
		t.Fatalf("expected ANTHROPIC_API_KEY stripped for Claude Magpie execution, got %v", stripMagpie)
	}
	magEnv := map[string]string{}
	for _, ev := range extraMagpie {
		magEnv[ev.Key] = ev.Value
	}
	if magEnv["ANTHROPIC_BASE_URL"] != "http://127.0.0.1:3425" || magEnv["ANTHROPIC_AUTH_TOKEN"] != "magpie-claude" {
		t.Fatalf("unexpected Claude Magpie env: %+v", magEnv)
	}
	if magEnv["ANTHROPIC_DEFAULT_HAIKU_MODEL"] != "deepseek/deepseek-v4-pro" || magEnv["CLAUDE_CODE_SUBAGENT_MODEL"] != "deepseek/deepseek-v4-pro" {
		t.Fatalf("expected Claude tier/subagent fallbacks pointing to custom model, got %+v", magEnv)
	}
	for _, cloudVar := range []string{"CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "ANTHROPIC_MODEL"} {
		if !slices.Contains(stripMagpie, cloudVar) {
			t.Fatalf("expected conflicting switch %q stripped, got %v", cloudVar, stripMagpie)
		}
	}

	// Official api.anthropic.com custom provider uses ANTHROPIC_API_KEY and strips ANTHROPIC_AUTH_TOKEN.
	officialProviders := []domain.CustomModelProvider{
		(domain.CustomModelProvider{
			ID:      "anthropic",
			Name:    "Anthropic Direct",
			API:     domain.ProviderAPIAnthropic,
			BaseURL: "https://api.anthropic.com",
			APIKey:  "sk-ant-direct-key",
			Enabled: true,
			Models:  []domain.CustomModelEntry{{ID: "claude-opus-4-6", Enabled: true}},
		}).Clone(),
	}
	_, offExtra, offStrip, offBound := codec.ResolveCustomModelExecution(
		domain.Thread{Runtime: "claude", Model: "anthropic/claude-opus-4-6"},
		cfg,
		officialProviders,
	)
	offMap := map[string]string{}
	for _, ev := range offExtra {
		offMap[ev.Key] = ev.Value
	}
	if offBound != "anthropic/claude-opus-4-6" || offMap["ANTHROPIC_API_KEY"] != "sk-ant-direct-key" || !slices.Contains(offStrip, "ANTHROPIC_AUTH_TOKEN") {
		t.Fatalf("expected official Anthropic provider to use ANTHROPIC_API_KEY and strip ANTHROPIC_AUTH_TOKEN, got map=%+v strip=%v", offMap, offStrip)
	}

	// OpenCode Go in OAuth mode routes through Kephal's local provider proxy using the proxy token.
	oauthProviders := []domain.CustomModelProvider{
		(domain.CustomModelProvider{
			ID:       "opencode-go",
			Name:     "OpenCode Go",
			API:      domain.ProviderAPIMulti,
			BaseURL:  "https://opencode.ai/inference/go",
			AuthMode: domain.ProviderAuthOAuth,
			Enabled:  true,
			Agents:   []string{"claude"},
			Models:   []domain.CustomModelEntry{{ID: "claude-haiku-5-5", Enabled: true}},
		}).Clone(),
	}
	effOAuth, oauthExtra, oauthStrip, oauthBound := codec.ResolveCustomModelExecutionWithProxy(
		domain.Thread{Runtime: "claude", Model: "opencode-go/claude-haiku-5-5"},
		cfg,
		oauthProviders,
		"http://127.0.0.1:55555",
		"proxy-secret-token",
	)
	oauthMap := map[string]string{}
	for _, ev := range oauthExtra {
		oauthMap[ev.Key] = ev.Value
	}
	if oauthBound != "opencode-go/claude-haiku-5-5" || effOAuth.Model != "claude-haiku-5-5" {
		t.Fatalf("unexpected Claude OAuth bound model: bound=%q eff=%q", oauthBound, effOAuth.Model)
	}
	if oauthMap["ANTHROPIC_BASE_URL"] != "http://127.0.0.1:55555/_kephal/provider/opencode-go/anthropic-messages" ||
		oauthMap["ANTHROPIC_AUTH_TOKEN"] != "proxy-secret-token" ||
		!strings.Contains(oauthMap["ANTHROPIC_CUSTOM_HEADERS"], "X-Kephal-Proxy-Token: proxy-secret-token") ||
		!slices.Contains(oauthStrip, "ANTHROPIC_API_KEY") {
		t.Fatalf("unexpected Claude OpenCode Go OAuth proxy env: map=%+v strip=%v", oauthMap, oauthStrip)
	}
}

func TestNestedSubagentControlRequestAndUnsupportedSubtypeAutoDecline(t *testing.T) {
	dec := (Codec{}).NewDecoder()

	// 1. Nested Claude Task/Agent subagent permission request carries non-empty parent_tool_use_id
	// and MUST NOT be dropped (dropping it previously wedged the entire Claude session forever).
	nestedPerm := json.RawMessage(`{"type":"control_request","request_id":"req-sub-1","parent_tool_use_id":"toolu_parent_task","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls"}}}`)
	ev, err := dec.Decode(nestedPerm)
	if err != nil {
		t.Fatalf("Decode nested control_request failed: %v", err)
	}
	if len(ev.ControlRequests) != 1 || ev.ControlRequests[0].AutoDecline || ev.ControlRequests[0].RequestID != "req-sub-1" || ev.ControlRequests[0].Method != "item/commandExecution/requestApproval" {
		t.Fatalf("expected nested subagent control_request surfaced as approval, got %+v", ev.ControlRequests)
	}

	// 2. Unsupported control_request subtype must emit AutoDecline so streamjson replies immediately instead of hanging CLI.
	unknownCtrl := json.RawMessage(`{"type":"control_request","request_id":"req-mcp-1","request":{"subtype":"mcp_elicit_auth"}}`)
	evUnknown, err := dec.Decode(unknownCtrl)
	if err != nil {
		t.Fatalf("Decode unsupported control_request failed: %v", err)
	}
	if len(evUnknown.ControlRequests) != 1 || !evUnknown.ControlRequests[0].AutoDecline || evUnknown.ControlRequests[0].RequestID != "req-mcp-1" {
		t.Fatalf("expected unsupported control_request subtype to produce AutoDecline response, got %+v", evUnknown.ControlRequests)
	}
}
