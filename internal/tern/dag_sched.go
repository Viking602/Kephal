package tern

import (
	"fmt"
	"slices"
	"strings"
)

// NodeExecState is the execution state of one node inside a DAG run.
type NodeExecState string

const (
	NodePending      NodeExecState = "pending"
	NodeReady        NodeExecState = "ready"
	NodeRunning      NodeExecState = "running"
	NodeWaitingHuman NodeExecState = "waiting_human"
	NodeDone         NodeExecState = "done"
	NodeSkipped      NodeExecState = "skipped"
	NodeFailed       NodeExecState = "failed"
	NodeInterrupted  NodeExecState = "interrupted"
)

// DAGRunExecState is the overall execution state of a DAG run.
type DAGRunExecState string

const (
	RunPending      DAGRunExecState = "pending"
	RunRunning      DAGRunExecState = "running"
	RunWaitingHuman DAGRunExecState = "waiting_human"
	RunCompleted    DAGRunExecState = "completed"
	RunFailed       DAGRunExecState = "failed"
	RunCancelled    DAGRunExecState = "cancelled"
	RunInterrupted  DAGRunExecState = "interrupted"
)

// IsTerminal reports whether the run state is final.
func (s DAGRunExecState) IsTerminal() bool {
	return s == RunCompleted || s == RunFailed || s == RunCancelled
}

// DerivedEdgeState is the dynamically derived status of a DAGEdge from its
// source node's state and LastPorts.
type DerivedEdgeState string

const (
	EdgePending   DerivedEdgeState = "pending"
	EdgeActivated DerivedEdgeState = "activated"
	EdgeSkipped   DerivedEdgeState = "skipped"
	EdgeInactive  DerivedEdgeState = "inactive"
)

// NodeRunState holds the pure scheduler state for a single node.
type NodeRunState struct {
	State      NodeExecState `json:"state"`
	Iterations int           `json:"iterations"`
	Retries    int           `json:"retries"`
	Attempts   int           `json:"attempts"`
	LastPorts  []string      `json:"last_ports,omitempty"`
}

// RunState holds the complete pure scheduler state for a DAG run.
type RunState struct {
	State         DAGRunExecState         `json:"state"`
	Nodes         map[string]NodeRunState `json:"nodes"`
	TerminalPorts []string                `json:"terminal_ports,omitempty"`
	ErrorCode     string                  `json:"error_code,omitempty"`
	ErrorMessage  string                  `json:"error_message,omitempty"`
}

// NewRunState constructs the initial RunState for wf with all nodes pending.
func NewRunState(wf ResolvedWorkflow) RunState {
	nodes := make(map[string]NodeRunState, len(wf.Nodes))
	for _, n := range wf.Nodes {
		nodes[n.ID] = NodeRunState{State: NodePending}
	}
	return RunState{
		State: RunPending,
		Nodes: nodes,
	}
}

// Clone returns a deep copy of st.
func (st RunState) Clone() RunState {
	out := RunState{
		State:         st.State,
		Nodes:         make(map[string]NodeRunState, len(st.Nodes)),
		TerminalPorts: slices.Clone(st.TerminalPorts),
		ErrorCode:     st.ErrorCode,
		ErrorMessage:  st.ErrorMessage,
	}
	for id, ns := range st.Nodes {
		ns.LastPorts = slices.Clone(ns.LastPorts)
		out.Nodes[id] = ns
	}
	return out
}

// SchedEventKind identifies an input event to Advance.
type SchedEventKind string

const (
	EventStart         SchedEventKind = "start"
	EventNodeFinished  SchedEventKind = "node_finished"
	EventNodeFailed    SchedEventKind = "node_failed"
	EventHumanResolved SchedEventKind = "human_resolved"
	EventCancel        SchedEventKind = "cancel"
)

// SchedEvent is a pure input event fed into Advance.
type SchedEvent struct {
	Kind      SchedEventKind `json:"kind"`
	NodeID    string         `json:"node_id,omitempty"`
	Ports     []string       `json:"ports,omitempty"`
	Port      string         `json:"port,omitempty"`
	Retryable bool           `json:"retryable,omitempty"`
	Reason    string         `json:"reason,omitempty"`
}

