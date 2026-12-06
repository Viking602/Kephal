package tern

import (
	"fmt"
	"maps"
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	"kephal/internal/domain"
)

// ResolvedNode is the effective, snapshot-ready node configuration created by
// merging a DAGNode instance with its referenced NodePlugin (if any).
type ResolvedNode struct {
	ID               string             `json:"id"`
	PluginID         string             `json:"plugin_id,omitempty"`
	Title            string             `json:"title"`
	Kind             string             `json:"kind"`
	Runner           string             `json:"runner"`
	RunnerKind       string             `json:"runner_kind"` // "agent", "exec", "jev", "human"
	Outputs          []string           `json:"outputs,omitempty"`
	Prompt           string             `json:"prompt,omitempty"`
	Command          []string           `json:"command,omitempty"`
	ScriptName       string             `json:"script_name,omitempty"`
	ScriptBody       string             `json:"script_body,omitempty"`
	PluginDir        string             `json:"plugin_dir,omitempty"`
	Sandbox          NodeSandbox        `json:"sandbox"`
	SandboxDefaulted bool               `json:"sandbox_defaulted,omitempty"`
	MinConfidence    float64            `json:"min_confidence,omitempty"`
	Properties       []NodeProperty     `json:"properties,omitempty"`
	PropValues       map[string]string  `json:"prop_values,omitempty"`
	Join             string             `json:"join,omitempty"`
	MaxLoops         int                `json:"max_loops,omitempty"`
	TimeoutSec       int                `json:"timeout_sec,omitempty"`
	Model            string             `json:"model,omitempty"`
	Effort           domain.EffortLevel `json:"effort,omitempty"`
	Extra            map[string]string  `json:"extra,omitempty"`
}

// EffectiveJoin returns the normalized join mode ("all" when unspecified).
func (n ResolvedNode) EffectiveJoin() string {
	j := strings.ToLower(strings.TrimSpace(n.Join))
	if j == "" {
		return "all"
	}
	return j
}

// EffectiveMaxLoops returns the loop iteration cap for this node (minimum 1).
func (n ResolvedNode) EffectiveMaxLoops() int {
	if n.MaxLoops < 1 {
		return 1
	}
	return n.MaxLoops
}

// IsReadOnly reports whether this node's sandbox prohibits workspace writes.
func (n ResolvedNode) IsReadOnly() bool {
	switch strings.ToLower(strings.TrimSpace(n.Sandbox.Mode)) {
	case "readonly", "blackboard":
		return true
	default:
		return false
	}
}

// IsWritable reports whether this node's sandbox permits workspace writes.
func (n ResolvedNode) IsWritable() bool {
	return !n.IsReadOnly()
}

// HasDegradedIsolation reports whether running this node on the host degrades
// its declared isolation ("container" mode or any "deny" mount).
func (n ResolvedNode) HasDegradedIsolation() bool {
	if strings.EqualFold(strings.TrimSpace(n.Sandbox.Mode), "container") {
		return true
	}
	for _, m := range n.Sandbox.Mounts {
		if strings.EqualFold(strings.TrimSpace(m.Access), "deny") {
			return true
		}
	}
	return false
}

// ResolvedWorkflow is the frozen execution snapshot for a DAG run, including
// resolved nodes and copies of referenced plugins.
type ResolvedWorkflow struct {
	Workflow DAGWorkflow           `json:"workflow"`
	Nodes    []ResolvedNode        `json:"nodes"`
	Plugins  map[string]NodePlugin `json:"plugins,omitempty"`
}

// NodeByID finds a resolved node by its identifier.
func (rw ResolvedWorkflow) NodeByID(id string) (ResolvedNode, bool) {
	for _, n := range rw.Nodes {
		if n.ID == id {
			return n, true
		}
	}
	return ResolvedNode{}, false
}

// HasDegradedIsolation reports whether any node in the workflow runs with
// degraded host isolation.
func (rw ResolvedWorkflow) HasDegradedIsolation() bool {
	for _, n := range rw.Nodes {
		if n.HasDegradedIsolation() {
			return true
		}
	}
	return false
}

