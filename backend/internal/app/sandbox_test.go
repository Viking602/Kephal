package app

import (
	"context"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
	"kephal/internal/sandbox"
	"kephal/internal/tern"
)

// fakeJail installs an executable that records its argv and then execs the
// command after "--", standing in for bwrap so launch-path tests do not depend
// on namespaces.
func fakeJail(t *testing.T) (path, log string) {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("posix shell wrapper")
	}
	dir := t.TempDir()
	path = filepath.Join(dir, "fake-bwrap")
	log = filepath.Join(dir, "argv.log")
	script := "#!/bin/sh\nprintf '%s\\n' \"$@\" > '" + log + "'\nwhile [ \"$#\" -gt 0 ] && [ \"$1\" != \"--\" ]; do shift; done\nshift\nexec \"$@\"\n"
	if err := os.WriteFile(path, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	return path, log
}

func setSandbox(a *App, cfg domain.SandboxConfig) {
	a.mu.Lock()
	a.settings.Sandbox = domain.NormalizeSandboxConfig(cfg)
	a.mu.Unlock()
}

func bwrapCfg(jail string) domain.SandboxConfig {
	return domain.SandboxConfig{Backend: domain.SandboxBwrap, Paths: map[string]string{domain.SandboxBwrap: jail}}
}

func mountAccess(p *sandbox.Policy, path string) string {
	for _, m := range p.Mounts {
		if m.Path == path {
			return m.Access
		}
	}
	return ""
}

func TestSandboxAppliedToAgentSpecOnlyWhenSelected(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("bwrap backend is Linux-only")
	}
	_, application, _ := newDAGCaptureApp(t)
	jail, _ := fakeJail(t)
	wt := t.TempDir()
	mk := func(role, rt string) agent.Spec {
		return agent.Spec{
			Thread: domain.Thread{ID: "t1", Runtime: rt, Worktree: wt, Role: role},
			Run:    domain.Run{ID: "r1", Kind: "agent"},
		}
	}

	spec := mk("", "claude")
	application.applySandboxToSpec(&spec)
	if spec.Sandbox != nil {
		t.Fatal("default backend None must not sandbox")
	}

	setSandbox(application, bwrapCfg(jail))
	for _, role := range []string{"", "subagent", "subagent-readonly"} {
		spec = mk(role, "codex")
		application.applySandboxToSpec(&spec)
		if spec.Sandbox == nil || spec.Sandbox.Backend != domain.SandboxBwrap || spec.Sandbox.Exe != jail {
			t.Fatalf("role %q: expected bwrap policy, got %+v", role, spec.Sandbox)
		}
		env := envMap(spec.Config.Env)
		if env[sandbox.BackendEnv] != "bwrap" || env[sandbox.SignatureEnv] == "" {
			t.Fatalf("sandbox identity must reach the runtime env (launch signature): %v", env)
		}
		wantAccess := "rw"
		if role == "subagent-readonly" {
			wantAccess = "ro"
		}
		if got := mountAccess(spec.Sandbox, wt); got != wantAccess {
			t.Fatalf("role %q: project access %q want %q", role, got, wantAccess)
		}
	}

	spec = mk("title", "claude")
	application.applySandboxToSpec(&spec)
	if spec.Sandbox != nil {
		t.Fatal("tool-less title generation stays on host")
	}
	spec = mk("", "dim")
	application.applySandboxToSpec(&spec)
	if spec.Sandbox != nil {
		t.Fatal("dim's shared daemon cannot be sandboxed per session")
	}

	// Per-project override wins over the global backend.
	cfg := bwrapCfg(jail)
	cfg.Projects = map[string]domain.SandboxProjectOverride{wt: {Backend: domain.SandboxNone}}
	setSandbox(application, cfg)
	spec = mk("", "claude")
	application.applySandboxToSpec(&spec)
	if spec.Sandbox != nil {
		t.Fatal("project override None must disable the sandbox for that project")
	}
	cfg.Projects = map[string]domain.SandboxProjectOverride{wt: {ProjectRead: true}}
	setSandbox(application, cfg)
	spec = mk("", "claude")
	application.applySandboxToSpec(&spec)
	if spec.Sandbox == nil || mountAccess(spec.Sandbox, wt) != "ro" {
		t.Fatal("project override project_read must mount the project read-only")
	}

	// A backend that disappeared fails closed at launch.
	setSandbox(application, domain.SandboxConfig{Backend: domain.SandboxBwrap, Paths: map[string]string{"bwrap": filepath.Join(t.TempDir(), "gone")}})
	spec = mk("", "claude")
	application.applySandboxToSpec(&spec)
	if spec.Sandbox == nil || spec.Sandbox.Err == "" {
		t.Fatalf("missing backend must yield a failing policy, got %+v", spec.Sandbox)
	}
	if _, err := spec.Sandbox.Wrap(sandbox.Command{Path: "claude"}); err == nil {
		t.Fatal("failing policy must refuse to launch")
	}
}