// SchedEffectKind identifies an effect emitted by Advance.
type SchedEffectKind string

const (
	EffectStartNode    SchedEffectKind = "start_node"
	EffectWaitHuman    SchedEffectKind = "wait_human"
	EffectRunCompleted SchedEffectKind = "run_completed"
	EffectRunFailed    SchedEffectKind = "run_failed"
	EffectRunCancelled SchedEffectKind = "run_cancelled"
)

// SchedEffect describes an action the execution engine must perform after Advance.
type SchedEffect struct {
	Kind          SchedEffectKind `json:"kind"`
	NodeID        string          `json:"node_id,omitempty"`
	Attempt       int             `json:"attempt,omitempty"`
	Iteration     int             `json:"iteration,omitempty"`
	Retry         bool            `json:"retry,omitempty"`
	TerminalPorts []string        `json:"terminal_ports,omitempty"`
	Code          string          `json:"code,omitempty"`
	Message       string          `json:"message,omitempty"`
}

// EdgeState derives the current status of edge solely from its source node's
// state and LastPorts in st. Edge states are never stored separately.
func EdgeState(_ ResolvedWorkflow, st RunState, edge DAGEdge) DerivedEdgeState {
	src, ok := st.Nodes[edge.From]
	if !ok {
		return EdgePending
	}
	switch src.State {
	case NodeDone:
		if edgeMatchesPorts(edge, src.LastPorts) {
			return EdgeActivated
		}
		if edge.BackEdge {
			return EdgeInactive
		}
		return EdgeSkipped
	case NodeSkipped:
		if edge.BackEdge {
			return EdgeInactive
		}
		return EdgeSkipped
	default:
		return EdgePending
	}
}

func edgeMatchesPorts(edge DAGEdge, ports []string) bool {
	if len(ports) == 0 {
		return false
	}
	if strings.TrimSpace(edge.FromPort) == "" {
		return true
	}
	return slices.Contains(ports, edge.FromPort)
}

