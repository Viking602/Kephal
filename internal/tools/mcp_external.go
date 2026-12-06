package tools

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/modelcontextprotocol/go-sdk/mcp"

	"kephal/internal/app"
	"kephal/internal/ipc"
	"kephal/internal/tern"
)

const (
	externalMCPInstructions = `Kephal headless DAG workflow orchestration tools:
- Use flow_list to discover available workflows and single-node plugins.
- Use flow_run to start a workflow or node; it returns immediately with status="started" and run_id.
- Use flow_wait to wait for completion (defaults to 50s with periodic progress updates), flow_status to inspect current state, flow_resolve to submit human gate decisions, and flow_cancel to stop a run.`

	defaultExternalWaitTimeout = 50 * time.Second
	defaultExternalProgressInt = 10 * time.Second
)

// ExternalMCPOptions configures `kephal mcp --external`.
type ExternalMCPOptions struct {
	Cwd                string
	CallerPaneID       string
	CallerThreadID     string
	Stderr             io.Writer
	DefaultWaitTimeout time.Duration
	ProgressInterval   time.Duration
	Now                func() time.Time
}

type dynamicToolSpec struct {
	Kind     string // "flow" or "node"
	TargetID string
	PropKeys map[string]struct{}
}

type externalMCPState struct {
	client       ipc.Client
	opts         ExternalMCPOptions
	dynamicTools map[string]dynamicToolSpec
}

func (s *externalMCPState) now() time.Time {
	if s.opts.Now != nil {
		return s.opts.Now()
	}
	return time.Now()
}

// ServeExternal runs the token-free external DAG MCP server over stdio.
// Authentication relies on the OS user-scoped IPC socket / Named Pipe ACL
// (same trust boundary as `kephal ctl`).
func ServeExternal(ctx context.Context, client ipc.Client, opts ExternalMCPOptions) error {
	server := newExternalMCPServer(ctx, client, opts)
	return server.Run(ctx, &mcp.StdioTransport{})
}

func newExternalMCPServer(ctx context.Context, client ipc.Client, opts ExternalMCPOptions) *mcp.Server {
	if opts.DefaultWaitTimeout <= 0 {
		opts.DefaultWaitTimeout = defaultExternalWaitTimeout
	}
	if opts.ProgressInterval <= 0 {
		opts.ProgressInterval = defaultExternalProgressInt
	}
	if opts.Stderr == nil {
		opts.Stderr = os.Stderr
	}

	caps := &mcp.ServerCapabilities{
		Tools: &mcp.ToolCapabilities{},
	}
	caps.AddExtension(MCPTasksExtensionID, map[string]any{})

	server := mcp.NewServer(
		&mcp.Implementation{Name: "kephal-dag", Version: "0.1.0"},
		&mcp.ServerOptions{
			Instructions: externalMCPInstructions,
			Capabilities: caps,
		},
	)
	state := &externalMCPState{
		client:       client,
		opts:         opts,
		dynamicTools: map[string]dynamicToolSpec{},
	}
	registerExternalGenericTools(server, state)
	registerExternalDynamicTools(ctx, server, state)
	registerExternalTasksExtension(server, state)
	return server
}

type externalFlowListInput struct {
	Cwd string `json:"cwd,omitempty" jsonschema:"Optional workspace directory to discover project-level flows and nodes"`
}

type externalFlowRunInput struct {
	ID    string            `json:"id" jsonschema:"Workflow or node plugin ID or package path"`
	Goal  string            `json:"goal" jsonschema:"Goal or task description for the workflow or node"`
	Props map[string]string `json:"props,omitempty" jsonschema:"Optional key-value properties for workflow parameters"`
	Cwd   string            `json:"cwd,omitempty" jsonschema:"Optional working directory (defaults to MCP server cwd)"`
}

type externalFlowWaitInput struct {
	RunID          string `json:"run_id" jsonschema:"DAG run ID returned by flow_run or flow_resolve"`
	WaitTimeoutSec int    `json:"wait_timeout_sec,omitempty" jsonschema:"Maximum seconds to wait before returning current state (default 50)"`
}

