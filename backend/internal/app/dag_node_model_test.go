package app

import (
	"context"
	"errors"
	"slices"
	"strings"
	"sync"
	"testing"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
	"kephal/internal/runtime/claude"
	"kephal/internal/runtime/pi"
	"kephal/internal/store"
	"kephal/internal/tern"
)

// dagCaptureRuntime records the launch spec of every run and completes it.
type dagCaptureRuntime struct {
	mu    sync.Mutex
	specs []agent.Spec
}

func (r *dagCaptureRuntime) Probe(context.Context) agent.Info { return agent.Info{Available: true} }

func (r *dagCaptureRuntime) Execute(_ context.Context, spec agent.Spec, sink agent.Sink, _ <-chan agent.Control) agent.Outcome {
	r.mu.Lock()
	r.specs = append(r.specs, spec)
	r.mu.Unlock()
	if err := sink.Started("turn-" + spec.Run.ID); err != nil {
		return agent.Result(domain.Failed, err.Error())
	}
	_ = sink.Update(agent.Update{ID: "usage", Kind: "usage", Text: domain.MarshalUsage(domain.UsageMetrics{TotalTokens: 42, OutputTokens: 7})})
	_ = sink.Update(agent.Update{ID: "reply", Kind: "assistant", Text: "done"})
	return agent.Result(domain.Completed, "")
}

func (r *dagCaptureRuntime) last(t *testing.T) agent.Spec {
	t.Helper()
	r.mu.Lock()
	defer r.mu.Unlock()
	if len(r.specs) == 0 {
		t.Fatal("runtime was never launched")
	}
	return r.specs[len(r.specs)-1]
}

func newDAGCaptureApp(t *testing.T) (context.Context, *App, map[string]*dagCaptureRuntime) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	dir := t.TempDir()
	db, err := store.Open(ctx, dir)
	if err != nil {
		cancel()
		t.Fatalf("open store: %v", err)
	}
	rts := map[string]*dagCaptureRuntime{"claude": {}, "pi": {}}
	adapters := map[string]agent.Adapter{"claude": rts["claude"], "pi": rts["pi"]}
	application, err := New(ctx, dir, db, adapters, cancel)
	if err != nil {
		cancel()
		_ = db.Close()
		t.Fatalf("New app: %v", err)
	}
	t.Cleanup(func() {
		cancel()
		application.Wait()
		_ = db.Close()
	})
	return ctx, application, rts
}

// modelEffortWorkflow: n1 writes code on claude (Opus, high), n2 tests on pi; n2's
// model/effort/extra come from its plugin and are partly overridden by the instance.
func modelEffortWorkflow(t *testing.T) tern.ResolvedWorkflow {
	t.Helper()
	wf := tern.DAGWorkflow{
		ID:   "ryn_fix",
		Name: "ryn fix",
		Nodes: []tern.DAGNode{
			{ID: "n1", Title: "写代码", Kind: "agent", Runner: "claude", Outputs: []string{"done"},
				Model: "claude-opus-5-5", Effort: domain.EffortHigh, Extra: map[string]string{"agent_type": "coder"}},
			{ID: "n2", Title: "测试", Kind: "agent", PluginID: "tester", Outputs: []string{"done"},
				Effort: domain.EffortMedium, Extra: map[string]string{"agent_type": "blackbox-test-writer"}},
		},
		Edges: []tern.DAGEdge{{From: "n1", FromPort: "done", To: "n2"}},
	}
	plugins := []tern.NodePlugin{{
		ID:      "tester",
		Name:    "tester",
		Outputs: []string{"done"},
		Runner:  tern.NodeRunner{Kind: "agent", Runtime: "pi", Model: "magpie/devin/swe-2-1", Effort: domain.EffortLow},
		Extra:   map[string]string{"agent_type": "plugin-default", "team": "qa"},
	}}
	rw, err := tern.ResolveWorkflow(wf, plugins)
	if err != nil {
		t.Fatalf("ResolveWorkflow: %v", err)
	}
	return rw
}

