package claude

import (
	"bytes"
	"encoding/json"
	"slices"
	"testing"

	"akivli/internal/domain"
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

	// Auto mode
	autoArgs, err := codec.ArgsFor(domain.Thread{PermissionMode: domain.ModeAuto}, domain.RuntimeConfig{})
	if err != nil {
		t.Fatal(err)
	}
	pm = slices.Index(autoArgs, "--permission-mode")
	if pm < 0 || autoArgs[pm+1] != "acceptEdits" {
		t.Fatalf("expected acceptEdits mode: %v", autoArgs)
	}
}