type externalFlowResolveInput struct {
	RunID  string `json:"run_id" jsonschema:"DAG run ID waiting on a human gate"`
	Port   string `json:"port" jsonschema:"Selected output port for the human gate"`
	NodeID string `json:"node_id,omitempty" jsonschema:"Optional waiting human node ID (auto-selected if only one)"`
	Note   string `json:"note,omitempty" jsonschema:"Optional operator note for the decision"`
}

type externalFlowStatusInput struct {
	RunID string `json:"run_id" jsonschema:"DAG run ID to inspect"`
}

type externalFlowCancelInput struct {
	RunID  string `json:"run_id" jsonschema:"DAG run ID to cancel"`
	Reason string `json:"reason,omitempty" jsonschema:"Optional cancellation reason"`
}

func resolveExternalCwd(override, fallback string) string {
	cwd := strings.TrimSpace(override)
	if cwd == "" {
		cwd = strings.TrimSpace(fallback)
	}
	if cwd == "" {
		cwd, _ = os.Getwd()
	}
	if cwd != "" {
		if abs, err := filepath.Abs(cwd); err == nil {
			cwd = abs
		}
	}
	return cwd
}

func inferMCPCallerAgentFromMetaAndSession(meta map[string]any, sess *mcp.ServerSession) string {
	var name string
	if meta != nil {
		if ci, ok := meta["io.modelcontextprotocol/clientInfo"].(map[string]any); ok {
			if n, ok := ci["name"].(string); ok && strings.TrimSpace(n) != "" {
				name = n
			}
		}
	}
	if name == "" && sess != nil {
		if ip := sess.InitializeParams(); ip != nil && ip.ClientInfo != nil {
			name = ip.ClientInfo.Name
		}
	}
	low := strings.ToLower(strings.TrimSpace(name))
	switch {
	case strings.Contains(low, "claude"):
		return "claude"
	case strings.Contains(low, "codex"):
		return "codex"
	case strings.Contains(low, "antigravity") || low == "agy":
		return "agy"
	case low == "pi" || strings.HasPrefix(low, "pi-") || strings.HasPrefix(low, "pi_"):
		return "pi"
	case strings.Contains(low, "dim"):
		return "dim"
	default:
		return strings.TrimSpace(name)
	}
}

func startExternalDAGTarget(ctx context.Context, client ipc.Client, opts ExternalMCPOptions, kind, target, goal string, props map[string]string, cwd, callerAgent string) (app.DAGRunSnapshotResult, error) {
	effCwd := resolveExternalCwd(cwd, opts.Cwd)
	if kind == "" {
		kind = "flow"
		var cat tern.Catalog
		if err := client.Call(ctx, "dag.catalog.list", "", app.DAGCatalogListParams{Cwd: effCwd}, &cat); err == nil {
			isFlow := false
			for _, f := range cat.Flows {
				if f.Workflow.ID == target {
					isFlow = true
					break
				}
			}
			if !isFlow {
				for _, n := range cat.Nodes {
					if n.Plugin.ID == target {
						kind = "node"
						break
					}
				}
			}
		}
	}

	var started app.DAGRunSnapshotResult
	err := client.Call(ctx, "dag.run.start", "", app.DAGRunStartParams{
		Kind:           kind,
		Target:         strings.TrimSpace(target),
		Goal:           goal,
		Props:          props,
		Cwd:            effCwd,
		CallerKind:     "mcp",
		CallerPaneID:   strings.TrimSpace(opts.CallerPaneID),
		CallerThreadID: strings.TrimSpace(opts.CallerThreadID),
		CallerAgent:    strings.TrimSpace(callerAgent),
	}, &started)
	if err != nil && kind == "flow" && strings.Contains(strings.ToLower(err.Error()), "not found") {
		var nodeStarted app.DAGRunSnapshotResult
		if nerr := client.Call(ctx, "dag.run.start", "", app.DAGRunStartParams{
			Kind:           "node",
			Target:         strings.TrimSpace(target),
			Goal:           goal,
			Props:          props,
			Cwd:            effCwd,
			CallerKind:     "mcp",
			CallerPaneID:   strings.TrimSpace(opts.CallerPaneID),
			CallerThreadID: strings.TrimSpace(opts.CallerThreadID),
			CallerAgent:    strings.TrimSpace(callerAgent),
		}, &nodeStarted); nerr == nil {
			return nodeStarted, nil
		}
	}
	return started, err
}