func TestDAGAgentNodeModelEffortReachRuntimeLaunch(t *testing.T) {
	ctx, application, rts := newDAGCaptureApp(t)
	rw := modelEffortWorkflow(t)

	n2 := rw.Nodes[1]
	if n2.Runner != "pi" || n2.Model != "magpie/devin/swe-2-1" || n2.Effort != domain.EffortMedium {
		t.Fatalf("instance must override plugin effort and inherit plugin model: %+v", n2)
	}
	if n2.Extra["agent_type"] != "blackbox-test-writer" || n2.Extra["team"] != "qa" {
		t.Fatalf("extra must merge plugin keys with instance overrides: %v", n2.Extra)
	}

	snap, err := application.dag.StartRun(ctx, dagRunStartSpec{Workflow: rw, Cwd: t.TempDir(), Goal: "fix"})
	if err != nil {
		t.Fatalf("StartRun: %v", err)
	}
	done := waitDAGRunState(t, ctx, application, snap.Run.ID, tern.RunCompleted)
	if !strings.Contains(done.Run.SnapshotJSON, `"model":"claude-opus-5-5"`) || !strings.Contains(done.Run.SnapshotJSON, `"effort":"high"`) ||
		!strings.Contains(done.Run.SnapshotJSON, `"agent_type":"blackbox-test-writer"`) {
		t.Fatalf("run snapshot must record node model/effort/extra: %s", done.Run.SnapshotJSON)
	}

	cs := rts["claude"].last(t)
	if cs.Thread.Model != "claude-opus-5-5" || cs.Thread.Effort != domain.EffortHigh {
		t.Fatalf("claude node thread = model %q effort %q", cs.Thread.Model, cs.Thread.Effort)
	}
	argv, err := claude.Codec{}.ArgsFor(cs.Thread, cs.Config)
	if err != nil {
		t.Fatalf("claude ArgsFor: %v", err)
	}
	if !hasArgPair(argv, "--model", "claude-opus-5-5") || !hasArgPair(argv, "--effort", "high") {
		t.Fatalf("claude argv must carry node model/effort: %v", argv)
	}

	ps := rts["pi"].last(t)
	if ps.Thread.Model != "magpie/devin/swe-2-1" || ps.Thread.Effort != domain.EffortMedium {
		t.Fatalf("pi node thread = model %q effort %q", ps.Thread.Model, ps.Thread.Effort)
	}
	preview := pi.NewAdapter("pi").Preview(ps.Thread, ps.Config)
	if !hasArgPair(preview.Args, "--model", "magpie/devin/swe-2-1") || !hasArgPair(preview.Args, "--thinking", "medium") {
		t.Fatalf("pi argv must carry node model/effort: %v", preview.Args)
	}

	// run_usage records the runtime and model of DAG node runs.
	for _, rt := range []string{"claude", "pi"} {
		got, err := application.db.RunUsageAttribution(ctx, rts[rt].last(t).Run.ID)
		if err != nil {
			t.Fatalf("run usage for %s: %v", rt, err)
		}
		want := rts[rt].last(t).Thread.Model
		if got.Runtime != rt || got.Model != want {
			t.Fatalf("run_usage for %s node = %+v, want runtime %s model %s", rt, got, rt, want)
		}
	}
}

func hasArgPair(argv []string, flag, value string) bool {
	i := slices.Index(argv, flag)
	return i >= 0 && i+1 < len(argv) && argv[i+1] == value
}

func TestDAGWorkflowSaveRejectsUnknownNodeModel(t *testing.T) {
	// No adapters registered, so no background probe can replace the seeded catalog.
	_, application := newDAGResumeTestApp(t)
	settings := application.runtimeSettings()
	application.probeMu.Lock()
	application.probeCache["pi"] = cachedProbe{
		configHash: probeConfigHash("pi", settings.ConfigFor("pi")),
		info: agent.Info{Available: true, Models: []domain.ModelInfo{
			{ID: "magpie/devin/swe-2-1", Name: "SWE 2.1", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh}},
		}},
	}
	application.probeMu.Unlock()

	wf := func(model string, effort domain.EffortLevel) tern.ResolvedWorkflow {
		rw, err := tern.ResolveWorkflow(tern.DAGWorkflow{ID: "w", Nodes: []tern.DAGNode{
			{ID: "n1", Kind: "agent", Runner: "pi", Outputs: []string{"done"}, Model: model, Effort: effort},
		}}, nil)
		if err != nil {
			t.Fatal(err)
		}
		return rw
	}
	if err := application.validateDAGNodeModels(wf("magpie/devin/swe-2-1", domain.EffortHigh)); err != nil {
		t.Fatalf("known model/effort must validate: %v", err)
	}
	if err := application.validateDAGNodeModels(wf("SWE 2.1", "")); err != nil {
		t.Fatalf("display names resolve like the session model picker: %v", err)
	}
	if err := application.validateDAGNodeModels(wf("gpt-unknown-9", "")); !errors.Is(err, domain.ErrInvalid) || !strings.Contains(err.Error(), "gpt-unknown-9") {
		t.Fatalf("unknown model must be a validation error, got %v", err)
	}
	if err := application.validateDAGNodeModels(wf("magpie/devin/swe-2-1", domain.EffortMax)); !errors.Is(err, domain.ErrInvalid) {
		t.Fatalf("effort unsupported by the model must be a validation error, got %v", err)
	}
	if err := application.validateDAGNodeModels(wf("", "turbo")); !errors.Is(err, domain.ErrInvalid) {
		t.Fatalf("invalid effort must be a validation error, got %v", err)
	}

	// The RPC save path runs the same check.
	bad := tern.DAGWorkflow{ID: "bad_model", Name: "bad", Nodes: []tern.DAGNode{
		{ID: "n1", Kind: "agent", Runner: "pi", Outputs: []string{"done"}, Model: "gpt-unknown-9"},
	}}
	raw, _ := json.Marshal(bad)
	if _, err := application.Handle(context.Background(), ipc.Request{Method: "dag.workflow.save", Params: raw}); !errors.Is(err, domain.ErrInvalid) {
		t.Fatalf("dag.workflow.save must reject an unknown node model, got %v", err)
	}
}
