package app

import (
	"fmt"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/store"
	"kephal/internal/tern"
)

// DAGRunResultOutput is the structured summary payload shared between CLI
// (`kephal flow`) and external MCP (`kephal mcp --external`) per Design 9.1.
type DAGRunResultOutput struct {
	Status         string   `json:"status"`
	RunID          string   `json:"run_id"`
	Ports          []string `json:"ports,omitempty"`
	Duration       string   `json:"duration,omitempty"`
	NodesExecuted  int      `json:"nodes_executed,omitempty"`
	Retries        int      `json:"retries,omitempty"`
	Summary        string   `json:"summary,omitempty"`
	Artifacts      []string `json:"artifacts,omitempty"`
	BlockedNode    string   `json:"blocked_node,omitempty"`
	AvailablePorts []string `json:"available_ports,omitempty"`
	ActiveNodes    []string `json:"active_nodes,omitempty"`
	FailedNode     string   `json:"failed_node,omitempty"`
	Error          string   `json:"error,omitempty"`
	Output         string   `json:"output,omitempty"`
	ResumeCmd      string   `json:"resume_cmd,omitempty"`
	Details        string   `json:"details,omitempty"`
	Warnings       []string `json:"warnings,omitempty"`
}

// BuildDAGRunResultOutput builds the canonical Design 9.1 summary payload from a snapshot.
func BuildDAGRunResultOutput(snap DAGRunSnapshotResult) DAGRunResultOutput {
	var wf tern.ResolvedWorkflow
	if strings.TrimSpace(snap.Run.SnapshotJSON) != "" {
		_ = json.Unmarshal([]byte(snap.Run.SnapshotJSON), &wf)
	}
	nodeInfo := make(map[string]tern.ResolvedNode, len(wf.Nodes))
	for _, n := range wf.Nodes {
		nodeInfo[n.ID] = n
	}

	state := tern.DAGRunExecState(strings.TrimSpace(snap.Run.State))
	out := DAGRunResultOutput{
		Status:   string(state),
		RunID:    snap.Run.ID,
		Warnings: snap.Warnings,
	}

	switch state {
	case tern.RunCompleted:
		var ports []string
		if strings.TrimSpace(snap.Run.TerminalPortsJSON) != "" {
			_ = json.Unmarshal([]byte(snap.Run.TerminalPortsJSON), &ports)
		}
		out.Ports = ports
		executed, retries := CountDAGExecutedAndRetries(snap)
		out.NodesExecuted = executed
		out.Retries = retries
		out.Duration = FormatDAGDuration(snap.Run.CreatedAt, snap.Run.EndedAt)
		out.Summary = strings.TrimSpace(snap.Run.Summary)
		out.Artifacts = CollectDAGRunArtifacts(snap)

	case tern.RunWaitingHuman:
		var blockedNode store.DAGNodeStateRecord
		found := false
		for _, ns := range snap.Nodes {
			if ns.State == string(tern.NodeWaitingHuman) {
				blockedNode = ns
				found = true
				break
			}
		}
		if found {
			rn := nodeInfo[blockedNode.NodeID]
			title := rn.Title
			if title == "" {
				title = blockedNode.NodeID
			}
			out.BlockedNode = fmt.Sprintf("%s (%s)", blockedNode.NodeID, title)
			out.AvailablePorts = slices.Clone(rn.Outputs)
			out.Summary = strings.TrimSpace(blockedNode.LastSummary)
			portHint := "<port>"
			if len(rn.Outputs) > 0 {
				portHint = "<" + strings.Join(rn.Outputs, "|") + ">"
			}
			out.ResumeCmd = fmt.Sprintf("kephal flow resolve %s %s --port %s --wait", snap.Run.ID, blockedNode.NodeID, portHint)
		} else {
			out.ResumeCmd = fmt.Sprintf("kephal flow resolve %s --port <port> --wait", snap.Run.ID)
		}
		if snap.Run.RunDir != "" {
			out.Details = displayDAGRunPath(snap.Run.Cwd, filepath.Join(snap.Run.RunDir, "run.json"))
		}

	case tern.RunRunning, tern.RunPending:
		out.Status = string(tern.RunRunning)
		for _, ns := range snap.Nodes {
			if ns.State == string(tern.NodeRunning) || ns.State == string(tern.NodeReady) {
				rn := nodeInfo[ns.NodeID]
				title := rn.Title
				if title == "" {
					title = ns.NodeID
				}
				if rn.MaxLoops > 0 && ns.Iterations > 0 {
					out.ActiveNodes = append(out.ActiveNodes, fmt.Sprintf("%s (%s, iteration %d/%d)", ns.NodeID, title, ns.Iterations, rn.MaxLoops))
				} else {
					out.ActiveNodes = append(out.ActiveNodes, fmt.Sprintf("%s (%s)", ns.NodeID, title))
				}
			}
		}
		out.ResumeCmd = fmt.Sprintf("kephal flow wait %s", snap.Run.ID)

	default:
		out.Error = strings.TrimSpace(snap.Run.Error)
		for _, ns := range snap.Nodes {
			if ns.State == string(tern.NodeFailed) || ns.State == string(tern.NodeInterrupted) {
				rn := nodeInfo[ns.NodeID]
				title := rn.Title
				if title == "" {
					title = ns.NodeID
				}
				out.FailedNode = fmt.Sprintf("%s (%s)", ns.NodeID, title)
				if out.Summary == "" {
					out.Summary = strings.TrimSpace(ns.LastSummary)
				}
				if ns.LastOutputRel != "" && snap.Run.RunDir != "" {
					out.Output = displayDAGRunPath(snap.Run.Cwd, filepath.Join(snap.Run.RunDir, ns.LastOutputRel))
				}
				break
			}
		}
		if out.Output == "" {
			for i := len(snap.Attempts) - 1; i >= 0; i-- {
				att := snap.Attempts[i]
				if att.OutputRel != "" && snap.Run.RunDir != "" {
					out.Output = displayDAGRunPath(snap.Run.Cwd, filepath.Join(snap.Run.RunDir, att.OutputRel))
					if out.Error == "" && att.Error != "" {
						out.Error = att.Error
					}
					break
				}
			}
		}
		if state == tern.RunInterrupted {
			out.ResumeCmd = fmt.Sprintf("kephal flow resume %s --retry-interrupted --wait", snap.Run.ID)
		}
		if state == tern.RunFailed {
			for _, ns := range snap.Nodes {
				if ns.State == string(tern.NodeFailed) {
					out.ResumeCmd = fmt.Sprintf("kephal flow resume %s --retry-failed --wait", snap.Run.ID)
					break
				}
			}
		}
	}
	return out
}