func registerExternalGenericTools(server *mcp.Server, state *externalMCPState) {
	client := state.client
	opts := state.opts
	// 1. flow_list
	mcp.AddTool(server, &mcp.Tool{
		Name:        "flow_list",
		Description: "List visible trusted workflows (flows) and reusable node plugins (nodes) with concise one-line summaries.",
		Annotations: &mcp.ToolAnnotations{ReadOnlyHint: true},
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in externalFlowListInput) (*mcp.CallToolResult, any, error) {
		var cat tern.Catalog
		if err := client.Call(ctx, "dag.catalog.list", "", app.DAGCatalogListParams{
			Cwd: resolveExternalCwd(in.Cwd, opts.Cwd),
		}, &cat); err != nil {
			return nil, nil, err
		}
		var b strings.Builder
		b.WriteString("Flows:\n")
		for _, f := range cat.Flows {
			desc := externalFirstNonEmpty(f.Summary, f.Workflow.Description, f.Workflow.Name)
			fmt.Fprintf(&b, "- %s (%s): %s\n", f.Workflow.ID, f.Source, externalOneLine(desc))
		}
		b.WriteString("Nodes:\n")
		for _, n := range cat.Nodes {
			desc := externalFirstNonEmpty(n.Summary, n.Plugin.Description, n.Plugin.Name)
			fmt.Fprintf(&b, "- %s (%s): %s\n", n.Plugin.ID, n.Source, externalOneLine(desc))
		}
		if len(cat.SkippedUntrusted) > 0 {
			b.WriteString("Untrusted (skipped; run `kephal flow trust <dir>` interactively):\n")
			for _, u := range cat.SkippedUntrusted {
				fmt.Fprintf(&b, "- %s %s (%s)\n", u.Kind, u.ID, u.Dir)
			}
		}
		return textToolResult(b.String()), nil, nil
	})

	// 2. flow_run
	mcp.AddTool(server, &mcp.Tool{
		Name:        "flow_run",
		Description: "Start a DAG workflow or single node plugin and immediately return status=\"started\" with run_id. Follow up with flow_wait(run_id).",
	}, func(ctx context.Context, req *mcp.CallToolRequest, in externalFlowRunInput) (*mcp.CallToolResult, any, error) {
		if strings.TrimSpace(in.ID) == "" {
			return nil, nil, errors.New("id is required")
		}
		var meta map[string]any
		var sess *mcp.ServerSession
		if req != nil {
			sess = req.Session
			if req.Params != nil {
				meta = req.Params.Meta
			}
		}
		callerAgent := inferMCPCallerAgentFromMetaAndSession(meta, sess)
		started, err := startExternalDAGTarget(ctx, client, opts, "", in.ID, in.Goal, in.Props, in.Cwd, callerAgent)
		if err != nil {
			return nil, nil, err
		}
		return textToolResult(fmt.Sprintf("status: started\nrun_id: %s\n", started.Run.ID)), nil, nil
	})

	// 3. flow_wait
	mcp.AddTool(server, &mcp.Tool{
		Name:        "flow_wait",
		Description: "Wait for a DAG run to reach completion or human gate handoff (default 50s with periodic progress notifications).",
		Annotations: &mcp.ToolAnnotations{ReadOnlyHint: true},
	}, func(ctx context.Context, req *mcp.CallToolRequest, in externalFlowWaitInput) (*mcp.CallToolResult, any, error) {
		runID := strings.TrimSpace(in.RunID)
		if runID == "" {
			return nil, nil, errors.New("run_id is required")
		}
		waitDur := opts.DefaultWaitTimeout
		if in.WaitTimeoutSec > 0 {
			waitDur = time.Duration(in.WaitTimeoutSec) * time.Second
		}
		deadline := time.Now().Add(waitDur)
		progressInt := opts.ProgressInterval
		var progressToken any
		if req != nil && req.Params != nil {
			progressToken = req.Params.GetProgressToken()
		}

		var lastSnap app.DAGRunSnapshotResult
		for {
			rem := time.Until(deadline)
			if rem <= 0 {
				if lastSnap.Run.ID == "" {
					_ = client.Call(ctx, "dag.run.get", "", app.DAGRunGetParams{RunID: runID}, &lastSnap)
				}
				return externalFinalToolResult(lastSnap), nil, nil
			}
			chunk := progressInt
			if rem < chunk {
				chunk = rem
			}
			chunkMs := max(int(chunk.Milliseconds()), 50)
			if chunkMs > 25000 {
				chunkMs = 25000
			}

			var snap app.DAGRunSnapshotResult
			if err := client.Call(ctx, "dag.run.wait", "", app.DAGRunWaitParams{
				RunID:  runID,
				WaitMs: chunkMs,
			}, &snap); err != nil {
				return nil, nil, err
			}
			lastSnap = snap

			st := tern.DAGRunExecState(strings.TrimSpace(snap.Run.State))
			if st.IsTerminal() || st == tern.RunInterrupted {
				return externalFinalToolResult(snap), nil, nil
			}
			if st == tern.RunWaitingHuman && !snap.TimedOut {
				return externalFinalToolResult(snap), nil, nil
			}

			if progressToken != nil && req != nil && req.Session != nil {
				pct, msg := summarizeDAGProgress(snap)
				_ = req.Session.NotifyProgress(ctx, &mcp.ProgressNotificationParams{
					ProgressToken: progressToken,
					Progress:      float64(pct),
					Total:         100,
					Message:       msg,
				})
			}

			if !time.Now().Before(deadline) {
				return externalFinalToolResult(snap), nil, nil
			}
		}
	})

	// 4. flow_resolve
	mcp.AddTool(server, &mcp.Tool{
		Name:        "flow_resolve",
		Description: "Submit a human gate port decision for a waiting_human DAG run and immediately return status=\"started\" with run_id.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in externalFlowResolveInput) (*mcp.CallToolResult, any, error) {
		runID := strings.TrimSpace(in.RunID)
		port := strings.TrimSpace(in.Port)
		if runID == "" || port == "" {
			return nil, nil, errors.New("run_id and port are required")
		}
		var snap app.DAGRunSnapshotResult
		if err := client.Call(ctx, "dag.run.resolve", "", app.DAGRunResolveParams{
			RunID:  runID,
			NodeID: strings.TrimSpace(in.NodeID),
			Port:   port,
			Note:   in.Note,
		}, &snap); err != nil {
			return nil, nil, err
		}
		return textToolResult(fmt.Sprintf("status: started\nrun_id: %s\n", snap.Run.ID)), nil, nil
	})

	// 5. flow_status
	mcp.AddTool(server, &mcp.Tool{
		Name:        "flow_status",
		Description: "Fetch the current snapshot and summary block for a DAG run.",
		Annotations: &mcp.ToolAnnotations{ReadOnlyHint: true},
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in externalFlowStatusInput) (*mcp.CallToolResult, any, error) {
		runID := strings.TrimSpace(in.RunID)
		if runID == "" {
			return nil, nil, errors.New("run_id is required")
		}
		var snap app.DAGRunSnapshotResult
		if err := client.Call(ctx, "dag.run.get", "", app.DAGRunGetParams{RunID: runID}, &snap); err != nil {
			return nil, nil, err
		}
		return textToolResult(app.FormatDAGRunResultText(app.BuildDAGRunResultOutput(snap))), nil, nil
	})

	// 6. flow_cancel
	mcp.AddTool(server, &mcp.Tool{
		Name:        "flow_cancel",
		Description: "Cancel an active or waiting_human DAG run.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in externalFlowCancelInput) (*mcp.CallToolResult, any, error) {
		runID := strings.TrimSpace(in.RunID)
		if runID == "" {
			return nil, nil, errors.New("run_id is required")
		}
		var snap app.DAGRunSnapshotResult
		if err := client.Call(ctx, "dag.run.cancel", "", app.DAGRunCancelParams{
			RunID:  runID,
			Reason: in.Reason,
		}, &snap); err != nil {
			return nil, nil, err
		}
		return textToolResult(fmt.Sprintf("status: cancelled\nrun_id: %s\n", snap.Run.ID)), nil, nil
	})
}

