package tools

import (
	"context"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/modelcontextprotocol/go-sdk/mcp"

	"kephal/internal/app"
	"kephal/internal/tern"
)

const (
	// MCPTasksExtensionID is the official MCP Tasks extension identifier (SEP-2663 / ext-tasks).
	MCPTasksExtensionID       = "io.modelcontextprotocol/tasks"
	defaultTaskPollIntervalMs = 5000
)

// CreateTaskResult is returned polymorphically by tools/call when the client
// declares the io.modelcontextprotocol/tasks extension.
type CreateTaskResult struct {
	mcp.ResultBase
	ResultType     string `json:"resultType"`
	TaskID         string `json:"taskId"`
	Status         string `json:"status"`
	StatusMessage  string `json:"statusMessage,omitempty"`
	CreatedAt      string `json:"createdAt"`
	LastUpdatedAt  string `json:"lastUpdatedAt"`
	TTLMs          *int64 `json:"ttlMs"`
	PollIntervalMs int    `json:"pollIntervalMs,omitempty"`
}

// GetTaskParams is the request payload for tasks/get.
type GetTaskParams struct {
	mcp.ParamsBase
	TaskID string `json:"taskId"`
}

// GetTaskResult is the response payload for tasks/get.
// When terminal (completed, failed, cancelled), Result holds the underlying CallToolResult.
type GetTaskResult struct {
	mcp.ResultBase
	ResultType     string              `json:"resultType"`
	TaskID         string              `json:"taskId"`
	Status         string              `json:"status"`
	StatusMessage  string              `json:"statusMessage,omitempty"`
	Result         *mcp.CallToolResult `json:"result,omitempty"`
	CreatedAt      string              `json:"createdAt"`
	LastUpdatedAt  string              `json:"lastUpdatedAt"`
	TTLMs          *int64              `json:"ttlMs"`
	PollIntervalMs int                 `json:"pollIntervalMs,omitempty"`
}

// CancelTaskParams is the request payload for tasks/cancel.
type CancelTaskParams struct {
	mcp.ParamsBase
	TaskID string `json:"taskId"`
	Reason string `json:"reason,omitempty"`
}

// CancelTaskResult is the response payload for tasks/cancel.
type CancelTaskResult struct {
	mcp.ResultBase
	TaskID        string `json:"taskId"`
	Status        string `json:"status"`
	StatusMessage string `json:"statusMessage,omitempty"`
	CreatedAt     string `json:"createdAt"`
	LastUpdatedAt string `json:"lastUpdatedAt"`
	TTLMs         *int64 `json:"ttlMs"`
}

// UpdateTaskParams is the request payload for tasks/update.
type UpdateTaskParams struct {
	mcp.ParamsBase
	TaskID         string         `json:"taskId"`
	InputResponses map[string]any `json:"inputResponses,omitempty"`
}

// UpdateTaskResult is the response payload for tasks/update.
type UpdateTaskResult = GetTaskResult

