package app

import (
	"context"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
	"kephal/internal/runtime/pi"
	"kephal/internal/store"
	"kephal/internal/tern"
)

var dagIdentityKeys = []string{
	"KEPHAL_DAG_RUN_ID", "KEPHAL_DAG_FLOW_ID", "KEPHAL_DAG_NODE_ID", "KEPHAL_DAG_ATTEMPT",
	"KEPHAL_DAG_ITERATION", "KEPHAL_DAG_EXTRA_JSON", "KEPHAL_RUN_DIR", "KEPHAL_ARTIFACTS_DIR",
}

func envMap(env []domain.EnvVar) map[string]string {
	out := make(map[string]string, len(env))
	for _, kv := range env {
		out[kv.Key] = kv.Value
	}
	return out
}

func TestDAGAgentNodeProcessEnvCarriesIdentity(t *testing.T) {
	ctx, application, rts := newDAGCaptureApp(t)
	rw := modelEffortWorkflow(t)
	snap, err := application.dag.StartRun(ctx, dagRunStartSpec{Workflow: rw, Cwd: t.TempDir(), Goal: "fix"})
	if err != nil {
		t.Fatalf("StartRun: %v", err)
	}
	runID := snap.Run.ID
	done := waitDAGRunState(t, ctx, application, runID, tern.RunCompleted)

	cases := []struct {
		rt, node string
		extra    map[string]string
	}{
		{"claude", "n1", map[string]string{"agent_type": "coder"}},
		{"pi", "n2", map[string]string{"agent_type": "blackbox-test-writer", "team": "qa"}},
	}
	for _, tc := range cases {
		spec := rts[tc.rt].last(t)
		env := envMap(spec.Config.Env)
		if env["KEPHAL_DAG_RUN_ID"] != runID || env["KEPHAL_DAG_FLOW_ID"] != "ryn_fix" || env["KEPHAL_DAG_NODE_ID"] != tc.node ||
			env["KEPHAL_DAG_ATTEMPT"] != "1" || env["KEPHAL_DAG_ITERATION"] != "1" || env["KEPHAL_DAG_DEPTH"] != "0" {
			t.Fatalf("%s node env identity = %v", tc.rt, env)
		}
		if env["KEPHAL_RUN_DIR"] != done.Run.RunDir || !strings.HasPrefix(env["KEPHAL_ARTIFACTS_DIR"], done.Run.RunDir) || env["KEPHAL_RUN_DIR"] == "" {
			t.Fatalf("%s node run dirs = %q / %q (run dir %q)", tc.rt, env["KEPHAL_RUN_DIR"], env["KEPHAL_ARTIFACTS_DIR"], done.Run.RunDir)
		}
		var extra map[string]string
		if err := json.Unmarshal([]byte(env["KEPHAL_DAG_EXTRA_JSON"]), &extra); err != nil || len(extra) != len(tc.extra) {
			t.Fatalf("%s node extra json = %q", tc.rt, env["KEPHAL_DAG_EXTRA_JSON"])
		}
		for k, v := range tc.extra {
			if extra[k] != v {
				t.Fatalf("%s node extra[%s] = %q, want %q", tc.rt, k, extra[k], v)
			}
		}
		// The adapter launches the CLI with Config.Env merged into the process env.
		processEnv := agent.BuildEnv(os.Environ(), nil, spec.Config.Env)
		for _, key := range dagIdentityKeys {
			if !slices.ContainsFunc(processEnv, func(kv string) bool { return strings.HasPrefix(kv, key+"=") }) {
				t.Fatalf("%s process env lacks %s", tc.rt, key)
			}
		}
	}
	if keys := pi.NewAdapter("pi").Preview(rts["pi"].last(t).Thread, rts["pi"].last(t).Config).EnvKeys; !slices.Contains(keys, "KEPHAL_DAG_NODE_ID") {
		t.Fatalf("pi launch preview env keys = %v", keys)
	}
}

func TestNormalSessionHasNoDAGIdentityEnv(t *testing.T) {
	ctx, application, rts := newDAGCaptureApp(t)
	dir := t.TempDir()
	if err := os.MkdirAll(filepath.Join(dir, "x"), 0o700); err != nil {
		t.Fatal(err)
	}
	_, err := application.db.Command(ctx, "normal", "normal", func(c *store.Command) (any, error) {
		pid, err := c.EnsureDAGProject("", dir)
		if err != nil {
			return nil, err
		}
		th, err := c.CreateThread(domain.Thread{ID: domain.ID(), ProjectID: pid, Title: "normal", Runtime: "claude", Worktree: dir})
		if err != nil {
			return nil, err
		}
		return c.Enqueue(th.ID, "hello", "agent", false)
	})
	if err != nil {
		t.Fatalf("enqueue normal run: %v", err)
	}
	waitCaptured(t, rts["claude"])
	env := envMap(rts["claude"].last(t).Config.Env)
	for _, key := range append(dagIdentityKeys, "KEPHAL_DAG_DEPTH") {
		if _, ok := env[key]; ok {
			t.Fatalf("normal session must not get %s (env=%v)", key, env)
		}
	}
}

func waitCaptured(t *testing.T, r *dagCaptureRuntime) {
	t.Helper()
	for i := 0; i < 500; i++ {
		r.mu.Lock()
		n := len(r.specs)
		r.mu.Unlock()
		if n > 0 {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("runtime was never launched")
}

func TestDAGShellNodeProcessEnvCarriesIdentity(t *testing.T) {
	dir := t.TempDir()
	out := filepath.Join(dir, "env.txt")
	attempt := nodeAttemptSpec{
		DAGRunID:     "dag-shell1",
		Workflow:     tern.ResolvedWorkflow{Workflow: tern.DAGWorkflow{ID: "ryn_blackbox_change"}},
		Node:         tern.ResolvedNode{ID: "n2", Runner: "shell", RunnerKind: "exec", Outputs: []string{"done"}, Prompt: "env > " + out, Extra: map[string]string{"agent_type": "bc-runner"}},
		Attempt:      2,
		Iteration:    3,
		Cwd:          dir,
		RunDir:       filepath.Join(dir, "run"),
		AttemptDir:   filepath.Join(dir, "run", "a"),
		ArtifactsDir: filepath.Join(dir, "run", "artifacts"),
	}
	if _, _, _, err := (&dagShellRunner{}).Run(context.Background(), attempt); err != nil {
		t.Fatalf("shell node: %v", err)
	}
	raw, err := os.ReadFile(out)
	if err != nil {
		t.Fatal(err)
	}
	env := string(raw)
	for _, want := range []string{
		"KEPHAL_DAG_RUN_ID=dag-shell1", "KEPHAL_DAG_FLOW_ID=ryn_blackbox_change", "KEPHAL_DAG_NODE_ID=n2",
		"KEPHAL_DAG_ATTEMPT=2", "KEPHAL_DAG_ITERATION=3", `KEPHAL_DAG_EXTRA_JSON={"agent_type":"bc-runner"}`,
		"KEPHAL_RUN_DIR=" + attempt.RunDir, "KEPHAL_ARTIFACTS_DIR=" + attempt.ArtifactsDir, "KEPHAL_NODE_PROPS_JSON=",
	} {
		if !strings.Contains(env, want) {
			t.Fatalf("shell node env lacks %q:\n%s", want, env)
		}
	}
	if got := envMap(dagNodeProcessEnv(nodeAttemptSpec{}))["KEPHAL_DAG_EXTRA_JSON"]; got != "{}" {
		t.Fatalf("empty extra must export {}, got %q", got)
	}
}