const (
	maxDynamicToolNameLen = 64
	maxDynamicToolDescLen = 300
)

func registerExternalDynamicTools(ctx context.Context, server *mcp.Server, state *externalMCPState) {
	if ctx == nil {
		ctx = context.Background()
	}
	var cat tern.Catalog
	if err := state.client.Call(ctx, "dag.catalog.list", "", app.DAGCatalogListParams{
		Cwd: resolveExternalCwd("", state.opts.Cwd),
	}, &cat); err != nil {
		fmt.Fprintf(state.opts.Stderr, "kephal mcp: failed to load catalog for dynamic tools: %v\n", err)
		return
	}

	used := map[string]bool{
		"flow_list":    true,
		"flow_run":     true,
		"flow_wait":    true,
		"flow_resolve": true,
		"flow_status":  true,
		"flow_cancel":  true,
	}

	registerOne := func(kind, targetID, summary, fallbackDesc, fallbackName string, props []tern.NodeProperty) {
		toolName := kind + "_" + strings.TrimSpace(targetID)
		if !isValidDynamicToolName(toolName) {
			fmt.Fprintf(state.opts.Stderr, "kephal mcp: skipping dynamic tool %q: name must match [A-Za-z0-9_-] and be <= %d chars\n", toolName, maxDynamicToolNameLen)
			return
		}
		if used[toolName] {
			fmt.Fprintf(state.opts.Stderr, "kephal mcp: skipping dynamic tool %q: collides with existing tool name\n", toolName)
			return
		}
		used[toolName] = true

		desc := truncateRunes(externalFirstNonEmpty(summary, fallbackDesc, fallbackName, toolName), maxDynamicToolDescLen)
		schema, propKeys := buildDynamicToolInputSchema(props)
		spec := dynamicToolSpec{
			Kind:     kind,
			TargetID: strings.TrimSpace(targetID),
			PropKeys: propKeys,
		}
		state.dynamicTools[toolName] = spec

		server.AddTool(&mcp.Tool{
			Name:        toolName,
			Description: desc,
			InputSchema: schema,
		}, func(callCtx context.Context, req *mcp.CallToolRequest) (*mcp.CallToolResult, error) {
			var rawArgs []byte
			if req != nil && req.Params != nil {
				rawArgs = req.Params.Arguments
			}
			goal, cwd, callProps, err := parseDynamicToolArguments(rawArgs, spec.PropKeys)
			if err != nil {
				return textErrorToolResult(err), nil
			}
			var meta map[string]any
			var sess *mcp.ServerSession
			if req != nil {
				sess = req.Session
				if req.Params != nil {
					meta = req.Params.Meta
				}
			}
			callerAgent := inferMCPCallerAgentFromMetaAndSession(meta, sess)
			started, err := startExternalDAGTarget(callCtx, state.client, state.opts, spec.Kind, spec.TargetID, goal, callProps, cwd, callerAgent)
			if err != nil {
				return textErrorToolResult(err), nil
			}
			return textToolResult(fmt.Sprintf("status: started\nrun_id: %s\n", started.Run.ID)), nil
		})
	}

	for _, f := range cat.Flows {
		if !f.Trusted || !f.MCPTool {
			continue
		}
		registerOne("flow", f.Workflow.ID, f.Summary, f.Workflow.Description, f.Workflow.Name, f.Workflow.Properties)
	}
	for _, n := range cat.Nodes {
		if !n.Trusted || !n.MCPTool {
			continue
		}
		registerOne("node", n.Plugin.ID, n.Summary, n.Plugin.Description, n.Plugin.Name, n.Plugin.Properties)
	}
}