func registerExternalTasksExtension(server *mcp.Server, state *externalMCPState) {
	// Stateless tasks/get -> daemon dag.run.get.
	_ = mcp.AddReceivingCustomMethod(server, "tasks/get",
		func(ctx context.Context, _ *mcp.ServerSession, params *GetTaskParams) (*GetTaskResult, error) {
			if params == nil {
				return nil, errors.New("taskId is required")
			}
			runID, _, err := parseTaskID(params.TaskID)
			if err != nil {
				return nil, err
			}
			var snap app.DAGRunSnapshotResult
			if err := state.client.Call(ctx, "dag.run.get", "", app.DAGRunGetParams{RunID: runID}, &snap); err != nil {
				return nil, err
			}
			return buildGetTaskResult(params.TaskID, snap, state.now()), nil
		},
	)

	// Stateless tasks/cancel -> daemon dag.run.cancel.
	_ = mcp.AddReceivingCustomMethod(server, "tasks/cancel",
		func(ctx context.Context, _ *mcp.ServerSession, params *CancelTaskParams) (*CancelTaskResult, error) {
			if params == nil {
				return nil, errors.New("taskId is required")
			}
			runID, _, err := parseTaskID(params.TaskID)
			if err != nil {
				return nil, err
			}
			var snap app.DAGRunSnapshotResult
			if err := state.client.Call(ctx, "dag.run.cancel", "", app.DAGRunCancelParams{
				RunID:  runID,
				Reason: params.Reason,
			}, &snap); err != nil {
				return nil, err
			}
			now := state.now()
			return &CancelTaskResult{
				TaskID:        params.TaskID,
				Status:        "cancelled",
				StatusMessage: externalFirstNonEmpty(snap.Run.Error, "cancelled"),
				CreatedAt:     formatTaskTimestamp(snap.Run.CreatedAt, now),
				LastUpdatedAt: formatTaskTimestamp(snap.Run.UpdatedAt, now),
				TTLMs:         nil,
			}, nil
		},
	)

	// Stateless tasks/update: optional input_required/elicitation is intentionally disabled;
	// validate taskId against daemon and reject unexpected inputResponses cleanly.
	_ = mcp.AddReceivingCustomMethod(server, "tasks/update",
		func(ctx context.Context, _ *mcp.ServerSession, params *UpdateTaskParams) (*UpdateTaskResult, error) {
			if params == nil {
				return nil, errors.New("taskId is required")
			}
			runID, _, err := parseTaskID(params.TaskID)
			if err != nil {
				return nil, err
			}
			var snap app.DAGRunSnapshotResult
			if err := state.client.Call(ctx, "dag.run.get", "", app.DAGRunGetParams{RunID: runID}, &snap); err != nil {
				return nil, err
			}
			if len(params.InputResponses) > 0 {
				return nil, errors.New("task is not waiting for input_required elicitation; use flow_resolve for human gates")
			}
			return buildGetTaskResult(params.TaskID, snap, state.now()), nil
		},
	)

	// Receiving middleware: when the client opted into io.modelcontextprotocol/tasks,
	// tools/call for flow_run, flow_resolve, and dynamic flow_*/node_* tools returns
	// a polymorphic CreateTaskResult instead of the plain "status: started" CallToolResult.
	server.AddReceivingMiddleware(func(next mcp.MethodHandler) mcp.MethodHandler {
		return func(ctx context.Context, method string, req mcp.Request) (mcp.Result, error) {
			if method != "tools/call" {
				return next(ctx, method, req)
			}
			callReq, ok := req.(*mcp.ServerRequest[*mcp.CallToolParamsRaw])
			if !ok || callReq == nil || callReq.Params == nil {
				return next(ctx, method, req)
			}
			if !clientSupportsTasks(callReq) {
				return next(ctx, method, req)
			}
			name := strings.TrimSpace(callReq.Params.Name)
			callerAgent := inferMCPCallerAgentFromMetaAndSession(callReq.Params.Meta, callReq.Session)
			switch {
			case name == "flow_run":
				return handleTaskFlowRun(ctx, state, callReq.Params.Arguments, callerAgent)
			case name == "flow_resolve":
				return handleTaskFlowResolve(ctx, state, callReq.Params.Arguments)
			default:
				if spec, ok := state.dynamicTools[name]; ok {
					return handleTaskDynamicTool(ctx, state, spec, callReq.Params.Arguments, callerAgent)
				}
				return next(ctx, method, req)
			}
		}
	})
}

func clientSupportsTasks(req *mcp.ServerRequest[*mcp.CallToolParamsRaw]) bool {
	if req == nil {
		return false
	}
	if req.Params != nil && req.Params.Meta != nil {
		if _, ok := req.Params.Meta[MCPTasksExtensionID]; ok {
			return true
		}
		if cc, ok := req.Params.Meta["io.modelcontextprotocol/clientCapabilities"].(map[string]any); ok {
			if exts, ok := cc["extensions"].(map[string]any); ok {
				if _, ok := exts[MCPTasksExtensionID]; ok {
					return true
				}
			}
			// Per-call clientCapabilities (MCP 2026-07-28 stateless mode, e.g. Claude Code
			// 2.1.337) is authoritative for this tools/call: when it omits tasks, return a
			// standard CallToolResult instead of a polymorphic CreateTaskResult.
			return false
		}
	}
	if req.Session != nil {
		if initParams := req.Session.InitializeParams(); initParams != nil && initParams.Capabilities != nil {
			if _, ok := initParams.Capabilities.Extensions[MCPTasksExtensionID]; ok {
				return true
			}
		}
	}
	return false
}

func handleTaskFlowRun(ctx context.Context, state *externalMCPState, rawArgs []byte, callerAgent string) (mcp.Result, error) {
	var in externalFlowRunInput
	if len(rawArgs) > 0 {
		if err := json.Unmarshal(rawArgs, &in); err != nil {
			return textErrorToolResult(fmt.Errorf("invalid flow_run arguments: %w", err)), nil
		}
	}
	if strings.TrimSpace(in.ID) == "" {
		return textErrorToolResult(errors.New("id is required")), nil
	}
	started, err := startExternalDAGTarget(ctx, state.client, state.opts, "", in.ID, in.Goal, in.Props, in.Cwd, callerAgent)
	if err != nil {
		return textErrorToolResult(err), nil
	}
	return buildCreateTaskResult(started, 1, state.now()), nil
}

