package app

import (
	"context"
	"encoding/json"
	"os/exec"
	"strings"
	"testing"
	"time"

	"akivli/internal/domain"
	"akivli/internal/ipc"
	agent "akivli/internal/runtime"
	"akivli/internal/store"
)

func TestRuntimeSettingsAndThreadPermissionModes(t *testing.T) {
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("Git is required")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	root := t.TempDir()
	db, err := store.Open(ctx, root)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	a, err := New(ctx, root, db, map[string]agent.Adapter{
		"codex": scriptedRuntime{}, "claude": scriptedRuntime{}, "agy": scriptedRuntime{},
	}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { cancel(); a.Wait() }()

	call := func(method, cmdID string, in, out any) error {
		var b []byte
		if in != nil {
			var err error
			b, err = json.Marshal(in)
			if err != nil {
				t.Fatal(err)
			}
		}
		res, err := a.Handle(ctx, ipc.Request{Method: method, CommandID: cmdID, Params: b})
		if err != nil {
			return err
		}
		if out != nil {
			raw, err := json.Marshal(res)
			if err != nil {
				t.Fatal(err)
			}
			return json.Unmarshal(raw, out)
		}
		return nil
	}

	// Default settings.get returns clean full-access defaults (T3 Code & Synara convention) and command previews
	var state SettingsState
	if err := call("settings.get", "", nil, &state); err != nil {
		t.Fatalf("settings.get: %v", err)
	}
	if state.Settings.ConfigFor("codex").Mode != domain.ModeFullAccess || state.DataDir != root {
		t.Fatalf("unexpected initial settings: %+v", state)
	}
	if !strings.Contains(state.Previews["claude"].CommandLine, "--dangerously-skip-permissions") {
		t.Fatalf("unexpected default claude preview: %+v", state.Previews["claude"])
	}

	// Save explicit permission modes (including legacy "bypass" / "default" alias normalization)
	updated := domain.DefaultRuntimeSettings()
	updated.Runtimes["codex"] = domain.RuntimeConfig{Mode: domain.ModeFullAccess, Model: "gpt-5.3-codex"}
	updated.Runtimes["claude"] = domain.RuntimeConfig{Mode: domain.PermissionMode("bypass"), ExtraArgs: "--max-budget-usd 5"}
	updated.Runtimes["agy"] = domain.RuntimeConfig{Mode: domain.ModeAutoAcceptEdits}
	if err := call("settings.save", "save-settings-1", updated, &state); err != nil {
		t.Fatalf("settings.save: %v", err)
	}
	if !strings.Contains(state.Previews["codex"].CommandLine, "approval_policy=never") {
		t.Fatalf("codex preview missing full-access: %+v", state.Previews["codex"])
	}
	if !strings.Contains(state.Previews["claude"].CommandLine, "--dangerously-skip-permissions") {
		t.Fatalf("claude preview missing full-access: %+v", state.Previews["claude"])
	}
	if !strings.Contains(state.Previews["agy"].CommandLine, "--mode accept-edits") {
		t.Fatalf("agy preview missing accept-edits: %+v", state.Previews["agy"])
	}

	// Invalid extra args must fail validation
	bad := updated.Clone()
	bad.Runtimes["codex"] = domain.RuntimeConfig{Mode: domain.ModeBypass, ExtraArgs: `--flag "unclosed`}
	if err := call("settings.save", "save-settings-bad", bad, nil); err == nil {
		t.Fatal("expected error for unclosed quotes in extra args")
	}

	// Reload from disk verifies persistence
	reloaded, err := LoadRuntimeSettings(root)
	if err != nil {
		t.Fatal(err)
	}
	if reloaded.ConfigFor("claude").Mode != domain.ModeBypass || reloaded.ConfigFor("codex").Model != "gpt-5.3-codex" {
		t.Fatalf("persisted settings mismatch: %+v", reloaded)
	}

	// New thread inherits runtime default bypass mode, and thread.mode can switch it
	repo := createGitProject(t, root, "demo")
	var proj domain.Project
	if err := call("project.import", "imp-demo-1", ProjectParams{Path: repo}, &proj); err != nil {
		t.Fatal(err)
	}
	var thr domain.Thread
	if err := call("thread.create", "thr-demo-1", CreateParams{ProjectID: proj.ID, Runtime: "claude"}, &thr); err != nil {
		t.Fatal(err)
	}
	if thr.PermissionMode != domain.ModeBypass {
		t.Fatalf("thread did not inherit bypass default: %+v", thr)
	}
	if err := call("thread.mode", "mode-demo-1", ThreadModeParams{ThreadID: thr.ID, PermissionMode: domain.ModeAuto}, &thr); err != nil {
		t.Fatalf("thread.mode: %v", err)
	}
	if thr.PermissionMode != domain.ModeAuto {
		t.Fatalf("thread.mode did not update permission mode: %+v", thr)
	}
	newModel := "claude-opus-4-6"
	newEffort := domain.EffortMax
	newTier := domain.TierUltrafast
	if err := call("thread.config", "cfg-demo-1", ThreadConfigParams{ThreadID: thr.ID, Model: &newModel, Effort: &newEffort, ServiceTier: &newTier}, &thr); err != nil {
		t.Fatalf("thread.config: %v", err)
	}
	if thr.Model != "claude-opus-4-6" || thr.Effort != domain.EffortMax || thr.ServiceTier != domain.TierUltrafast {
		t.Fatalf("thread.config did not update model/effort/tier: %+v", thr)
	}
}