func isValidDynamicToolName(name string) bool {
	if len(name) == 0 || len(name) > maxDynamicToolNameLen {
		return false
	}
	for i := 0; i < len(name); i++ {
		c := name[i]
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-') {
			return false
		}
	}
	return true
}

func truncateRunes(s string, maxRunes int) string {
	s = strings.TrimSpace(strings.ReplaceAll(s, "\r\n", "\n"))
	runes := []rune(s)
	if len(runes) <= maxRunes {
		return s
	}
	if maxRunes <= 3 {
		return string(runes[:maxRunes])
	}
	return strings.TrimSpace(string(runes[:maxRunes-3])) + "..."
}

func buildDynamicToolInputSchema(props []tern.NodeProperty) (map[string]any, map[string]struct{}) {
	propSchema := map[string]any{
		"goal": map[string]any{
			"type":        "string",
			"description": "Goal or task description",
		},
		"cwd": map[string]any{
			"type":        "string",
			"description": "Optional working directory (defaults to MCP server cwd)",
		},
		"props": map[string]any{
			"type":                 "object",
			"additionalProperties": map[string]any{"type": "string"},
			"description":          "Optional additional workflow or node properties",
		},
	}
	propKeys := make(map[string]struct{}, len(props))
	for _, p := range props {
		key := strings.TrimSpace(p.Name)
		if key == "" || key == "goal" || key == "cwd" || key == "props" {
			continue
		}
		propKeys[key] = struct{}{}
		entry := map[string]any{
			"description": externalFirstNonEmpty(p.Label, key),
		}
		switch strings.ToLower(strings.TrimSpace(p.Type)) {
		case "number":
			entry["type"] = "number"
			if def := strings.TrimSpace(p.Default); def != "" {
				if f, err := strconv.ParseFloat(def, 64); err == nil {
					entry["default"] = f
				}
			}
		case "boolean":
			entry["type"] = "boolean"
			if def := strings.TrimSpace(p.Default); def != "" {
				if b, err := strconv.ParseBool(def); err == nil {
					entry["default"] = b
				}
			}
		default:
			entry["type"] = "string"
			if def := strings.TrimSpace(p.Default); def != "" {
				entry["default"] = def
			}
		}
		propSchema[key] = entry
	}
	schema := map[string]any{
		"type":       "object",
		"properties": propSchema,
		"required":   []string{"goal"},
	}
	return schema, propKeys
}