func TestSandboxWrapsInteractiveCLITab(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("bwrap backend is Linux-only")
	}
	_, application, _ := newDAGCaptureApp(t)
	jail, _ := fakeJail(t)
	cwd := t.TempDir()

	spec, _ := application.buildCLIAgentLaunchSpec("claude", cwd)
	if spec == nil || len(spec.Wrapper) != 0 {
		t.Fatalf("None backend must not wrap CLI tabs: %+v", spec)
	}
	setSandbox(application, bwrapCfg(jail))
	spec, _ = application.buildCLIAgentLaunchSpec("claude", cwd)
	if spec == nil || len(spec.Wrapper) == 0 || spec.Wrapper[0] != jail || spec.Wrapper[len(spec.Wrapper)-1] != "--" {
		t.Fatalf("CLI agent must be wrapped: %+v", spec)
	}
	if slices.Contains(spec.Wrapper, "--new-session") {
		t.Fatal("interactive tabs must keep their controlling TTY (no --new-session)")
	}
	cmd := tern.BuildAgentCommandWithSpec("claude", "", "", domain.CLITerminalConfig{Shell: domain.CLIShellSh}, spec)
	script := strings.Join(cmd, " ")
	if !strings.Contains(script, jail) || strings.Index(script, jail) > strings.LastIndex(script, "claude") {
		t.Fatalf("launch script must run the agent through the sandbox wrapper:\n%s", script)
	}
	if !slices.ContainsFunc(spec.Env, func(kv domain.EnvVar) bool { return kv.Key == sandbox.BackendEnv && kv.Value == "bwrap" }) {
		t.Fatalf("CLI env must carry KEPHAL_SANDBOX: %v", spec.Env)
	}
}

func TestDAGShellNodeRunsInsideSandbox(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("bwrap backend is Linux-only")
	}
	_, application, _ := newDAGCaptureApp(t)
	jail, log := fakeJail(t)
	dir := t.TempDir()
	attempt := nodeAttemptSpec{
		DAGRunID: "dag-sb",
		Node: tern.ResolvedNode{ID: "n1", Runner: "shell", RunnerKind: "exec", Outputs: []string{"done"},
			Prompt:  "echo hi > out.txt",
			Sandbox: tern.NodeSandbox{Mode: "worktree", Mounts: []tern.NodeMount{{Path: "secret", Access: "deny"}}}},
		Cwd:        dir,
		RunDir:     filepath.Join(dir, "run"),
		AttemptDir: filepath.Join(dir, "run", "a"),
	}
	_ = os.MkdirAll(filepath.Join(dir, "secret"), 0o755)
	runner := &dagShellRunner{engine: application.dag}

	if _, _, _, err := runner.Run(context.Background(), attempt); err != nil {
		t.Fatalf("host shell node: %v", err)
	}
	if _, err := os.Stat(log); err == nil {
		t.Fatal("None backend must not wrap shell nodes")
	}

	setSandbox(application, bwrapCfg(jail))
	if _, _, _, err := runner.Run(context.Background(), attempt); err != nil {
		t.Fatalf("sandboxed shell node: %v", err)
	}
	raw, err := os.ReadFile(log)
	if err != nil {
		t.Fatal("shell node must launch through the sandbox wrapper")
	}
	argv := string(raw)
	for _, want := range []string{"--ro-bind\n/\n/", "--bind-try\n" + dir + "\n", "--perms\n0000\n--tmpfs\n" + filepath.Join(dir, "secret"), "--chdir\n" + dir} {
		if !strings.Contains(argv, want) {
			t.Fatalf("wrapper argv lacks %q:\n%s", want, argv)
		}
	}
	if b, _ := os.ReadFile(filepath.Join(dir, "out.txt")); strings.TrimSpace(string(b)) != "hi" {
		t.Fatal("wrapped command must still run")
	}

	// Plugin argv form is wrapped too.
	_ = os.Remove(log)
	attempt.Node.Prompt = ""
	attempt.Node.Command = []string{"/bin/sh", "-c", "exit 0"}
	if _, _, _, err := runner.Run(context.Background(), attempt); err != nil {
		t.Fatalf("argv shell node: %v", err)
	}
	if _, err := os.Stat(log); err != nil {
		t.Fatal("argv shell node must launch through the sandbox wrapper")
	}
}