// FormatDAGRunResultText renders a DAGRunResultOutput in the exact concise text
// format defined by Design 9.1.
func FormatDAGRunResultText(out DAGRunResultOutput) string {
	var b strings.Builder
	fmt.Fprintf(&b, "status: %s\n", out.Status)
	fmt.Fprintf(&b, "run_id: %s\n", out.RunID)
	switch out.Status {
	case string(tern.RunCompleted):
		if len(out.Ports) > 0 {
			fmt.Fprintf(&b, "ports: %s\n", strings.Join(out.Ports, ", "))
		}
		retryWord := "retries"
		if out.Retries == 1 {
			retryWord = "retry"
		}
		fmt.Fprintf(&b, "duration: %s (nodes: %d executed, %d %s)\n", out.Duration, out.NodesExecuted, out.Retries, retryWord)
		writeDAGMultilineField(&b, "summary", out.Summary)
		if len(out.Artifacts) > 0 {
			b.WriteString("artifacts:\n")
			for _, a := range out.Artifacts {
				fmt.Fprintf(&b, "  - %s\n", a)
			}
		}
	case string(tern.RunWaitingHuman):
		if out.BlockedNode != "" {
			fmt.Fprintf(&b, "blocked_node: %s\n", out.BlockedNode)
		}
		if len(out.AvailablePorts) > 0 {
			fmt.Fprintf(&b, "available_ports: [%s]\n", strings.Join(out.AvailablePorts, ", "))
		}
		writeDAGMultilineField(&b, "summary", out.Summary)
		if out.ResumeCmd != "" {
			fmt.Fprintf(&b, "resume_cmd: %s\n", out.ResumeCmd)
		}
		if out.Details != "" {
			fmt.Fprintf(&b, "details: %s\n", out.Details)
		}
	case string(tern.RunRunning):
		if len(out.ActiveNodes) > 0 {
			fmt.Fprintf(&b, "active_nodes: %s\n", strings.Join(out.ActiveNodes, ", "))
		}
		if out.ResumeCmd != "" {
			fmt.Fprintf(&b, "resume_cmd: %s\n", out.ResumeCmd)
		}
	default:
		if out.FailedNode != "" {
			fmt.Fprintf(&b, "failed_node: %s\n", out.FailedNode)
		}
		if out.Error != "" {
			fmt.Fprintf(&b, "error: %s\n", out.Error)
		}
		writeDAGMultilineField(&b, "summary", out.Summary)
		if out.Output != "" {
			fmt.Fprintf(&b, "output: %s\n", out.Output)
		}
		if out.ResumeCmd != "" {
			fmt.Fprintf(&b, "resume_cmd: %s\n", out.ResumeCmd)
		}
	}
	if len(out.Warnings) > 0 {
		b.WriteString("warnings:\n")
		for _, warn := range out.Warnings {
			fmt.Fprintf(&b, "  - %s\n", warn)
		}
	}
	return b.String()
}