// Advance computes the next RunState and emitted SchedEffects for ev as a pure,
// deterministic function without IO, clock reads, or goroutines.
func Advance(wf ResolvedWorkflow, st RunState, ev SchedEvent) (RunState, []SchedEffect) {
	next := st.Clone()
	if next.Nodes == nil {
		next = NewRunState(wf)
	}
	if next.State.IsTerminal() {
		return next, nil
	}

	nodesByID := make(map[string]ResolvedNode, len(wf.Nodes))
	nodeOrder := make([]string, 0, len(wf.Nodes))
	for _, n := range wf.Nodes {
		nodesByID[n.ID] = n
		nodeOrder = append(nodeOrder, n.ID)
		if _, exists := next.Nodes[n.ID]; !exists {
			next.Nodes[n.ID] = NodeRunState{State: NodePending}
		}
	}

	fwdIn := make(map[string][]DAGEdge, len(wf.Nodes))
	fwdOut := make(map[string][]DAGEdge, len(wf.Nodes))
	allOut := make(map[string][]DAGEdge, len(wf.Nodes))
	for _, e := range wf.Workflow.Edges {
		allOut[e.From] = append(allOut[e.From], e)
		if !e.BackEdge {
			fwdOut[e.From] = append(fwdOut[e.From], e)
			fwdIn[e.To] = append(fwdIn[e.To], e)
		}
	}

	failRun := func(code, msg string) (RunState, []SchedEffect) {
		next.State = RunFailed
		next.ErrorCode = code
		next.ErrorMessage = msg
		return next, []SchedEffect{{
			Kind:    EffectRunFailed,
			Code:    code,
			Message: msg,
		}}
	}

	retryNodes := make(map[string]bool)

	switch ev.Kind {
	case EventCancel:
		next.State = RunCancelled
		next.ErrorCode = "cancelled"
		next.ErrorMessage = ev.Reason
		return next, []SchedEffect{{
			Kind:    EffectRunCancelled,
			Message: ev.Reason,
		}}

	case EventStart:
		next.State = RunRunning
		for _, id := range nodeOrder {
			if len(fwdIn[id]) == 0 {
				ns := next.Nodes[id]
				if ns.State == NodePending {
					ns.State = NodeReady
					next.Nodes[id] = ns
				}
			}
		}

	case EventNodeFailed:
		node, ok := nodesByID[ev.NodeID]
		if !ok {
			return failRun("unknown_node", fmt.Sprintf("unknown node %q", ev.NodeID))
		}
		ns := next.Nodes[node.ID]
		if ev.Retryable && ns.Retries < 1 {
			ns.Retries++
			ns.State = NodeReady
			next.Nodes[node.ID] = ns
			retryNodes[node.ID] = true
		} else {
			ns.State = NodeFailed
			next.Nodes[node.ID] = ns
			msg := strings.TrimSpace(ev.Reason)
			if msg == "" {
				msg = fmt.Sprintf("node %q failed", node.ID)
			}
			return failRun("node_failed", msg)
		}

	case EventNodeFinished, EventHumanResolved:
		node, ok := nodesByID[ev.NodeID]
		if !ok {
			return failRun("unknown_node", fmt.Sprintf("unknown node %q", ev.NodeID))
		}
		ns := next.Nodes[node.ID]
		var ports []string
		if ev.Kind == EventHumanResolved {
			if ns.State != NodeWaitingHuman {
				return failRun("invalid_state", fmt.Sprintf("node %q is %s, not waiting_human", node.ID, ns.State))
			}
			if p := strings.TrimSpace(ev.Port); p != "" {
				ports = []string{p}
			}
		} else {
			if ns.State != NodeRunning && ns.State != NodeReady {
				return failRun("invalid_state", fmt.Sprintf("node %q is %s, not running", node.ID, ns.State))
			}
			ports = dedupeNonEmpty(ev.Ports)
		}
		if len(ports) == 0 {
			return failRun("invalid_port", fmt.Sprintf("node %q finished without selecting any output port", node.ID))
		}
		for _, p := range ports {
			if !slices.Contains(node.Outputs, p) {
				return failRun("invalid_port", fmt.Sprintf("node %q selected undeclared output port %q (valid: %v)", node.ID, p, node.Outputs))
			}
		}

		// Rule 5: check unconnected ports vs forward-DAG leaf outputs.
		isForwardLeaf := len(fwdOut[node.ID]) == 0
		for _, p := range ports {
			matchedAnyEdge := false
			for _, e := range allOut[node.ID] {
				if edgeMatchesPorts(e, []string{p}) {
					matchedAnyEdge = true
					break
				}
			}
			if !matchedAnyEdge {
				if isForwardLeaf {
					if !slices.Contains(next.TerminalPorts, p) {
						next.TerminalPorts = append(next.TerminalPorts, p)
					}
				} else {
					return failRun("unconnected_port", fmt.Sprintf("non-leaf node %q selected unconnected output port %q", node.ID, p))
				}
			}
		}

		ns.State = NodeDone
		ns.LastPorts = ports
		next.Nodes[node.ID] = ns

		// Rule 4: handle activated back-edges (merged loop bodies + pre-reset limit check).
		var activeBackEdges []DAGEdge
		for _, e := range allOut[node.ID] {
			if e.BackEdge && edgeMatchesPorts(e, ports) {
				activeBackEdges = append(activeBackEdges, e)
			}
		}
		if len(activeBackEdges) > 0 {
			exceeded := false
			exceededTarget := ""
			for _, be := range activeBackEdges {
				targetNode := nodesByID[be.To]
				if next.Nodes[be.To].Iterations >= targetNode.EffectiveMaxLoops() {
					exceeded = true
					exceededTarget = be.To
					break
				}
			}
			if exceeded {
				if escPort, ok := findEscalationPort(node, allOut[node.ID]); ok {
					ns.LastPorts = []string{escPort}
					next.Nodes[node.ID] = ns
					// Revert any previously skipped/ready nodes downstream of node before propagating escalation.
					revertDownstreamPendingOrSkipped(nodeOrder, fwdOut, node.ID, &next)
				} else {
					return failRun("loop_limit_exceeded", fmt.Sprintf("node %q reached max_loops limit (%d) via back-edge from %q", exceededTarget, nodesByID[exceededTarget].EffectiveMaxLoops(), node.ID))
				}
			} else {
				mergedBody := make(map[string]bool)
				targets := make(map[string]bool, len(activeBackEdges))
				for _, be := range activeBackEdges {
					targets[be.To] = true
					for id := range computeLoopBody(nodeOrder, wf.Workflow.Edges, be.From, be.To) {
						mergedBody[id] = true
					}
				}
				// Revert downstream skipped nodes reachable from the loop body so exit
				// branches (e.g. human gate) can be activated on a subsequent iteration.
				// Never touch completed (NodeDone) or active nodes outside S.
				revertSkippedReachableFromSet(nodeOrder, fwdOut, mergedBody, &next)

				for _, id := range nodeOrder {
					if !mergedBody[id] {
						continue
					}
					cur := next.Nodes[id]
					cur.Retries = 0
					cur.LastPorts = nil
					if targets[id] {
						cur.State = NodeReady
					} else {
						cur.State = NodePending
					}
					next.Nodes[id] = cur
				}
			}
		}

	default:
		return failRun("unknown_event", fmt.Sprintf("unknown scheduler event %q", ev.Kind))
	}

	// Fixed-point forward propagation + Rule 4 limit check on newly ready nodes.
	for {
		propagateForward(wf, nodeOrder, nodesByID, fwdIn, &next)

		// Check Rule 4 limits on every non-retry NodeReady before dispatching.
		escalated := false
		for _, id := range nodeOrder {
			ns := next.Nodes[id]
			if ns.State != NodeReady || retryNodes[id] {
				continue
			}
			n := nodesByID[id]
			if ns.Iterations < n.EffectiveMaxLoops() {
				continue
			}
			// Node id hit its loop limit; find activating upstream with an escalation port.
			upNode, escPort, ok := findActivatingEscalation(wf, nodesByID, fwdIn[id], allOut, next)
			if !ok {
				return failRun("loop_limit_exceeded", fmt.Sprintf("node %q reached max_loops limit (%d)", id, n.EffectiveMaxLoops()))
			}
			upState := next.Nodes[upNode.ID]
			upState.LastPorts = []string{escPort}
			next.Nodes[upNode.ID] = upState
			revertDownstreamPendingOrSkipped(nodeOrder, fwdOut, upNode.ID, &next)
			escalated = true
			break
		}
		if !escalated {
			break
		}
	}

	// Dispatch all surviving NodeReady nodes in deterministic template order.
	var effects []SchedEffect
	for _, id := range nodeOrder {
		ns := next.Nodes[id]
		if ns.State != NodeReady {
			continue
		}
		n := nodesByID[id]
		isRetry := retryNodes[id]
		ns.Attempts++
		if !isRetry {
			ns.Iterations++
		}
		if n.RunnerKind == "human" || strings.EqualFold(n.Runner, "human") {
			ns.State = NodeWaitingHuman
			next.Nodes[id] = ns
			effects = append(effects, SchedEffect{
				Kind:      EffectWaitHuman,
				NodeID:    id,
				Attempt:   ns.Attempts,
				Iteration: ns.Iterations,
			})
		} else {
			ns.State = NodeRunning
			next.Nodes[id] = ns
			effects = append(effects, SchedEffect{
				Kind:      EffectStartNode,
				NodeID:    id,
				Attempt:   ns.Attempts,
				Iteration: ns.Iterations,
				Retry:     isRetry,
			})
		}
	}

	// Settle overall run state.
	hasRunning := false
	hasWaitingHuman := false
	for _, id := range nodeOrder {
		switch next.Nodes[id].State {
		case NodeReady, NodeRunning:
			hasRunning = true
		case NodeWaitingHuman:
			hasWaitingHuman = true
		}
	}
	switch {
	case !hasRunning && !hasWaitingHuman:
		next.State = RunCompleted
		effects = append(effects, SchedEffect{
			Kind:          EffectRunCompleted,
			TerminalPorts: slices.Clone(next.TerminalPorts),
		})
	case hasWaitingHuman:
		next.State = RunWaitingHuman
	default:
		next.State = RunRunning
	}

	return next, effects
}

