package tern

import (
	"fmt"
	"path"
	"slices"
	"strings"
)

// ValidationError describes a static structural error in a ResolvedWorkflow.
type ValidationError struct {
	Code     string `json:"code"`
	NodeID   string `json:"node_id,omitempty"`
	EdgeFrom string `json:"edge_from,omitempty"`
	EdgeTo   string `json:"edge_to,omitempty"`
	Message  string `json:"message"`
}

// Error implements the error interface.
func (e ValidationError) Error() string {
	return e.Message
}

// ValidateWorkflow checks structural, acyclicity, loop-bound, join, and terminal
// port invariants on a resolved workflow.
func ValidateWorkflow(rw ResolvedWorkflow) []ValidationError {
	var errs []ValidationError

	if len(rw.Nodes) == 0 {
		return []ValidationError{{
			Code:    "empty_workflow",
			Message: "workflow must contain at least one node",
		}}
	}

	// 1. Unique non-empty node IDs.
	nodesByID := make(map[string]ResolvedNode, len(rw.Nodes))
	nodeOrder := make([]string, 0, len(rw.Nodes))
	for _, n := range rw.Nodes {
		id := strings.TrimSpace(n.ID)
		if id == "" {
			errs = append(errs, ValidationError{
				Code:    "empty_node_id",
				Message: "node ID must not be empty",
			})
			continue
		}
		if _, dup := nodesByID[id]; dup {
			errs = append(errs, ValidationError{
				Code:    "duplicate_node_id",
				NodeID:  id,
				Message: fmt.Sprintf("duplicate node ID %q", id),
			})
			continue
		}
		nodesByID[id] = n
		nodeOrder = append(nodeOrder, id)
	}

	// Build forward adjacency and validate edges.
	fwdOut := make(map[string][]string, len(nodeOrder))
	fwdInCount := make(map[string]int, len(nodeOrder))
	fwdOutCount := make(map[string]int, len(nodeOrder))
	var validBackEdges []DAGEdge

	for _, e := range rw.Workflow.Edges {
		src, srcOK := nodesByID[e.From]
		_, dstOK := nodesByID[e.To]
		if !srcOK {
			errs = append(errs, ValidationError{
				Code:     "unknown_edge_source",
				EdgeFrom: e.From,
				EdgeTo:   e.To,
				Message:  fmt.Sprintf("edge %s -> %s references unknown source node %q", e.From, e.To, e.From),
			})
		}
		if !dstOK {
			errs = append(errs, ValidationError{
				Code:     "unknown_edge_target",
				EdgeFrom: e.From,
				EdgeTo:   e.To,
				Message:  fmt.Sprintf("edge %s -> %s references unknown target node %q", e.From, e.To, e.To),
			})
		}
		if srcOK && strings.TrimSpace(e.FromPort) != "" && !slices.Contains(src.Outputs, e.FromPort) {
			errs = append(errs, ValidationError{
				Code:     "invalid_from_port",
				NodeID:   e.From,
				EdgeFrom: e.From,
				EdgeTo:   e.To,
				Message:  fmt.Sprintf("edge %s -> %s uses unknown output port %q (valid outputs: %v)", e.From, e.To, e.FromPort, src.Outputs),
			})
		}
		if !srcOK || !dstOK {
			continue
		}
		if e.BackEdge {
			validBackEdges = append(validBackEdges, e)
		} else {
			fwdOut[e.From] = append(fwdOut[e.From], e.To)
			fwdOutCount[e.From]++
			fwdInCount[e.To]++
		}
	}

	// 2. Forward graph must be acyclic (removing all BackEdge edges).
	if cycle := findForwardCycle(nodeOrder, fwdOut); len(cycle) > 0 {
		errs = append(errs, ValidationError{
			Code:    "forward_cycle",
			NodeID:  cycle[0],
			Message: fmt.Sprintf("forward graph contains cycle without BackEdge annotation: %s", strings.Join(cycle, " -> ")),
		})
	}

	// 3. At least one entry node (zero forward incoming edges).
	entryCount := 0
	for _, id := range nodeOrder {
		if fwdInCount[id] == 0 {
			entryCount++
		}
	}
	if len(nodeOrder) > 0 && entryCount == 0 {
		errs = append(errs, ValidationError{
			Code:    "no_entry_node",
			Message: "workflow must have at least one entry node without incoming forward edges",
		})
	}

	// 4. Loop body MaxLoops in [2, 10] and global cap <= 10.
	inLoop := make(map[string]bool)
	for _, be := range validBackEdges {
		body := computeLoopBody(nodeOrder, rw.Workflow.Edges, be.From, be.To)
		if len(body) == 0 {
			errs = append(errs, ValidationError{
				Code:     "invalid_back_edge",
				EdgeFrom: be.From,
				EdgeTo:   be.To,
				Message:  fmt.Sprintf("back edge %s -> %s does not form a forward cycle from %q to %q", be.From, be.To, be.To, be.From),
			})
			continue
		}
		for id := range body {
			inLoop[id] = true
		}
	}
	for _, id := range nodeOrder {
		n := nodesByID[id]
		if inLoop[id] {
			if n.MaxLoops < 2 || n.MaxLoops > 10 {
				errs = append(errs, ValidationError{
					Code:    "invalid_loop_max_loops",
					NodeID:  id,
					Message: fmt.Sprintf("loop node %q must set max_loops between 2 and 10 (got %d)", id, n.MaxLoops),
				})
			}
		} else if n.MaxLoops < 0 || n.MaxLoops > 10 {
			errs = append(errs, ValidationError{
				Code:    "invalid_max_loops",
				NodeID:  id,
				Message: fmt.Sprintf("node %q max_loops must be between 0 and 10 (got %d)", id, n.MaxLoops),
			})
		}

		// 5. Join must be empty, "all", or "any".
		join := strings.TrimSpace(n.Join)
		if join != "" && join != "all" && join != "any" {
			errs = append(errs, ValidationError{
				Code:    "invalid_join",
				NodeID:  id,
				Message: fmt.Sprintf("node %q has invalid join %q (must be empty, \"all\", or \"any\")", id, n.Join),
			})
		}
	}

	// 6. SuccessPorts must be terminal ports: unconnected output ports of any node.
	if len(rw.Workflow.SuccessPorts) > 0 {
		terminal := make(map[string]bool)
		for _, id := range nodeOrder {
			for _, p := range nodesByID[id].Outputs {
				if !OutputPortConnected(rw.Workflow.Edges, id, p) {
					terminal[p] = true
				}
			}
		}
		for _, sp := range rw.Workflow.SuccessPorts {
			if !terminal[sp] {
				errs = append(errs, ValidationError{
					Code:    "invalid_success_port",
					Message: fmt.Sprintf("success_port %q is not an unconnected output port of any node", sp),
				})
			}
		}
	}

	return errs
}