func writeDAGMultilineField(b *strings.Builder, key, val string) {
	val = strings.TrimSpace(val)
	if val == "" {
		return
	}
	fmt.Fprintf(b, "%s: |\n", key)
	for _, line := range strings.Split(strings.ReplaceAll(val, "\r\n", "\n"), "\n") {
		fmt.Fprintf(b, "  %s\n", line)
	}
}

func CountDAGExecutedAndRetries(snap DAGRunSnapshotResult) (executed int, retries int) {
	for _, ns := range snap.Nodes {
		if ns.Attempts > 0 {
			executed++
		}
	}
	byNodeIter := make(map[string]int)
	for _, att := range snap.Attempts {
		key := fmt.Sprintf("%s#%d", att.NodeID, max(att.Iteration, 1))
		byNodeIter[key]++
	}
	for _, count := range byNodeIter {
		if count > 1 {
			retries += count - 1
		}
	}
	return executed, retries
}

func FormatDAGDuration(createdAt int64, endedAt *int64) string {
	var end int64
	if endedAt != nil {
		end = *endedAt
	} else {
		end = time.Now().Unix()
	}
	if end <= createdAt {
		return "0s"
	}
	return (time.Duration(end-createdAt) * time.Second).String()
}

func CollectDAGRunArtifacts(snap DAGRunSnapshotResult) []string {
	var out []string
	add := func(p string) {
		p = strings.TrimSpace(p)
		if p == "" {
			return
		}
		if snap.Run.RunDir != "" && !filepath.IsAbs(p) {
			p = displayDAGRunPath(snap.Run.Cwd, filepath.Join(snap.Run.RunDir, p))
		}
		if !slices.Contains(out, p) {
			out = append(out, p)
		}
	}
	for _, att := range snap.Attempts {
		if att.State != "done" {
			continue
		}
		if strings.TrimSpace(att.ArtifactsJSON) != "" && att.ArtifactsJSON != "[]" {
			var arts []string
			if json.Unmarshal([]byte(att.ArtifactsJSON), &arts) == nil {
				for _, a := range arts {
					add(a)
				}
			}
		}
	}
	return out
}

func displayDAGRunPath(cwd, fullPath string) string {
	if cwd != "" {
		if rel, err := filepath.Rel(cwd, fullPath); err == nil && !strings.HasPrefix(rel, "..") {
			return filepath.ToSlash(rel)
		}
	}
	return filepath.ToSlash(fullPath)
}
