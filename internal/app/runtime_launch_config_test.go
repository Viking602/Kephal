package app

import (
	"slices"
	"strings"
	"testing"

	"kephal/internal/domain"
	"kephal/internal/runtime/claude"
	"kephal/internal/runtime/pi"
	"kephal/internal/tern"
)

func setRuntimeConfig(a *App, id string, cfg domain.RuntimeConfig) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.settings.Runtimes == nil {
		a.settings.Runtimes = map[string]domain.RuntimeConfig{}
	}
	a.settings.Runtimes[id] = cfg
}

func containsSeq(args []string, seq ...string) bool {
	for i := 0; i+len(seq) <= len(args); i++ {
		if slices.Equal(args[i:i+len(seq)], seq) {
			return true
		}
	}
	return false
}

func TestCLITabClaudeHonorsRuntimeModeAndExtraArgs(t *testing.T) {
	a := &App{}
	setRuntimeConfig(a, "claude", domain.RuntimeConfig{Mode: domain.ModeFullAccess, ExtraArgs: `--add-dir "/tmp/a b" --verbose`})
	spec, _ := a.buildCLIAgentLaunchSpec("claude", "")
	if !containsSeq(spec.ExtraArgs, "--dangerously-skip-permissions", "--permission-mode", "bypassPermissions") {
		t.Fatalf("full-access claude tab must skip permissions: %v", spec.ExtraArgs)
	}
	if !containsSeq(spec.ExtraArgs, "--add-dir", "/tmp/a b", "--verbose") {
		t.Fatalf("extra_args must be appended (shell-split like the chat path): %v", spec.ExtraArgs)
	}

	// Unset mode defaults to full-access.
	setRuntimeConfig(a, "claude", domain.RuntimeConfig{})
	spec, _ = a.buildCLIAgentLaunchSpec("claude", "")
	if !slices.Contains(spec.ExtraArgs, "--dangerously-skip-permissions") {
		t.Fatalf("default mode must skip permissions: %v", spec.ExtraArgs)
	}

	for _, mode := range []domain.PermissionMode{"plan", domain.ModeApprovalRequired} {
		setRuntimeConfig(a, "claude", domain.RuntimeConfig{Mode: mode})
		spec, _ = a.buildCLIAgentLaunchSpec("claude", "")
		if !containsSeq(spec.ExtraArgs, "--permission-mode", "plan") || slices.Contains(spec.ExtraArgs, "--dangerously-skip-permissions") {
			t.Fatalf("mode %q must map to --permission-mode plan: %v", mode, spec.ExtraArgs)
		}
	}
	setRuntimeConfig(a, "claude", domain.RuntimeConfig{Mode: domain.ModeAutoAcceptEdits})
	spec, _ = a.buildCLIAgentLaunchSpec("claude", "")
	if !containsSeq(spec.ExtraArgs, "--permission-mode", "acceptEdits") {
		t.Fatalf("auto-accept-edits: %v", spec.ExtraArgs)
	}
}

func TestCLITabOtherRuntimesHonorMode(t *testing.T) {
	a := &App{}
	setRuntimeConfig(a, "codex", domain.RuntimeConfig{Mode: domain.ModeFullAccess, ExtraArgs: "--search"})
	setRuntimeConfig(a, "agy", domain.RuntimeConfig{Mode: domain.ModeFullAccess})
	setRuntimeConfig(a, "pi", domain.RuntimeConfig{Mode: domain.ModeAutoAcceptEdits})
	spec, _ := a.buildCLIAgentLaunchSpec("codex", "")
	if !containsSeq(spec.ExtraArgs, "-c", "approval_policy=never", "-c", "sandbox_mode=danger-full-access") || !slices.Contains(spec.ExtraArgs, "--search") {
		t.Fatalf("codex tab: %v", spec.ExtraArgs)
	}
	spec, _ = a.buildCLIAgentLaunchSpec("agy", "")
	if !slices.Contains(spec.ExtraArgs, "--dangerously-skip-permissions") {
		t.Fatalf("agy tab: %v", spec.ExtraArgs)
	}
	spec, _ = a.buildCLIAgentLaunchSpec("pi", "")
	if !slices.Contains(spec.Env, domain.EnvVar{Key: "KEPHAL_PI_PERMISSION_MODE", Value: string(domain.ModeAutoAcceptEdits)}) {
		t.Fatalf("pi tab env: %v", spec.Env)
	}
}

// DAG nodes launch through the normal adapter path with the runtime config, so a
// claude wrapper executable, bypass flags and extra_args all reach the node CLI.
func TestDAGAgentNodeUsesRuntimeExecutableModeAndExtraArgs(t *testing.T) {
	ctx, application, rts := newDAGCaptureApp(t)
	setRuntimeConfig(application, "claude", domain.RuntimeConfig{Executable: "/some/wrapper", Mode: domain.ModeFullAccess, ExtraArgs: "--add-dir /data"})
	setRuntimeConfig(application, "pi", domain.RuntimeConfig{Executable: "/opt/pi", Mode: domain.ModeFullAccess, ExtraArgs: "--no-tools-cache"})
	rw := modelEffortWorkflow(t)
	rw.Nodes[0].Sandbox.Mode = "worktree" // writable node; read-only nodes keep the read-only role
	snap, err := application.dag.StartRun(ctx, dagRunStartSpec{Workflow: rw, Cwd: t.TempDir(), Goal: "fix"})
	if err != nil {
		t.Fatalf("StartRun: %v", err)
	}
	waitDAGRunState(t, ctx, application, snap.Run.ID, tern.RunCompleted)

	cs := rts["claude"].last(t)
	pv := claude.Adapter("claude").Preview(cs.Thread, cs.Config)
	if pv.Error != "" || pv.Executable != "/some/wrapper" {
		t.Fatalf("claude node must launch the configured wrapper: %+v", pv)
	}
	if !containsSeq(pv.Args, "--dangerously-skip-permissions", "--permission-mode", "bypassPermissions") || !containsSeq(pv.Args, "--add-dir", "/data") {
		t.Fatalf("claude node argv: %v", pv.Args)
	}

	// Read-only (blackboard) nodes stay read-only whatever the runtime mode says.
	ps := rts["pi"].last(t)
	if ps.Thread.Role != domain.RoleDAGNodeReadOnly {
		t.Fatalf("pi node role = %q", ps.Thread.Role)
	}
	pp := pi.NewAdapter("pi").Preview(ps.Thread, ps.Config)
	if pp.Executable != "/opt/pi" || !strings.Contains(strings.Join(pp.Args, " "), "--no-tools-cache") {
		t.Fatalf("pi node launch: %+v", pp)
	}
}
