package app

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
)

func TestCodexServiceTierOnCreateAndResume(t *testing.T) {
	started := make(chan agent.Spec, 1)
	rt := &fakeSubagentWorkerRuntime{name: "Codex", onStart: started, models: []domain.ModelInfo{{
		ID: "gpt-6.2-astra", DefaultServiceTier: domain.TierStandard,
		ServiceTiers: []domain.ServiceTierOption{{Tier: domain.TierStandard}, {Tier: domain.TierFast}},
	}}}
	a, dir, call, cleanup := setupSubagentTestApp(t, &fakeSubagentParentRuntime{release: make(chan struct{})}, rt, nil)
	defer cleanup()
	settings := a.runtimeSettings()
	cfg := domain.RuntimeConfig{Model: "gpt-6.2-astra", ServiceTier: domain.TierUltrafast}
	settings.Runtimes["codex"] = cfg
	settings.TitleGenerator.Disabled = true
	if err := call("settings.save", "tier-settings", settings, nil); err != nil {
		t.Fatal(err)
	}
	a.probeOne(t.Context(), "codex", rt, cfg, true)
	var project domain.Project
	if err := call("project.import", "tier-project", ProjectParams{Path: dir}, &project); err != nil {
		t.Fatal(err)
	}
	var th domain.Thread
	if err := call("thread.create", "tier-create", CreateParams{ProjectID: project.ID, Runtime: "codex"}, &th); err != nil {
		t.Fatal(err)
	}
	if th.ServiceTier != domain.TierStandard {
		t.Fatalf("created thread with tier %q, want standard", th.ServiceTier)
	}

	// Older versions stored the runtime preference even when the picker displayed Standard.
	th.ID, th.ProviderID, th.ServiceTier = "old-thread", "old-codex-session", domain.TierUltrafast
	if _, err := a.db.Command(t.Context(), "old-record", "fixture", func(c *store.Command) (any, error) {
		return c.CreateThread(th)
	}); err != nil {
		t.Fatal(err)
	}
	if err := call("run.send", "tier-resume", TextParams{ThreadID: th.ID, Text: "continue"}, nil); err != nil {
		t.Fatal(err)
	}
	select {
	case spec := <-started:
		preview := PreviewRuntime("codex", spec.Thread, spec.Config)
		rpcTier, present := preview.RPCParams["serviceTier"]
		if preview.Error != "" || preview.RPCParams["threadId"] != th.ProviderID || !present || rpcTier != nil ||
			strings.Contains(preview.CommandLine, "service_tier=ultrafast") {
			t.Fatalf("unexpected Codex resume arguments: %+v", preview)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for the resumed run")
	}
}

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

	// Default settings.get returns clean full-access defaults and command previews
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
	if !strings.Contains(state.Previews["agy"].CommandLine, "acp") || state.Previews["agy"].RPCParams["mode"] != "accept-edits" {
		t.Fatalf("agy preview missing ACP accept-edits: %+v", state.Previews["agy"])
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

	codexRuntime, codexModel := "codex", "gpt-6.2-sol"
	a.probeMu.Lock()
	a.probeCache[codexRuntime] = cachedProbe{
		configHash: probeConfigHash(codexRuntime, updated.ConfigFor(codexRuntime)),
		info: agent.Info{Available: true, Models: []domain.ModelInfo{
			{ID: codexModel, ContextWindow: &domain.ContextWindowInfo{Default: 500_000, Max: 872_000}},
		}},
	}
	a.probeMu.Unlock()

	choice := domain.ContextWindowSelection{Model: codexModel, Tokens: 272_000}
	windowParams := ThreadConfigParams{ThreadID: thr.ID, ContextWindow: &choice}
	if err := call("thread.config", "cfg-window-other-runtime", windowParams, nil); !errors.Is(err, domain.ErrConflict) {
		t.Fatalf("Claude session must reject Codex window settings, got %v", err)
	}
	if err := call("thread.config", "cfg-window-codex", ThreadConfigParams{ThreadID: thr.ID, Runtime: &codexRuntime, Model: &codexModel}, &thr); err != nil {
		t.Fatal(err)
	}
	choice.Tokens = 1_000_000
	if err := call("thread.config", "cfg-window-over-cap", windowParams, nil); !errors.Is(err, domain.ErrInvalid) {
		t.Fatalf("unsupported 1M window should be rejected, got %v", err)
	}
	choice.Tokens = 272_000
	if err := call("thread.config", "cfg-window-supported", windowParams, &thr); err != nil {
		t.Fatal(err)
	}
	persisted, err := db.Thread(thr.ID)
	if err != nil || persisted.ContextWindow != choice.Tokens || persisted.ContextWindowSeq != thr.ContextWindowSeq || persisted.ContextWindowSeq == 0 {
		t.Fatalf("session window was not persisted: %+v, %v", persisted, err)
	}

	otherModel := "gpt-6.2-astra"
	var switched domain.Thread
	if err := call("thread.config", "cfg-window-switch-model", ThreadConfigParams{ThreadID: thr.ID, Model: &otherModel}, &switched); err != nil {
		t.Fatal(err)
	}
	if switched.ContextWindow != 0 || switched.ContextWindowSeq <= persisted.ContextWindowSeq {
		t.Fatalf("model switch kept the previous window: %+v", switched)
	}
	if err := call("thread.config", "cfg-window-stale", windowParams, nil); !errors.Is(err, domain.ErrConflict) {
		t.Fatalf("stale model choice should be rejected, got %v", err)
	}
}

func TestCodexSharingAlwaysEnabledOnLoadAndValidate(t *testing.T) {
	dir := t.TempDir()
	raw := []byte(`{"bridge_codex_to_pi": false}`)
	if err := os.WriteFile(filepath.Join(dir, settingsFileName), raw, 0o600); err != nil {
		t.Fatal(err)
	}
	loaded, err := LoadRuntimeSettings(dir)
	if err != nil {
		t.Fatalf("LoadRuntimeSettings: %v", err)
	}
	if !loaded.IsCodexPiBridgeEnabled() {
		t.Fatalf("expected LoadRuntimeSettings to enable Codex sharing by default even for legacy false settings")
	}
	off := false
	in := domain.DefaultRuntimeSettings()
	in.BridgeCodexToPi = &off
	clean, err := ValidateRuntimeSettings(in)
	if err != nil {
		t.Fatalf("ValidateRuntimeSettings: %v", err)
	}
	if !clean.IsCodexPiBridgeEnabled() {
		t.Fatalf("expected ValidateRuntimeSettings to keep Codex sharing enabled by default")
	}
}

func TestNotificationSettingsPersistenceAndDAGNotifierGate(t *testing.T) {
	dir := t.TempDir()

	// Default zero-value config enables all desktop notification categories and sound.
	def := domain.DefaultRuntimeSettings()
	if !def.Notifications.IsEnabled() ||
		!def.Notifications.AllowsCompleted() ||
		!def.Notifications.AllowsWaitingInput() ||
		!def.Notifications.AllowsError() ||
		!def.Notifications.IsSoundEnabled() {
		t.Fatalf("expected default notification config fully enabled: %+v", def.Notifications)
	}

	// Save custom per-event notification preferences and verify round-trip load + Clone().
	custom := def.Clone()
	custom.Notifications = domain.NotificationConfig{
		DisableCompleted:    true,
		DisableWaitingInput: false,
		DisableError:        true,
		MuteSound:           true,
	}
	if err := SaveRuntimeSettings(dir, custom); err != nil {
		t.Fatalf("SaveRuntimeSettings: %v", err)
	}
	loaded, err := LoadRuntimeSettings(dir)
	if err != nil {
		t.Fatalf("LoadRuntimeSettings: %v", err)
	}
	if !loaded.Notifications.IsEnabled() ||
		loaded.Notifications.AllowsCompleted() ||
		!loaded.Notifications.AllowsWaitingInput() ||
		loaded.Notifications.AllowsError() ||
		loaded.Notifications.IsSoundEnabled() {
		t.Fatalf("unexpected loaded NotificationConfig: %+v", loaded.Notifications)
	}
	cloned := loaded.Clone()
	if cloned.Notifications != loaded.Notifications {
		t.Fatalf("Clone() dropped NotificationConfig: got %+v want %+v", cloned.Notifications, loaded.Notifications)
	}

	// Master DisableAll disables every event category regardless of individual flags.
	disabledAll := domain.NotificationConfig{DisableAll: true}
	if disabledAll.IsEnabled() || disabledAll.AllowsCompleted() || disabledAll.AllowsWaitingInput() || disabledAll.AllowsError() {
		t.Fatalf("expected DisableAll to suppress all event categories: %+v", disabledAll)
	}

	// osDAGHumanNotifier respects shouldNotify gate without calling OS notification tools.
	n := osDAGHumanNotifier{shouldNotify: func() bool { return false }}
	if err := n.NotifyHumanGate(context.Background(), dagHumanGateNotice{WorkflowID: "wf-1", NodeID: "n1"}); err != nil {
		t.Fatalf("expected suppressed osDAGHumanNotifier to return nil, got %v", err)
	}
}