func propagateForward(wf ResolvedWorkflow, nodeOrder []string, nodesByID map[string]ResolvedNode, fwdIn map[string][]DAGEdge, st *RunState) {
	for {
		changed := false
		for _, id := range nodeOrder {
			ns := st.Nodes[id]
			if ns.State != NodePending {
				continue
			}
			inEdges := fwdIn[id]
			if len(inEdges) == 0 {
				continue
			}
			activated := 0
			skipped := 0
			pending := 0
			for _, e := range inEdges {
				switch EdgeState(wf, *st, e) {
				case EdgeActivated:
					activated++
				case EdgeSkipped:
					skipped++
				default:
					pending++
				}
			}
			join := nodesByID[id].EffectiveJoin()
			if join == "any" {
				if activated > 0 {
					ns.State = NodeReady
					st.Nodes[id] = ns
					changed = true
				} else if pending == 0 && skipped == len(inEdges) {
					ns.State = NodeSkipped
					st.Nodes[id] = ns
					changed = true
				}
			} else {
				// Default "all": wait until every forward incoming edge is settled.
				if pending == 0 {
					if activated > 0 {
						ns.State = NodeReady
					} else {
						ns.State = NodeSkipped
					}
					st.Nodes[id] = ns
					changed = true
				}
			}
		}
		if !changed {
			break
		}
	}
}