// ResolveWorkflow merges every DAGNode instance in wf with its referenced
// NodePlugin from plugins and returns a self-contained ResolvedWorkflow snapshot.
func ResolveWorkflow(wf DAGWorkflow, plugins []NodePlugin) (ResolvedWorkflow, error) {
	byID := make(map[string]NodePlugin, len(plugins))
	for _, p := range plugins {
		if id := strings.TrimSpace(p.ID); id != "" {
			byID[id] = p
		}
	}

	out := ResolvedWorkflow{
		Workflow: cloneDAGWorkflow(wf),
		Nodes:    make([]ResolvedNode, 0, len(wf.Nodes)),
	}

	for _, node := range wf.Nodes {
		var (
			plugin    NodePlugin
			hasPlugin bool
		)
		pluginID := strings.TrimSpace(node.PluginID)
		if pluginID != "" {
			var ok bool
			plugin, ok = byID[pluginID]
			if !ok {
				return ResolvedWorkflow{}, fmt.Errorf("node %q references unknown plugin_id %q", node.ID, pluginID)
			}
			hasPlugin = true
			if out.Plugins == nil {
				out.Plugins = make(map[string]NodePlugin)
			}
			out.Plugins[pluginID] = cloneNodePlugin(plugin)
		}

		instRunner := strings.ToLower(strings.TrimSpace(node.Runner))
		instCat := RunnerCategory(instRunner, node.Kind)
		pluginKind := strings.ToLower(strings.TrimSpace(plugin.Runner.Kind))

		if hasPlugin && instRunner != "" && pluginKind != "" && instCat != "" && instCat != pluginKind {
			return ResolvedWorkflow{}, fmt.Errorf("node %q runner %q (%s) conflicts with plugin %q runner kind %q",
				node.ID, node.Runner, instCat, pluginID, plugin.Runner.Kind)
		}

		effRunner := instRunner
		if effRunner == "" && hasPlugin {
			effRunner = strings.ToLower(strings.TrimSpace(plugin.Runner.Runtime))
		}
		effKind := pluginKind
		if effKind == "" {
			effKind = RunnerCategory(effRunner, node.Kind)
		}
		if effRunner == "" {
			switch effKind {
			case "exec":
				effRunner = "shell"
			case "human":
				effRunner = "human"
			case "jev":
				effRunner = "mude-1.0"
			}
		}

		var outputs []string
		if len(node.Outputs) > 0 {
			outputs = slices.Clone(node.Outputs)
		} else if hasPlugin && len(plugin.Outputs) > 0 {
			outputs = slices.Clone(plugin.Outputs)
		}

		var propValues map[string]string
		if hasPlugin {
			for _, prop := range plugin.Properties {
				if prop.Name != "" && prop.Default != "" {
					if propValues == nil {
						propValues = make(map[string]string)
					}
					propValues[prop.Name] = prop.Default
				}
			}
		}
		for k, v := range node.PropValues {
			if propValues == nil {
				propValues = make(map[string]string)
			}
			propValues[k] = v
		}

		var minConf float64
		if hasPlugin {
			minConf = plugin.Runner.MinConfidence
		}
		if rawConf, ok := propValues["min_confidence"]; ok && strings.TrimSpace(rawConf) != "" {
			if parsed, err := strconv.ParseFloat(strings.TrimSpace(rawConf), 64); err == nil && parsed > 0 {
				minConf = parsed
			}
		}

		var (
			sandbox          NodeSandbox
			sandboxDefaulted bool
		)
		if node.SandboxCfg != nil {
			sandbox = cloneNodeSandbox(*node.SandboxCfg)
		} else if hasPlugin && (strings.TrimSpace(plugin.Sandbox.Mode) != "" || len(plugin.Sandbox.Mounts) > 0) {
			sandbox = cloneNodeSandbox(plugin.Sandbox)
		} else {
			sandbox = NodeSandbox{
				Mode:   "readonly",
				Mounts: []NodeMount{{Path: ".", Access: "ro"}},
			}
			sandboxDefaulted = true
		}

		rn := ResolvedNode{
			ID:               node.ID,
			PluginID:         pluginID,
			Title:            node.Title,
			Kind:             node.Kind,
			Runner:           effRunner,
			RunnerKind:       effKind,
			Outputs:          outputs,
			Sandbox:          sandbox,
			SandboxDefaulted: sandboxDefaulted,
			MinConfidence:    minConf,
			PropValues:       propValues,
			Join:             strings.TrimSpace(node.Join),
			MaxLoops:         node.MaxLoops,
			TimeoutSec:       node.TimeoutSec,
		}
		rn.Model = strings.TrimSpace(node.Model)
		rn.Effort = domain.EffortLevel(strings.TrimSpace(string(node.Effort)))
		if hasPlugin {
			if rn.Model == "" {
				rn.Model = strings.TrimSpace(plugin.Runner.Model)
			}
			if rn.Effort == "" {
				rn.Effort = domain.EffortLevel(strings.TrimSpace(string(plugin.Runner.Effort)))
			}
		}
		for _, src := range []map[string]string{plugin.Extra, node.Extra} {
			for k, v := range src {
				if k = strings.TrimSpace(k); k == "" {
					continue
				}
				if rn.Extra == nil {
					rn.Extra = make(map[string]string)
				}
				rn.Extra[k] = v
			}
		}
		if hasPlugin {
			rn.Properties = slices.Clone(plugin.Properties)
			rn.ScriptName = plugin.ScriptName
			rn.ScriptBody = plugin.ScriptBody
			rn.PluginDir = plugin.PluginDir
		}

		if effKind == "exec" {
			if strings.TrimSpace(node.Prompt) != "" {
				rn.Prompt = node.Prompt
			} else if hasPlugin && len(plugin.Runner.Command) > 0 {
				cmd := slices.Clone(plugin.Runner.Command)
				if scriptBase := filepath.Base(strings.TrimSpace(plugin.ScriptName)); scriptBase != "" && scriptBase != "." && plugin.PluginDir != "" {
					absScript := filepath.Join(plugin.PluginDir, scriptBase)
					for i, arg := range cmd {
						if arg == scriptBase || arg == "./"+scriptBase {
							cmd[i] = absScript
						}
					}
				}
				rn.Command = cmd
			}
		} else {
			if strings.TrimSpace(node.Prompt) != "" {
				rn.Prompt = node.Prompt
			} else if hasPlugin {
				rn.Prompt = plugin.ScriptBody
			}
		}

		out.Nodes = append(out.Nodes, rn)
	}

	return out, nil
}