func handleTaskFlowResolve(ctx context.Context, state *externalMCPState, rawArgs []byte) (mcp.Result, error) {
	var in externalFlowResolveInput
	if len(rawArgs) > 0 {
		if err := json.Unmarshal(rawArgs, &in); err != nil {
			return textErrorToolResult(fmt.Errorf("invalid flow_resolve arguments: %w", err)), nil
		}
	}
	runID := strings.TrimSpace(in.RunID)
	port := strings.TrimSpace(in.Port)
	if runID == "" || port == "" {
		return textErrorToolResult(errors.New("run_id and port are required")), nil
	}
	var snap app.DAGRunSnapshotResult
	if err := state.client.Call(ctx, "dag.run.resolve", "", app.DAGRunResolveParams{
		RunID:  runID,
		NodeID: strings.TrimSpace(in.NodeID),
		Port:   port,
		Note:   in.Note,
	}, &snap); err != nil {
		return textErrorToolResult(err), nil
	}
	seq := deriveResolveTaskSeq(snap)
	return buildCreateTaskResult(snap, seq, state.now()), nil
}

func handleTaskDynamicTool(ctx context.Context, state *externalMCPState, spec dynamicToolSpec, rawArgs []byte, callerAgent string) (mcp.Result, error) {
	goal, cwd, props, err := parseDynamicToolArguments(rawArgs, spec.PropKeys)
	if err != nil {
		return textErrorToolResult(err), nil
	}
	started, err := startExternalDAGTarget(ctx, state.client, state.opts, spec.Kind, spec.TargetID, goal, props, cwd, callerAgent)
	if err != nil {
		return textErrorToolResult(err), nil
	}
	return buildCreateTaskResult(started, 1, state.now()), nil
}

func parseDynamicToolArguments(rawArgs []byte, propKeys map[string]struct{}) (goal, cwd string, props map[string]string, err error) {
	if len(rawArgs) == 0 {
		return "", "", nil, nil
	}
	var m map[string]any
	if err := json.Unmarshal(rawArgs, &m); err != nil {
		return "", "", nil, fmt.Errorf("invalid tool arguments: %w", err)
	}
	props = map[string]string{}
	if rawProps, ok := m["props"].(map[string]any); ok {
		for k, v := range rawProps {
			props[k] = fmt.Sprint(v)
		}
	}
	for k, v := range m {
		switch k {
		case "goal":
			if s, ok := v.(string); ok {
				goal = s
			} else if v != nil {
				goal = fmt.Sprint(v)
			}
		case "cwd":
			if s, ok := v.(string); ok {
				cwd = s
			}
		case "props":
			// already merged above
		default:
			if len(propKeys) == 0 {
				if v != nil {
					props[k] = fmt.Sprint(v)
				}
			} else if _, allowed := propKeys[k]; allowed && v != nil {
				props[k] = fmt.Sprint(v)
			}
		}
	}
	if len(props) == 0 {
		props = nil
	}
	return goal, cwd, props, nil
}

func textErrorToolResult(err error) *mcp.CallToolResult {
	res := textToolResult(err.Error())
	res.IsError = true
	return res
}

func formatTaskID(runID string, seq int) string {
	if seq < 1 {
		seq = 1
	}
	return fmt.Sprintf("%s:%d", strings.TrimSpace(runID), seq)
}

func parseTaskID(taskID string) (runID string, seq int, err error) {
	taskID = strings.TrimSpace(taskID)
	idx := strings.LastIndexByte(taskID, ':')
	if idx <= 0 || idx >= len(taskID)-1 {
		return "", 0, fmt.Errorf("invalid taskId %q: expected <run_id>:<seq>", taskID)
	}
	runID = strings.TrimSpace(taskID[:idx])
	seq, err = strconv.Atoi(strings.TrimSpace(taskID[idx+1:]))
	if err != nil || seq < 1 || runID == "" {
		return "", 0, fmt.Errorf("invalid taskId %q: expected <run_id>:<positive-int>", taskID)
	}
	return runID, seq, nil
}

func deriveResolveTaskSeq(snap app.DAGRunSnapshotResult) int {
	// Derive a strictly positive sequence > 1 purely from persisted daemon state.
	seq := len(snap.Attempts) + 1
	doneNodes := 0
	for _, n := range snap.Nodes {
		if tern.NodeExecState(n.State) == tern.NodeDone {
			doneNodes++
		}
	}
	if doneNodes+1 > seq {
		seq = doneNodes + 1
	}
	if seq < 2 {
		seq = 2
	}
	return seq
}

func buildCreateTaskResult(snap app.DAGRunSnapshotResult, seq int, now time.Time) *CreateTaskResult {
	_, msg := summarizeDAGProgress(snap)
	return &CreateTaskResult{
		ResultType:     "task",
		TaskID:         formatTaskID(snap.Run.ID, seq),
		Status:         "working",
		StatusMessage:  msg,
		CreatedAt:      formatTaskTimestamp(snap.Run.CreatedAt, now),
		LastUpdatedAt:  formatTaskTimestamp(snap.Run.UpdatedAt, now),
		TTLMs:          nil,
		PollIntervalMs: defaultTaskPollIntervalMs,
	}
}