func findEscalationPort(node ResolvedNode, outEdges []DAGEdge) (string, bool) {
	for _, candidate := range []string{"human", "escalate"} {
		if !slices.Contains(node.Outputs, candidate) {
			continue
		}
		for _, e := range outEdges {
			if !e.BackEdge && edgeMatchesPorts(e, []string{candidate}) {
				return candidate, true
			}
		}
	}
	return "", false
}

func findActivatingEscalation(
	wf ResolvedWorkflow,
	nodesByID map[string]ResolvedNode,
	inEdges []DAGEdge,
	allOut map[string][]DAGEdge,
	st RunState,
) (ResolvedNode, string, bool) {
	seen := make(map[string]bool)
	for _, e := range inEdges {
		if EdgeState(wf, st, e) != EdgeActivated {
			continue
		}
		if seen[e.From] {
			continue
		}
		seen[e.From] = true
		up := nodesByID[e.From]
		if escPort, ok := findEscalationPort(up, allOut[up.ID]); ok {
			return up, escPort, true
		}
	}
	return ResolvedNode{}, "", false
}

func revertDownstreamPendingOrSkipped(nodeOrder []string, fwdOut map[string][]DAGEdge, startID string, st *RunState) {
	adj := make(map[string][]string, len(nodeOrder))
	for from, edges := range fwdOut {
		for _, e := range edges {
			adj[from] = append(adj[from], e.To)
		}
	}
	reached := bfsReach(startID, adj)
	for _, id := range nodeOrder {
		if id == startID || !reached[id] {
			continue
		}
		ns := st.Nodes[id]
		if ns.State == NodeReady || ns.State == NodeSkipped {
			ns.State = NodePending
			ns.LastPorts = nil
			st.Nodes[id] = ns
		}
	}
}

func revertSkippedReachableFromSet(nodeOrder []string, fwdOut map[string][]DAGEdge, seeds map[string]bool, st *RunState) {
	adj := make(map[string][]string, len(nodeOrder))
	for from, edges := range fwdOut {
		for _, e := range edges {
			adj[from] = append(adj[from], e.To)
		}
	}
	visited := make(map[string]bool, len(seeds))
	var queue []string
	for _, id := range nodeOrder {
		if seeds[id] {
			visited[id] = true
			queue = append(queue, id)
		}
	}
	for len(queue) > 0 {
		cur := queue[0]
		queue = queue[1:]
		for _, nxt := range adj[cur] {
			if !visited[nxt] {
				visited[nxt] = true
				queue = append(queue, nxt)
			}
		}
	}
	for _, id := range nodeOrder {
		if seeds[id] || !visited[id] {
			continue
		}
		ns := st.Nodes[id]
		if ns.State == NodeSkipped {
			ns.State = NodePending
			ns.LastPorts = nil
			st.Nodes[id] = ns
		}
	}
}

func dedupeNonEmpty(in []string) []string {
	var out []string
	for _, s := range in {
		s = strings.TrimSpace(s)
		if s == "" || slices.Contains(out, s) {
			continue
		}
		out = append(out, s)
	}
	return out
}
