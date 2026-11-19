package agy

import (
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
}