// ComputeRWConflicts analyzes pairwise writable ("rw") mount path intersections
// across all writable nodes in rw. The returned map maps each writable node ID
// to the deterministically ordered list of other writable node IDs whose rw
// paths overlap with it.
func ComputeRWConflicts(rw ResolvedWorkflow) map[string][]string {
	type writableEntry struct {
		id    string
		paths []string
	}
	var writables []writableEntry
	for _, n := range rw.Nodes {
		if !n.IsWritable() {
			continue
		}
		paths := NodeRWPaths(n)
		if len(paths) == 0 {
			continue
		}
		writables = append(writables, writableEntry{id: n.ID, paths: paths})
	}

	conflicts := make(map[string][]string, len(writables))
	for i := range writables {
		a := writables[i]
		for j := i + 1; j < len(writables); j++ {
			b := writables[j]
			if sandboxPathListsOverlap(a.paths, b.paths) {
				conflicts[a.id] = append(conflicts[a.id], b.id)
				conflicts[b.id] = append(conflicts[b.id], a.id)
			}
		}
	}
	return conflicts
}

// HasRWConflict reports whether nodeA and nodeB have overlapping writable paths.
func HasRWConflict(conflicts map[string][]string, nodeA, nodeB string) bool {
	if nodeA == nodeB {
		return true
	}
	return slices.Contains(conflicts[nodeA], nodeB)
}

