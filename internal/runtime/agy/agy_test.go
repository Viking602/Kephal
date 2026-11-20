package agy

import (
	"bytes"
	"encoding/json"
	"slices"
	"testing"

	"akivli/internal/domain"
)

func TestHeadlessPermissionFailureAndExplicitResume(t *testing.T) {
	codec := Codec{}
	args := codec.Args(domain.Thread{ProviderID: "existing-conversation"})
	if !slices.Equal(args[len(args)-2:], []string{"--conversation", "existing-conversation"}) {
		t.Fatalf("conversation was not explicitly resumed: %v", args)
	}
	step := json.RawMessage(`{"event":"step_update","step_update":{"conversation_id":"existing-conversation","step_index":4,"step_type":"tool","tool_name":"write_to_file","state":"DONE","tool_info":{"error":{"message":"permission denied"}}}}`)
	got, err := codec.Decode(step)
	if err != nil || !got.Denied || got.SessionID != "existing-conversation" || len(got.Updates) != 1 || got.Updates[0].Status != "failed" {
		t.Fatalf("permission denial was not mapped: %+v, %v", got, err)
	}
	result := json.RawMessage(`{"event":"result","result":{"conversation_id":"existing-conversation","status":"SUCCESS","response":"Finished.","usage":{"total_tokens":27}}}`)
	got, err = codec.Decode(result)
	if err != nil || got.Result == nil || got.Result.State != domain.Completed || len(got.Updates) != 2 {
		t.Fatalf("result was not mapped: %+v, %v", got, err)
	}
}

func TestLaunchModesBypassAndAuto(t *testing.T) {
	codec := Codec{}

	bypassArgs, err := codec.ArgsFor(
		domain.Thread{ProviderID: "conv-1"},
		domain.RuntimeConfig{Mode: domain.ModeBypass, Model: "gemini-3-pro", Effort: domain.EffortHigh, ExtraArgs: "--sandbox"},
	)
	if err != nil {
		t.Fatal(err)
	}
	if !slices.Contains(bypassArgs, "--dangerously-skip-permissions") {
		t.Fatalf("missing --dangerously-skip-permissions: %v", bypassArgs)
	}
	if !slices.Contains(bypassArgs, "gemini-3-pro") || !slices.Contains(bypassArgs, "--sandbox") {
		t.Fatalf("missing model or extra args: %v", bypassArgs)
	}
	effIdx := slices.Index(bypassArgs, "--effort")
	if effIdx < 0 || bypassArgs[effIdx+1] != "high" {
		t.Fatalf("expected --effort high: %v", bypassArgs)
	}

	autoArgs, err := codec.ArgsFor(domain.Thread{PermissionMode: domain.ModeAuto}, domain.RuntimeConfig{})
	if err != nil {
		t.Fatal(err)
	}
	mi := slices.Index(autoArgs, "--mode")
	if mi < 0 || autoArgs[mi+1] != "auto" {
		t.Fatalf("expected --mode auto: %v", autoArgs)
	}

	editsArgs, err := codec.ArgsFor(domain.Thread{PermissionMode: domain.ModeAutoAcceptEdits}, domain.RuntimeConfig{})
	if err != nil {
		t.Fatal(err)
	}
	mi = slices.Index(editsArgs, "--mode")
	if mi < 0 || editsArgs[mi+1] != "accept-edits" {
		t.Fatalf("expected --mode accept-edits: %v", editsArgs)
	}

	supArgs, err := codec.ArgsFor(domain.Thread{PermissionMode: domain.ModeApprovalRequired}, domain.RuntimeConfig{})
	if err != nil {
		t.Fatal(err)
	}
	if slices.Contains(supArgs, "--dangerously-skip-permissions") || slices.Contains(supArgs, "--mode") {
		t.Fatalf("supervised mode should use CLI default flags: %v", supArgs)
	}
}

func TestParseModelsOutput(t *testing.T) {
	raw := "\r⠋ Fetching available models...\rgemini-4-neon-high\tGemini 4 Neon (High)\n" +
		"gemini-4-neon-xhigh\tGemini 4 Neon (XHigh)\n" +
		"gemini-4-neon-medium\tGemini 4 Neon (Medium)\n" +
		"gemini-4-neon-low\tGemini 4 Neon (Low)\n" +
		"gemini-4-carbon-medium\tGemini 4 Carbon (Medium)\n" +
		"gemini-4-carbon-high\tGemini 4 Carbon (High)\n" +
		"gemini-4-carbon-low\tGemini 4 Carbon (Low)\n" +
		"gemini-pro-orchestrator-neon   Orchestrator (Neon)\n" +
		"claude-opus-5-5-low\tClaude Opus 5.5 (Low)\n" +
		"claude-opus-5-5-medium\tClaude Opus 5.5 (Medium)\n" +
		"claude-opus-5-5-high\tClaude Opus 5.5 (High)\n" +
		"gpt-oss-120b-medium\tGPT-OSS 120B (Medium)\n"

	models := ParseModelsOutput(raw)
	if len(models) != 5 {
		t.Fatalf("expected 5 grouped models, got %d: %+v", len(models), models)
	}
	if models[0].ID != "gemini-4-neon" || models[0].Name != "Gemini 4 Neon" || !models[0].IsDefault || models[0].DefaultEffort != domain.EffortHigh {
		t.Fatalf("unexpected neon entry: %+v", models[0])
	}
	wantNeonEfforts := []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh}
	if !slices.Equal(models[0].Efforts, wantNeonEfforts) {
		t.Fatalf("unexpected neon efforts: got %v want %v", models[0].Efforts, wantNeonEfforts)
	}
	if models[1].ID != "gemini-4-carbon" || len(models[1].Efforts) != 3 {
		t.Fatalf("unexpected carbon entry: %+v", models[1])
	}
	if models[2].ID != "gemini-pro-orchestrator-neon" || models[2].Name != "Orchestrator (Neon)" || len(models[2].Efforts) != 0 {
		t.Fatalf("unexpected orchestrator entry: %+v", models[2])
	}
	if models[3].ID != "claude-opus-5-5" || models[3].Name != "Claude Opus 5.5" || len(models[3].Efforts) != 3 {
		t.Fatalf("unexpected claude-opus entry: %+v", models[3])
	}
	// Single-variant model stays unstripped
	if models[4].ID != "gpt-oss-120b-medium" || models[4].Name != "GPT-OSS 120B (Medium)" || len(models[4].Efforts) != 0 {
		t.Fatalf("unexpected single-variant entry: %+v", models[4])
	}
}

func TestAGYInputWithAttachmentsIncludesSavedPath(t *testing.T) {
	payload := (Codec{}).InputWithAttachments("", []domain.Attachment{
		{ID: "a1", Name: "ui.png", Path: "/tmp/ui.png", MIMEType: "image/png"},
	})
	raw, err := json.Marshal(payload)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(raw, []byte(`/tmp/ui.png`)) || !bytes.Contains(raw, []byte(`Attached image`)) {
		t.Fatalf("expected AGY input to carry saved image path, got %s", string(raw))
	}
}