func buildGetTaskResult(taskID string, snap app.DAGRunSnapshotResult, now time.Time) *GetTaskResult {
	_, msg := summarizeDAGProgress(snap)
	createdAt := formatTaskTimestamp(snap.Run.CreatedAt, now)
	updatedAt := formatTaskTimestamp(snap.Run.UpdatedAt, now)
	st := tern.DAGRunExecState(strings.TrimSpace(snap.Run.State))

	switch st {
	case tern.RunRunning:
		return &GetTaskResult{
			ResultType:     "task",
			TaskID:         taskID,
			Status:         "working",
			StatusMessage:  msg,
			CreatedAt:      createdAt,
			LastUpdatedAt:  updatedAt,
			TTLMs:          nil,
			PollIntervalMs: defaultTaskPollIntervalMs,
		}

	case tern.RunWaitingHuman:
		if isHumanGateTimedOut(snap, now) {
			// Scheme B: complete the task with a waiting_human handoff block so the caller
			// can ask the user and subsequently invoke flow_resolve for a fresh task handle.
			out := app.BuildDAGRunResultOutput(snap)
			return &GetTaskResult{
				ResultType:    "complete",
				TaskID:        taskID,
				Status:        "completed",
				StatusMessage: msg,
				Result:        textToolResult(app.FormatDAGRunResultText(out)),
				CreatedAt:     createdAt,
				LastUpdatedAt: updatedAt,
				TTLMs:         nil,
			}
		}
		// Scheme A: stay working while waiting for GUI/CLI human resolution.
		return &GetTaskResult{
			ResultType:     "task",
			TaskID:         taskID,
			Status:         "working",
			StatusMessage:  msg,
			CreatedAt:      createdAt,
			LastUpdatedAt:  updatedAt,
			TTLMs:          nil,
			PollIntervalMs: defaultTaskPollIntervalMs,
		}

	case tern.RunCompleted:
		out := app.BuildDAGRunResultOutput(snap)
		return &GetTaskResult{
			ResultType:    "complete",
			TaskID:        taskID,
			Status:        "completed",
			StatusMessage: msg,
			Result:        textToolResult(app.FormatDAGRunResultText(out)),
			CreatedAt:     createdAt,
			LastUpdatedAt: updatedAt,
			TTLMs:         nil,
		}

	case tern.RunFailed, tern.RunInterrupted:
		return &GetTaskResult{
			ResultType:    "complete",
			TaskID:        taskID,
			Status:        "failed",
			StatusMessage: externalFirstNonEmpty(snap.Run.Error, msg),
			Result:        externalFinalToolResult(snap),
			CreatedAt:     createdAt,
			LastUpdatedAt: updatedAt,
			TTLMs:         nil,
		}

	case tern.RunCancelled:
		out := app.BuildDAGRunResultOutput(snap)
		return &GetTaskResult{
			ResultType:    "complete",
			TaskID:        taskID,
			Status:        "cancelled",
			StatusMessage: externalFirstNonEmpty(snap.Run.Error, "cancelled"),
			Result:        textToolResult(app.FormatDAGRunResultText(out)),
			CreatedAt:     createdAt,
			LastUpdatedAt: updatedAt,
			TTLMs:         nil,
		}

	default:
		return &GetTaskResult{
			ResultType:     "task",
			TaskID:         taskID,
			Status:         "working",
			StatusMessage:  msg,
			CreatedAt:      createdAt,
			LastUpdatedAt:  updatedAt,
			TTLMs:          nil,
			PollIntervalMs: defaultTaskPollIntervalMs,
		}
	}
}

func isHumanGateTimedOut(snap app.DAGRunSnapshotResult, now time.Time) bool {
	humanTimeout := snap.Run.HumanTimeoutSec
	if humanTimeout < 0 {
		return false
	}
	if humanTimeout == 0 {
		humanTimeout = 300
	}
	var earliest int64
	for _, ns := range snap.Nodes {
		if tern.NodeExecState(ns.State) == tern.NodeWaitingHuman && ns.BlockedSince != nil {
			if earliest == 0 || *ns.BlockedSince < earliest {
				earliest = *ns.BlockedSince
			}
		}
	}
	if earliest == 0 {
		return false
	}
	return now.Unix()-earliest >= int64(humanTimeout)
}

func formatTaskTimestamp(unixSec int64, fallback time.Time) string {
	if unixSec <= 0 {
		return fallback.UTC().Format(time.RFC3339)
	}
	return time.Unix(unixSec, 0).UTC().Format(time.RFC3339)
}
