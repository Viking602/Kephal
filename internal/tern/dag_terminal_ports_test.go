package tern

import (
	"slices"
	"strings"
	"testing"
)

// rynSweepWorkflow mirrors ~/.kephal/workflows/ryn_sweep: n3 is not a leaf (its
// "tasks" port feeds n4) but its "needs_human" / "no_defects" ports have no edge.
func rynSweepWorkflow() DAGWorkflow {
	return DAGWorkflow{
		ID:           "ryn_sweep",
		SuccessPorts: []string{"merge_ready", "no_defects"},
		Nodes: []DAGNode{
			{ID: "n1", Kind: "exec", Runner: "shell", Outputs: []string{"ran", "refused"}},
			{ID: "n2", Kind: "agent", Runner: "pi", Outputs: []string{"not_worse", "worse", "broken"}},
			{ID: "n3", Kind: "judge", Runner: "claude", Outputs: []string{"tasks", "needs_human", "no_defects"}},
			{ID: "n4", Kind: "exec", Runner: "shell", Outputs: []string{"merge_ready", "none_ready", "none"}},
		},
		Edges: []DAGEdge{
			{From: "n1", FromPort: "ran", To: "n2"},
			{From: "n2", FromPort: "not_worse", To: "n3"},
			{From: "n2", FromPort: "worse", To: "n3"},
			{From: "n3", FromPort: "tasks", To: "n4"},
		},
	}
}

func TestTerminalPortsIncludeUnconnectedPortsOfNonLeafNodes(t *testing.T) {
	wf := rynSweepWorkflow()
	got := WorkflowTerminalPorts(wf)
	want := []string{"refused", "broken", "needs_human", "no_defects", "merge_ready", "none_ready", "none"}
	if !slices.Equal(got, want) {
		t.Fatalf("terminal ports = %v, want %v", got, want)
	}
	rw, err := ResolveWorkflow(wf, nil)
	if err != nil {
		t.Fatal(err)
	}
	if errs := ValidateWorkflow(rw); len(errs) != 0 {
		t.Fatalf("success_port on a non-leaf unconnected port must validate, got %v", errs)
	}
	rw.Workflow.SuccessPorts = []string{"tasks"}
	if errs := ValidateWorkflow(rw); len(errs) != 1 || errs[0].Code != "invalid_success_port" {
		t.Fatalf("a connected port is not a terminal port, got %v", errs)
	}

	// The FLOW.md frontmatter lists the same terminal ports.
	md := SyncFlowMarkdown("", wf)
	if wantLine := "terminal_ports: " + formatYAMLStringList(want); !strings.Contains(md, wantLine+"\n") {
		t.Fatalf("FLOW.md lacks %q:\n%s", wantLine, md)
	}
}

func TestRunEndingOnNonLeafUnconnectedPortCompletes(t *testing.T) {
	rw, err := ResolveWorkflow(rynSweepWorkflow(), nil)
	if err != nil {
		t.Fatal(err)
	}
	st, _ := Advance(rw, NewRunState(rw), SchedEvent{Kind: EventStart})
	st, _ = Advance(rw, st, SchedEvent{Kind: EventNodeFinished, NodeID: "n1", Ports: []string{"ran"}})
	st, _ = Advance(rw, st, SchedEvent{Kind: EventNodeFinished, NodeID: "n2", Ports: []string{"not_worse"}})
	st, effects := Advance(rw, st, SchedEvent{Kind: EventNodeFinished, NodeID: "n3", Ports: []string{"no_defects"}})
	if st.State != RunCompleted {
		t.Fatalf("run state = %s (effects %+v), want completed", st.State, effects)
	}
	if !slices.Contains(st.TerminalPorts, "no_defects") {
		t.Fatalf("terminal ports = %v, want no_defects", st.TerminalPorts)
	}
	if st.Nodes["n4"].State != NodeSkipped {
		t.Fatalf("n4 = %s, want skipped", st.Nodes["n4"].State)
	}
}
