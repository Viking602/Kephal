package claude

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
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
			"request_id": "akivli-probe",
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
	imgPath := filepath.Join(t.TempDir(), "shot.png")
	if err := os.WriteFile(imgPath, []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'}, 0o600); err != nil {
		t.Fatal(err)
	}
	payload := (Codec{}).InputWithAttachments("检查一下UI", []domain.Attachment{
		{ID: "a1", Name: "shot.png", Path: imgPath, MIMEType: "image/png"},
	})
	raw, err := json.Marshal(payload)
	if err != nil {
		t.Fatal(err)
	}
	s := string(raw)
	if !strings.Contains(s, `"type":"image"`) || !strings.Contains(s, `"type":"base64"`) || !strings.Contains(s, `"media_type":"image/png"`) || !strings.Contains(s, "检查一下UI") {
		t.Fatalf("unexpected claude multimodal payload: %s", s)
	}
}