func TestDAGAgentNodeSandboxFollowsNodeConfig(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("bwrap backend is Linux-only")
	}
	ctx, application, rts := newDAGCaptureApp(t)
	jail, _ := fakeJail(t)
	setSandbox(application, bwrapCfg(jail))
	cwd := t.TempDir()
	_ = os.MkdirAll(filepath.Join(cwd, "secrets"), 0o755)
	wf := tern.DAGWorkflow{
		ID: "sb_flow", Name: "sb",
		Nodes: []tern.DAGNode{{ID: "rev", Title: "review", Kind: "agent", Runner: "claude", Outputs: []string{"done"},
			SandboxCfg: &tern.NodeSandbox{Mode: "readonly", GPU: true, Mounts: []tern.NodeMount{{Path: "secrets", Access: "deny"}}}}},
	}
	rw, err := tern.ResolveWorkflow(wf, nil)
	if err != nil {
		t.Fatal(err)
	}
	snap, err := application.dag.StartRun(ctx, dagRunStartSpec{Workflow: rw, Cwd: cwd, Goal: "review"})
	if err != nil {
		t.Fatal(err)
	}
	done := waitDAGRunState(t, ctx, application, snap.Run.ID, tern.RunCompleted)
	spec := rts["claude"].last(t)
	if spec.Sandbox == nil {
		t.Fatal("DAG agent node must be sandboxed when a backend is selected")
	}
	if got := mountAccess(spec.Sandbox, cwd); got != "ro" {
		t.Fatalf("readonly node must mount the project ro, got %q", got)
	}
	if got := mountAccess(spec.Sandbox, filepath.Join(cwd, "secrets")); got != "deny" {
		t.Fatalf("deny mount must be masked, got %q", got)
	}
	if got := mountAccess(spec.Sandbox, done.Run.RunDir); got != "rw" {
		t.Fatalf("run dir must stay writable for artifacts, got %q (%v)", got, spec.Sandbox.Mounts)
	}
	if !spec.Sandbox.GPU {
		t.Fatal("node gpu must request device passthrough")
	}
	res := application.enrichDAGSnapshot(ctx, done, nil, false)
	if res.Isolation != "sandboxed:bwrap" || len(res.Warnings) != 0 {
		t.Fatalf("isolation = %q warnings=%v", res.Isolation, res.Warnings)
	}
}

func TestDAGDegradedIsolationWarning(t *testing.T) {
	_, application, _ := newDAGCaptureApp(t)
	wf := tern.ResolvedWorkflow{Nodes: []tern.ResolvedNode{{ID: "c", RunnerKind: "exec", Sandbox: tern.NodeSandbox{Mode: "container"}}}}
	state, warns := application.dagIsolation(wf, t.TempDir())
	if state != "degraded" || len(warns) != 1 || !strings.Contains(warns[0], "executed on host") {
		t.Fatalf("None backend + container node must stay degraded: %q %v", state, warns)
	}
	setSandbox(application, domain.SandboxConfig{Backend: domain.SandboxBwrap})
	if state, warns = application.dagIsolation(wf, t.TempDir()); state != "sandboxed:bwrap" || len(warns) != 0 {
		t.Fatalf("container node under bwrap = %q %v", state, warns)
	}
	setSandbox(application, domain.SandboxConfig{Backend: domain.SandboxLandlock})
	wf.Nodes[0].Sandbox = tern.NodeSandbox{Mode: "worktree", Mounts: []tern.NodeMount{{Path: ".env", Access: "deny"}}}
	if state, _ = application.dagIsolation(wf, t.TempDir()); state != "degraded" {
		t.Fatalf("Landlock cannot enforce deny: %q", state)
	}
	setSandbox(application, domain.SandboxConfig{})
	if state, _ = application.dagIsolation(tern.ResolvedWorkflow{Nodes: []tern.ResolvedNode{{ID: "plain"}}}, ""); state != "standard" {
		t.Fatalf("plain workflow on host = %q", state)
	}
}

func TestSandboxSettingsSurviveGenericSettingsSave(t *testing.T) {
	_, application, _ := newDAGCaptureApp(t)
	setSandbox(application, domain.SandboxConfig{Backend: domain.SandboxBwrap, SSHAgent: true})
	stale := application.runtimeSettings()
	stale.Sandbox = domain.SandboxConfig{}
	if _, err := application.saveSettings(stale); err != nil {
		t.Fatal(err)
	}
	if got := application.runtimeSettings().Sandbox; got.Backend != domain.SandboxBwrap || !got.SSHAgent {
		t.Fatalf("generic settings save must not reset the sandbox: %+v", got)
	}
}

func TestSandboxTestButtonWithRealBwrap(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("linux only")
	}
	if sandbox.ResolveBackendPath(domain.SandboxBwrap, domain.SandboxConfig{}) == "" {
		t.Skip("bwrap not installed")
	}
	_, application, _ := newDAGCaptureApp(t)
	res := application.testSandbox(context.Background(), domain.SandboxConfig{Backend: domain.SandboxBwrap})
	if !res.OK {
		t.Fatalf("sandbox test failed: %+v", res)
	}
	if !slices.Contains(res.Checks, "system: read-only") || !slices.Contains(res.Checks, "project: writable") {
		t.Fatalf("checks = %v", res.Checks)
	}
}