func externalFinalToolResult(snap app.DAGRunSnapshotResult) *mcp.CallToolResult {
	out := app.BuildDAGRunResultOutput(snap)
	res := textToolResult(app.FormatDAGRunResultText(out))
	st := tern.DAGRunExecState(strings.TrimSpace(snap.Run.State))
	if st == tern.RunFailed || st == tern.RunInterrupted {
		res.IsError = true
	}
	return res
}

func textToolResult(text string) *mcp.CallToolResult {
	return &mcp.CallToolResult{
		Content: []mcp.Content{&mcp.TextContent{Text: text}},
	}
}

func summarizeDAGProgress(snap app.DAGRunSnapshotResult) (pct int, msg string) {
	var wf tern.ResolvedWorkflow
	if strings.TrimSpace(snap.Run.SnapshotJSON) != "" {
		_ = json.Unmarshal([]byte(snap.Run.SnapshotJSON), &wf)
	}
	nodeInfo := make(map[string]tern.ResolvedNode, len(wf.Nodes))
	for _, n := range wf.Nodes {
		nodeInfo[n.ID] = n
	}

	total := len(snap.Nodes)
	done := 0
	var active []string
	var waiting []string
	for _, ns := range snap.Nodes {
		st := tern.NodeExecState(ns.State)
		switch st {
		case tern.NodeDone, tern.NodeSkipped:
			done++
		case tern.NodeRunning, tern.NodeReady:
			rn := nodeInfo[ns.NodeID]
			title := externalFirstNonEmpty(rn.Title, ns.NodeID)
			if rn.MaxLoops > 1 && ns.Iterations > 0 {
				active = append(active, fmt.Sprintf("%s %s %d/%d", ns.NodeID, title, ns.Iterations, rn.MaxLoops))
			} else {
				active = append(active, fmt.Sprintf("%s %s", ns.NodeID, title))
			}
		case tern.NodeWaitingHuman:
			rn := nodeInfo[ns.NodeID]
			title := externalFirstNonEmpty(rn.Title, ns.NodeID)
			waiting = append(waiting, fmt.Sprintf("waiting_human: %s %s", ns.NodeID, title))
		}
	}
	if total > 0 {
		pct = min(max((done*100)/total, 0), 100)
	}
	switch {
	case len(waiting) > 0:
		msg = fmt.Sprintf("%s · %d%%", strings.Join(waiting, ", "), pct)
	case len(active) > 0:
		msg = fmt.Sprintf("%s · %d%%", strings.Join(active, ", "), pct)
	default:
		msg = fmt.Sprintf("%s · %d%%", snap.Run.State, pct)
	}
	return pct, msg
}

func externalFirstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if t := strings.TrimSpace(v); t != "" {
			return t
		}
	}
	return ""
}

func externalOneLine(s string) string {
	s = strings.TrimSpace(strings.ReplaceAll(s, "\r\n", "\n"))
	if idx := strings.IndexByte(s, '\n'); idx >= 0 {
		s = strings.TrimSpace(s[:idx])
	}
	return s
}