// NodeRWPaths returns the normalized workspace-relative writable ("rw") mount
// paths for n. If n has a writable sandbox mode and declares no mounts at all,
// "." is returned.
func NodeRWPaths(n ResolvedNode) []string {
	if !n.IsWritable() {
		return nil
	}
	if len(n.Sandbox.Mounts) == 0 {
		return []string{"."}
	}
	var out []string
	seen := make(map[string]bool)
	for _, m := range n.Sandbox.Mounts {
		if !strings.EqualFold(strings.TrimSpace(m.Access), "rw") {
			continue
		}
		p := NormalizeMountPath(m.Path)
		if !seen[p] {
			seen[p] = true
			out = append(out, p)
		}
	}
	return out
}

// NormalizeMountPath cleans a workspace-relative sandbox mount path into slash form.
func NormalizeMountPath(raw string) string {
	p := strings.TrimSpace(raw)
	if p == "" {
		return "."
	}
	p = strings.ReplaceAll(p, "\\", "/")
	p = strings.TrimPrefix(p, "./")
	p = path.Clean(p)
	if p == "" || p == "/" {
		return "."
	}
	p = strings.TrimPrefix(p, "/")
	if p == "" {
		return "."
	}
	return p
}

// MountPathsOverlap reports whether two normalized relative mount paths intersect.
func MountPathsOverlap(a, b string) bool {
	a = NormalizeMountPath(a)
	b = NormalizeMountPath(b)
	if a == b || a == "." || b == "." {
		return true
	}
	return strings.HasPrefix(a, b+"/") || strings.HasPrefix(b, a+"/")
}

func sandboxPathListsOverlap(a, b []string) bool {
	for _, pa := range a {
		for _, pb := range b {
			if MountPathsOverlap(pa, pb) {
				return true
			}
		}
	}
	return false
}

// computeLoopBody computes the loop body S for a back-edge u -> v:
// all nodes reachable from v along forward edges that can also reach u along
// forward edges (0-step reachability is reflexive).
func computeLoopBody(nodeOrder []string, edges []DAGEdge, u, v string) map[string]bool {
	fwd := make(map[string][]string, len(nodeOrder))
	rev := make(map[string][]string, len(nodeOrder))
	for _, e := range edges {
		if e.BackEdge {
			continue
		}
		fwd[e.From] = append(fwd[e.From], e.To)
		rev[e.To] = append(rev[e.To], e.From)
	}

	fromV := bfsReach(v, fwd)
	if !fromV[u] {
		return nil
	}
	toU := bfsReach(u, rev)

	body := make(map[string]bool)
	for _, id := range nodeOrder {
		if fromV[id] && toU[id] {
			body[id] = true
		}
	}
	return body
}

func bfsReach(start string, adj map[string][]string) map[string]bool {
	visited := map[string]bool{start: true}
	queue := []string{start}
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
	return visited
}

func findForwardCycle(nodeOrder []string, fwdOut map[string][]string) []string {
	const (
		unvisited = 0
		visiting  = 1
		visited   = 2
	)
	color := make(map[string]int, len(nodeOrder))
	var stack []string
	stackPos := make(map[string]int, len(nodeOrder))

	var dfs func(u string) []string
	dfs = func(u string) []string {
		color[u] = visiting
		stackPos[u] = len(stack)
		stack = append(stack, u)
		for _, v := range fwdOut[u] {
			switch color[v] {
			case visiting:
				start := stackPos[v]
				cycle := make([]string, 0, len(stack)-start+1)
				cycle = append(cycle, stack[start:]...)
				cycle = append(cycle, v)
				return cycle
			case unvisited:
				if cycle := dfs(v); len(cycle) > 0 {
					return cycle
				}
			}
		}
		stack = stack[:len(stack)-1]
		delete(stackPos, u)
		color[u] = visited
		return nil
	}

	for _, id := range nodeOrder {
		if color[id] == unvisited {
			if cycle := dfs(id); len(cycle) > 0 {
				return cycle
			}
		}
	}
	return nil
}
