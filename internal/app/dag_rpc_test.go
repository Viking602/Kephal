package app

import (
	"context"
	"testing"

	"github.com/MoeForge/moego/json"

	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
)

func TestDAGStudioRPCsRoundTrip(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	dir := t.TempDir()
	db, err := store.Open(ctx, dir)
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer db.Close()

	application, err := New(ctx, dir, db, map[string]agent.Adapter{}, cancel)
	if err != nil {
		t.Fatalf("New app: %v", err)
	}
	defer func() {
		cancel()
		application.Wait()
	}()

	call := func(method string, payload any, out any) {
		t.Helper()
		raw, _ := json.Marshal(payload)
		res, err := application.Handle(ctx, ipc.Request{Method: method, Params: raw})
		if err != nil {
			t.Fatalf("%s failed: %v", method, err)
		}
		b, _ := json.Marshal(res)
		if err := json.Unmarshal(b, out); err != nil {
			t.Fatalf("unmarshal %s result: %v", method, err)
		}
	}

	// 0. Fresh install with empty TemplateID returns an empty DAG canvas, zero saved workflows, and zero demo node plugins.
	var emptySt DAGStudioState
	call("dag.studio.get", DAGStudioParams{}, &emptySt)
	if emptySt.Workflow.ID != "" || len(emptySt.Workflow.Nodes) != 0 || len(emptySt.Workflows) != 0 || len(emptySt.Nodes) != 0 {
		t.Fatalf("expected empty fresh-install DAG studio state, got wf=%+v workflows=%d nodes=%d", emptySt.Workflow, len(emptySt.Workflows), len(emptySt.Nodes))
	}

	// 1. Explicit built-in preset lookup (pr_merge) still works on demand while saved node plugin catalog stays empty.
	var st DAGStudioState
	call("dag.studio.get", DAGStudioParams{TemplateID: "pr_merge"}, &st)
	if st.Workflow.ID != "pr_merge" || len(st.Workflow.Nodes) < 4 || len(st.Nodes) != 0 {
		t.Fatalf("unexpected initial DAG studio state: wf=%+v nodes=%d", st.Workflow.ID, len(st.Nodes))
	}

	// 2. Save a custom workflow and verify it reloads cleanly from disk.
	custom := DAGWorkflow{
		ID:   "custom_release",
		Name: "发布验收流水线",
		Nodes: []DAGNode{
			{ID: "n1", Title: "构建产物", Kind: "exec", Runner: "shell", Outputs: []string{"ok", "fail"}, X: 80, Y: 140},
			{ID: "n2", Title: "人工发版门禁", Kind: "gate", Runner: "human", Outputs: []string{"shipped"}, X: 420, Y: 140},
		},
		Edges: []DAGEdge{
			{From: "n1", FromPort: "ok", To: "n2", Label: "ok"},
		},
	}
	var saved DAGStudioState
	call("dag.workflow.save", custom, &saved)
	if saved.Workflow.ID != "custom_release" || saved.Workflow.Name != "发布验收流水线" {
		t.Fatalf("unexpected saved workflow: %+v", saved.Workflow)
	}
	var reloaded DAGStudioState
	call("dag.studio.get", DAGStudioParams{TemplateID: "custom_release"}, &reloaded)
	if len(reloaded.Workflow.Nodes) != 2 || len(reloaded.Workflow.Edges) != 1 || reloaded.Workflow.Edges[0].Label != "ok" {
		t.Fatalf("reloaded workflow mismatch: %+v", reloaded.Workflow)
	}

	// 3. Delete last custom workflow returns clean empty canvas (no demo fallback).
	var afterDel DAGStudioState
	call("dag.workflow.delete", DAGDeleteParams{ID: "custom_release"}, &afterDel)
	if afterDel.Workflow.ID != "" || len(afterDel.Workflow.Nodes) != 0 || len(afterDel.Workflows) != 0 {
		t.Fatalf("expected empty workflow after deleting last custom workflow, got id=%q nodes=%d workflows=%d",
			afterDel.Workflow.ID, len(afterDel.Workflow.Nodes), len(afterDel.Workflows))
	}

	// 4. Save and delete custom node plugin.
	var plugRes DAGPluginSaveResult
	call("dag.plugin.save", DAGNodePlugin{
		ID:          "perf-probe",
		Name:        "性能探针",
		Category:    "verification",
		Description: "采样关键帧指标",
		Inputs:      []string{"main"},
		Outputs:     []string{"passed", "slow"},
		Sandbox:     DAGNodeSandbox{Mode: "container", Mounts: []DAGNodeMount{{Path: "src", Access: "deny"}}},
		Runner:      DAGNodeRunner{Kind: "exec", Runtime: "shell", Command: []string{"sh", "probe.sh"}},
		ScriptName:  "probe.sh",
		ScriptBody:  "#!/usr/bin/env sh\necho ok\n",
	}, &plugRes)
	foundPlug := false
	for _, n := range plugRes.Nodes {
		if n.ID == "perf-probe" && n.Name == "性能探针" {
			foundPlug = true
			break
		}
	}
	if !foundPlug {
		t.Fatalf("expected saved perf-probe plugin in list, got %d nodes", len(plugRes.Nodes))
	}
	call("dag.plugin.delete", DAGDeleteParams{ID: "perf-probe"}, &plugRes)
	if len(plugRes.Nodes) != 0 {
		t.Fatalf("expected 0 node plugins after deleting last custom plugin, got %+v", plugRes.Nodes)
	}
}