// RunnerCategory classifies a node's runner (or, when empty, its kind) as
// "agent", "exec", "jev" or "human"; "" when unknown.
func RunnerCategory(runner, kind string) string {
	switch strings.ToLower(strings.TrimSpace(runner)) {
	case "claude", "codex", "agy", "pi", "dim":
		return "agent"
	case "shell", "exec", "container-exec":
		return "exec"
	case "mude-1.0", "openjev-9b", "jev":
		return "jev"
	case "human":
		return "human"
	case "":
		switch strings.ToLower(strings.TrimSpace(kind)) {
		case "exec", "shell":
			return "exec"
		case "jev", "judge":
			return "jev"
		case "gate":
			return "human"
		case "agent", "trigger", "verification":
			return "agent"
		}
	}
	return ""
}

func cloneNodeSandbox(sb NodeSandbox) NodeSandbox {
	out := sb
	if sb.Mounts != nil {
		out.Mounts = slices.Clone(sb.Mounts)
	}
	return out
}

func cloneNodePlugin(p NodePlugin) NodePlugin {
	out := p
	out.Inputs = slices.Clone(p.Inputs)
	out.Outputs = slices.Clone(p.Outputs)
	out.Properties = slices.Clone(p.Properties)
	out.Sandbox = cloneNodeSandbox(p.Sandbox)
	out.Runner.Command = slices.Clone(p.Runner.Command)
	out.Extra = maps.Clone(p.Extra)
	return out
}

func cloneDAGWorkflow(wf DAGWorkflow) DAGWorkflow {
	out := wf
	out.Properties = slices.Clone(wf.Properties)
	out.SuccessPorts = slices.Clone(wf.SuccessPorts)
	out.Edges = slices.Clone(wf.Edges)
	out.Nodes = make([]DAGNode, len(wf.Nodes))
	for i, n := range wf.Nodes {
		cp := n
		cp.Outputs = slices.Clone(n.Outputs)
		if n.SandboxCfg != nil {
			sb := cloneNodeSandbox(*n.SandboxCfg)
			cp.SandboxCfg = &sb
		}
		if n.PropValues != nil {
			cp.PropValues = maps.Clone(n.PropValues)
		}
		cp.Extra = maps.Clone(n.Extra)
		out.Nodes[i] = cp
	}
	return out
}
