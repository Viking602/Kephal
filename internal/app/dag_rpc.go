package app

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	goruntime "runtime"
	"strconv"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/store"
	"kephal/internal/terminal"
	"kephal/internal/tern"
)

type DAGWorkflow = tern.DAGWorkflow
type DAGNode = tern.DAGNode
type DAGEdge = tern.DAGEdge
type DAGNodePlugin = tern.NodePlugin
type DAGNodeProperty = tern.NodeProperty
type DAGNodeMount = tern.NodeMount
type DAGNodeSandbox = tern.NodeSandbox
type DAGNodeRunner = tern.NodeRunner
type DAGWorkflowMeta = tern.WorkflowMeta

type DAGStudioParams struct {
	TemplateID string `json:"template_id,omitempty"`
}

type DAGDeleteParams struct {
	ID string `json:"id"`
}

type DAGStudioState struct {
	Workflow  DAGWorkflow       `json:"workflow"`
	Workflows []DAGWorkflowMeta `json:"workflows"`
	Nodes     []DAGNodePlugin   `json:"nodes"`
}

type DAGPluginSaveResult struct {
	Node  DAGNodePlugin   `json:"node"`
	Nodes []DAGNodePlugin `json:"nodes"`
}

type DAGLaunchNodeParams struct {
	ProjectID string                 `json:"project_id,omitempty"`
	Title     string                 `json:"title"`
	Colors    terminal.DefaultColors `json:"colors,omitzero"`
	Kind      string                 `json:"kind"`
	Runner    string                 `json:"runner"`
	Sandbox   string                 `json:"sandbox"`
	Desc      string                 `json:"desc"`
	Prompt    string                 `json:"prompt"`
}

type DAGLaunchNodeResult = tern.LaunchNodeResult

type DAGOpenNodeTerminalParams struct {
	RunID   string                 `json:"run_id"`
	NodeID  string                 `json:"node_id,omitempty"`
	Attempt int                    `json:"attempt,omitempty"`
	Mode    string                 `json:"mode,omitempty"` // "logs" (default) | "attach"
	Colors  terminal.DefaultColors `json:"colors,omitzero"`
}

type DAGCatalogListParams struct {
	Cwd       string `json:"cwd,omitempty"`
	ProjectID string `json:"project_id,omitempty"`
}

type DAGRunStartParams struct {
	Kind             string            `json:"kind,omitempty"` // "flow" (default) | "node"
	Target           string            `json:"target"`
	Goal             string            `json:"goal,omitempty"`
	Props            map[string]string `json:"props,omitempty"`
	Cwd              string            `json:"cwd,omitempty"`
	ProjectID        string            `json:"project_id,omitempty"`
	CallerKind       string            `json:"caller_kind,omitempty"`
	CallerPaneID     string            `json:"caller_pane_id,omitempty"`
	CallerThreadID   string            `json:"caller_thread_id,omitempty"`
	CallerAgent      string            `json:"caller_agent,omitempty"`
	CallerModel      string            `json:"caller_model,omitempty"`
	CallerEffort     string            `json:"caller_effort,omitempty"`
	HumanTimeoutSec  int               `json:"human_timeout_sec,omitempty"`
	Depth            int               `json:"depth,omitempty"`
	RequireIsolation bool              `json:"require_isolation,omitempty"`
	// ParentRunID / ParentNodeID name the run and node whose process started
	// this run (KEPHAL_DAG_RUN_ID / KEPHAL_DAG_NODE_ID). The daemon then attaches
	// the new run to the parent run's caller so it shows under the same tab.
	ParentRunID  string `json:"parent_run_id,omitempty"`
	ParentNodeID string `json:"parent_node_id,omitempty"`
}

type DAGRunGetParams struct {
	RunID string `json:"run_id"`
}

type DAGRunListParams struct {
	States    []string `json:"states,omitempty"`
	ProjectID string   `json:"project_id,omitempty"`
	Limit     int      `json:"limit,omitempty"`
}

type DAGRunListResult struct {
	Runs []store.DAGRunRecord `json:"runs"`
}

type DAGRunWaitParams struct {
	RunID           string `json:"run_id"`
	WaitMs          int    `json:"wait_ms,omitempty"`
	HumanTimeoutSec *int   `json:"human_timeout_sec,omitempty"`
}

type DAGRunResolveParams struct {
	RunID  string `json:"run_id"`
	NodeID string `json:"node_id,omitempty"`
	Port   string `json:"port"`
	Note   string `json:"note,omitempty"`
}

type DAGRunResumeParams struct {
	RunID            string `json:"run_id"`
	RetryInterrupted bool   `json:"retry_interrupted,omitempty"`
	RetryFailed      bool   `json:"retry_failed,omitempty"`
	// Caller* / Parent* identify who is resuming, with the same rules as
	// DAGRunStartParams. When any is set the run is re-attached to the resuming
	// pane or thread (or parent run) so it follows the session that resumed it.
	CallerPaneID   string `json:"caller_pane_id,omitempty"`
	CallerThreadID string `json:"caller_thread_id,omitempty"`
	CallerAgent    string `json:"caller_agent,omitempty"`
	CallerModel    string `json:"caller_model,omitempty"`
	CallerEffort   string `json:"caller_effort,omitempty"`
	ParentRunID    string `json:"parent_run_id,omitempty"`
	ParentNodeID   string `json:"parent_node_id,omitempty"`
}

type DAGRunCancelParams struct {
	RunID  string `json:"run_id"`
	Reason string `json:"reason,omitempty"`
}

type DAGRunDeleteParams struct {
	RunID         string `json:"run_id,omitempty"`
	ClearFinished bool   `json:"clear_finished,omitempty"`
	// FinishedRunIDs deletes these runs (a sidebar history's "clear"); runs
	// that are not finished are skipped, never cancelled.
	FinishedRunIDs []string `json:"finished_run_ids,omitempty"`
}

type DAGTrustSetParams struct {
	Dir     string `json:"dir"`
	Trusted *bool  `json:"trusted,omitempty"`
}

type DAGTrustSetResult struct {
	Dir     string            `json:"dir"`
	Trusted bool              `json:"trusted"`
	Record  *tern.TrustRecord `json:"record,omitempty"`
}

// DAGAgentMeta describes the agent runtime, bound model, and effort level for either
// the master controller (Caller) or an individual DAG node attempt.
type DAGAgentMeta struct {
	Runtime  string `json:"runtime,omitempty"`
	Model    string `json:"model,omitempty"`
	Effort   string `json:"effort,omitempty"`
	Title    string `json:"title,omitempty"`
	ThreadID string `json:"thread_id,omitempty"`
	Source   string `json:"source,omitempty"` // "thread" | "mcp" | "cli" | "gui"
	// ParentRunID / ParentNodeID are set when the run was started (or resumed)
	// from inside a node of another DAG run.
	ParentRunID  string `json:"parent_run_id,omitempty"`
	ParentNodeID string `json:"parent_node_id,omitempty"`
}

// DAGRunSnapshotResult wraps a persisted DAGRunSnapshot with runtime metadata
// such as isolation status, warnings, caller/node agent info, and any skipped untrusted project packages.
type DAGRunSnapshotResult struct {
	Run              store.DAGRunRecord           `json:"run"`
	Nodes            []store.DAGNodeStateRecord   `json:"nodes"`
	Attempts         []store.DAGNodeAttemptRecord `json:"attempts"`
	Caller           *DAGAgentMeta                `json:"caller,omitempty"`
	NodeAgents       map[string]DAGAgentMeta      `json:"node_agents,omitempty"`
	Isolation        string                       `json:"isolation,omitempty"`
	Warnings         []string                     `json:"warnings,omitempty"`
	SkippedUntrusted []tern.UntrustedPackage      `json:"skipped_untrusted,omitempty"`
	TimedOut         bool                         `json:"timed_out,omitempty"`
}

func wrapDAGSnapshot(snap store.DAGRunSnapshot, skipped []tern.UntrustedPackage, timedOut bool) DAGRunSnapshotResult {
	res := DAGRunSnapshotResult{
		Run:              snap.Run,
		Nodes:            snap.Nodes,
		Attempts:         snap.Attempts,
		Isolation:        "standard",
		SkippedUntrusted: skipped,
		TimedOut:         timedOut,
	}
	var rw tern.ResolvedWorkflow
	if strings.TrimSpace(snap.Run.SnapshotJSON) != "" && json.Unmarshal([]byte(snap.Run.SnapshotJSON), &rw) == nil {
		if rw.HasDegradedIsolation() {
			res.Isolation = "degraded"
			res.Warnings = []string{"container/deny isolation degraded: executed on host"}
		}
	}
	return res
}

func normalizeDAGAgentRuntime(raw string) string {
	s := strings.ToLower(strings.TrimSpace(raw))
	switch {
	case s == "":
		return ""
	case strings.Contains(s, "claude"):
		return "claude"
	case strings.Contains(s, "codex"):
		return "codex"
	case strings.Contains(s, "antigravity") || s == "agy":
		return "agy"
	case s == "pi" || strings.HasPrefix(s, "pi-") || strings.HasPrefix(s, "pi_"):
		return "pi"
	case s == "dim" || strings.Contains(s, "dimcode"):
		return "dim"
	default:
		return s
	}
}

func (a *App) buildInitialDAGCallerMeta(p DAGRunStartParams) *DAGAgentMeta {
	meta := a.buildDAGCallerAgentMeta(p)
	meta.ParentRunID = strings.TrimSpace(p.ParentRunID)
	meta.ParentNodeID = strings.TrimSpace(p.ParentNodeID)
	return meta
}

// inheritDAGParentCaller points p at its parent run's caller pane when p comes
// from inside a node of another run, so the nested run shows under the same
// terminal tab as its parent. An unknown parent is dropped.
func (a *App) inheritDAGParentCaller(ctx context.Context, p *DAGRunStartParams) {
	p.ParentRunID = strings.TrimSpace(p.ParentRunID)
	p.ParentNodeID = strings.TrimSpace(p.ParentNodeID)
	if p.ParentRunID == "" {
		p.ParentNodeID = ""
		return
	}
	if a == nil || a.db == nil {
		p.ParentRunID, p.ParentNodeID = "", ""
		return
	}
	parent, err := a.db.GetDAGRun(ctx, p.ParentRunID)
	if err != nil {
		p.ParentRunID, p.ParentNodeID = "", ""
		return
	}
	p.CallerPaneID = strings.TrimSpace(parent.Run.CallerPaneID)
}

// dagResumeCaller builds the caller a resume re-attaches the run to, or nil
// when the resume carries no session identity (e.g. typed in a plain shell).
func (a *App) dagResumeCaller(ctx context.Context, p DAGRunResumeParams) *DAGResumeCaller {
	sp := DAGRunStartParams{
		CallerKind:     "cli",
		CallerPaneID:   strings.TrimSpace(p.CallerPaneID),
		CallerThreadID: strings.TrimSpace(p.CallerThreadID),
		CallerAgent:    p.CallerAgent,
		CallerModel:    p.CallerModel,
		CallerEffort:   p.CallerEffort,
		ParentRunID:    p.ParentRunID,
		ParentNodeID:   p.ParentNodeID,
	}
	if strings.TrimSpace(sp.ParentRunID) == strings.TrimSpace(p.RunID) {
		sp.ParentRunID, sp.ParentNodeID = "", ""
	}
	a.inheritDAGParentCaller(ctx, &sp)
	if sp.CallerPaneID == "" && sp.CallerThreadID == "" && sp.ParentRunID == "" {
		return nil
	}
	return &DAGResumeCaller{PaneID: sp.CallerPaneID, Meta: a.buildInitialDAGCallerMeta(sp)}
}

func (a *App) buildDAGCallerAgentMeta(p DAGRunStartParams) *DAGAgentMeta {
	if tid := strings.TrimSpace(p.CallerThreadID); tid != "" && a != nil && a.db != nil {
		if th, err := a.db.Thread(tid); err == nil {
			return &DAGAgentMeta{
				Runtime:  strings.ToLower(strings.TrimSpace(th.Runtime)),
				Model:    strings.TrimSpace(th.Model),
				Effort:   strings.TrimSpace(string(th.Effort)),
				Title:    strings.TrimSpace(th.Title),
				ThreadID: th.ID,
				Source:   "thread",
			}
		}
	}
	rt := normalizeDAGAgentRuntime(p.CallerAgent)
	model := strings.TrimSpace(p.CallerModel)
	effort := strings.TrimSpace(p.CallerEffort)
	src := strings.TrimSpace(p.CallerKind)
	if src == "" {
		src = "cli"
	}
	if rt != "" || model != "" || effort != "" {
		return &DAGAgentMeta{
			Runtime: rt,
			Model:   model,
			Effort:  effort,
			Source:  src,
		}
	}
	return &DAGAgentMeta{Source: src}
}

func (a *App) readHostPiDefaultModel() string {
	home, err := os.UserHomeDir()
	if err != nil || strings.TrimSpace(home) == "" {
		return ""
	}
	raw, err := os.ReadFile(filepath.Join(home, ".pi", "agent", "settings.json"))
	if err != nil {
		return ""
	}
	var doc struct {
		DefaultProvider string `json:"defaultProvider"`
		DefaultModel    string `json:"defaultModel"`
	}
	if json.Unmarshal(raw, &doc) != nil {
		return ""
	}
	return strings.TrimSpace(doc.DefaultModel)
}

// readDAGCallerFile parses a run dir's caller.json (written at start by
// buildInitialDAGCallerMeta); nil when absent or unreadable.
func readDAGCallerFile(runDir string) *DAGAgentMeta {
	runDir = strings.TrimSpace(runDir)
	if runDir == "" {
		return nil
	}
	raw, err := os.ReadFile(filepath.Join(runDir, "caller.json"))
	if err != nil {
		return nil
	}
	var meta DAGAgentMeta
	if json.Unmarshal(raw, &meta) != nil {
		return nil
	}
	return &meta
}

// annotateDAGRunCallers fills CallerThreadID and ParentRunID from each run's
// caller.json so clients can nest runs under the calling session or parent run.
func annotateDAGRunCallers(runs []store.DAGRunRecord) {
	for i := range runs {
		if runs[i].CallerThreadID != "" && runs[i].ParentRunID != "" {
			continue
		}
		if meta := readDAGCallerFile(runs[i].RunDir); meta != nil {
			if runs[i].CallerThreadID == "" {
				runs[i].CallerThreadID = strings.TrimSpace(meta.ThreadID)
			}
			if runs[i].ParentRunID == "" {
				runs[i].ParentRunID = strings.TrimSpace(meta.ParentRunID)
			}
		}
	}
}

// annotateDAGRunParents derives ParentRunID for runs started from inside a DAG
// node before caller.json recorded the parent: such a run's caller thread is the
// node attempt's agent thread. A derived child without a caller pane borrows the
// parent's (in the listing only) so it lands under the parent's terminal tab even
// when the parent itself is not in the listing.
func (a *App) annotateDAGRunParents(ctx context.Context, runs []store.DAGRunRecord) {
	if a == nil || a.db == nil {
		return
	}
	var threads []string
	for _, r := range runs {
		if r.ParentRunID == "" && r.CallerThreadID != "" {
			threads = append(threads, r.CallerThreadID)
		}
	}
	if len(threads) == 0 {
		return
	}
	owners, err := a.db.DAGAttemptOwnersByThread(ctx, threads)
	if err != nil {
		return
	}
	for i := range runs {
		if runs[i].ParentRunID != "" || runs[i].CallerThreadID == "" {
			continue
		}
		o, ok := owners[runs[i].CallerThreadID]
		if !ok || o.DAGRunID == runs[i].ID {
			continue
		}
		runs[i].ParentRunID = o.DAGRunID
		if strings.TrimSpace(runs[i].CallerPaneID) == "" {
			runs[i].CallerPaneID = strings.TrimSpace(o.CallerPaneID)
		}
	}
}

func (a *App) resolveDAGCallerMeta(ctx context.Context, run store.DAGRunRecord) *DAGAgentMeta {
	meta := readDAGCallerFile(run.RunDir)
	if meta != nil && meta.ThreadID != "" && a != nil && a.db != nil {
		if th, err := a.db.Thread(meta.ThreadID); err == nil {
			if strings.TrimSpace(th.Runtime) != "" {
				meta.Runtime = strings.ToLower(strings.TrimSpace(th.Runtime))
			}
			if strings.TrimSpace(th.Model) != "" {
				meta.Model = strings.TrimSpace(th.Model)
			}
			if strings.TrimSpace(string(th.Effort)) != "" {
				meta.Effort = strings.TrimSpace(string(th.Effort))
			}
			if strings.TrimSpace(th.Title) != "" {
				meta.Title = strings.TrimSpace(th.Title)
			}
			if meta.Source == "" {
				meta.Source = "thread"
			}
		}
		return meta
	}

	// Backfill historical MCP-triggered runs (e.g. before caller.json existed) by matching
	// the active top-level Kephal thread whose turn window spanned run.CreatedAt.
	if (meta == nil || (meta.Runtime == "" && meta.ThreadID == "")) &&
		strings.EqualFold(strings.TrimSpace(run.CallerKind), "mcp") &&
		a != nil && a.db != nil && run.CreatedAt > 0 {
		if ws, err := a.db.Snapshot(ctx, ""); err == nil {
			threadByID := make(map[string]domain.Thread, len(ws.Threads))
			for _, th := range ws.Threads {
				if domain.IsDAGNodeRole(th.Role) || th.Role == "subagent" || th.Role == "subagent-readonly" || th.Role == "title" || th.Role == "reviewer" {
					continue
				}
				threadByID[th.ID] = th
			}
			var (
				bestTh    domain.Thread
				bestScore int
				bestDelta int64 = 1<<62 - 1
				found     bool
			)
			for _, r := range ws.Runs {
				th, ok := threadByID[r.ThreadID]
				if !ok {
					continue
				}
				startTs := r.StartedAt.Unix()
				if r.StartedAt.IsZero() {
					startTs = r.CreatedAt.Unix()
				}
				if startTs > run.CreatedAt+5 {
					continue
				}
				if !r.FinishedAt.IsZero() && r.FinishedAt.Unix() < run.CreatedAt-5 {
					continue
				}
				score := 1
				if run.ProjectID != "" && th.ProjectID == run.ProjectID {
					score += 4
				}
				if run.Cwd != "" && filepath.Clean(th.Worktree) == filepath.Clean(run.Cwd) {
					score += 4
				}
				delta := run.CreatedAt - startTs
				if delta < 0 {
					delta = -delta
				}
				if !found || score > bestScore || (score == bestScore && delta < bestDelta) {
					bestTh = th
					bestScore = score
					bestDelta = delta
					found = true
				}
			}
			if found {
				return &DAGAgentMeta{
					Runtime:  strings.ToLower(strings.TrimSpace(bestTh.Runtime)),
					Model:    strings.TrimSpace(bestTh.Model),
					Effort:   strings.TrimSpace(string(bestTh.Effort)),
					Title:    strings.TrimSpace(bestTh.Title),
					ThreadID: bestTh.ID,
					Source:   "thread",
				}
			}
		}
	}

	if meta != nil {
		if meta.Source == "" {
			meta.Source = firstNonEmpty(run.CallerKind, "cli")
		}
		return meta
	}
	return &DAGAgentMeta{Source: firstNonEmpty(run.CallerKind, "cli")}
}

func (a *App) resolveDAGNodeAgents(snap store.DAGRunSnapshot) map[string]DAGAgentMeta {
	out := make(map[string]DAGAgentMeta)
	var rw tern.ResolvedWorkflow
	if strings.TrimSpace(snap.Run.SnapshotJSON) != "" {
		_ = json.Unmarshal([]byte(snap.Run.SnapshotJSON), &rw)
	}
	latestAtt := make(map[string]store.DAGNodeAttemptRecord)
	for _, att := range snap.Attempts {
		if prev, ok := latestAtt[att.NodeID]; !ok || att.Attempt >= prev.Attempt {
			latestAtt[att.NodeID] = att
		}
	}

	piDefaultModel := ""
	piDefaultLoaded := false
	fillDefaults := func(meta *DAGAgentMeta) {
		rt := strings.ToLower(strings.TrimSpace(meta.Runtime))
		switch rt {
		case "claude", "codex", "agy", "pi", "dim":
			if a != nil {
				a.mu.Lock()
				cfg := a.settings.ConfigFor(rt)
				a.mu.Unlock()
				if meta.Model == "" {
					meta.Model = strings.TrimSpace(cfg.Model)
				}
				if meta.Effort == "" {
					meta.Effort = strings.TrimSpace(string(cfg.Effort))
				}
			}
			if rt == "pi" && meta.Model == "" {
				if !piDefaultLoaded {
					piDefaultModel = a.readHostPiDefaultModel()
					piDefaultLoaded = true
				}
				meta.Model = piDefaultModel
			}
		}
	}

	seen := make(map[string]bool)
	for _, n := range rw.Nodes {
		seen[n.ID] = true
		meta := DAGAgentMeta{
			Runtime: strings.ToLower(strings.TrimSpace(n.Runner)),
			Model:   strings.TrimSpace(n.Model),
			Effort:  strings.TrimSpace(string(n.Effort)),
		}
		if att, ok := latestAtt[n.ID]; ok && strings.TrimSpace(att.ThreadID) != "" && a != nil && a.db != nil {
			if th, err := a.db.Thread(att.ThreadID); err == nil {
				if strings.TrimSpace(th.Runtime) != "" {
					meta.Runtime = strings.ToLower(strings.TrimSpace(th.Runtime))
				}
				meta.Model = firstNonEmpty(strings.TrimSpace(th.Model), meta.Model)
				meta.Effort = firstNonEmpty(strings.TrimSpace(string(th.Effort)), meta.Effort)
				meta.Title = strings.TrimSpace(th.Title)
				meta.ThreadID = th.ID
			}
		}
		fillDefaults(&meta)
		if meta.Runtime != "" || meta.Model != "" || meta.ThreadID != "" {
			out[n.ID] = meta
		}
	}
	for nodeID, att := range latestAtt {
		if seen[nodeID] {
			continue
		}
		var meta DAGAgentMeta
		if strings.TrimSpace(att.ThreadID) != "" && a != nil && a.db != nil {
			if th, err := a.db.Thread(att.ThreadID); err == nil {
				meta = DAGAgentMeta{
					Runtime:  strings.ToLower(strings.TrimSpace(th.Runtime)),
					Model:    strings.TrimSpace(th.Model),
					Effort:   strings.TrimSpace(string(th.Effort)),
					Title:    strings.TrimSpace(th.Title),
					ThreadID: th.ID,
				}
			}
		}
		fillDefaults(&meta)
		if meta.Runtime != "" || meta.Model != "" || meta.ThreadID != "" {
			out[nodeID] = meta
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

func (a *App) enrichDAGSnapshot(ctx context.Context, snap store.DAGRunSnapshot, skipped []tern.UntrustedPackage, timedOut bool) DAGRunSnapshotResult {
	res := wrapDAGSnapshot(snap, skipped, timedOut)
	var rw tern.ResolvedWorkflow
	if strings.TrimSpace(snap.Run.SnapshotJSON) != "" && json.Unmarshal([]byte(snap.Run.SnapshotJSON), &rw) == nil {
		res.Isolation, res.Warnings = a.dagIsolation(rw, snap.Run.Cwd)
	}
	res.Caller = a.resolveDAGCallerMeta(ctx, snap.Run)
	res.NodeAgents = a.resolveDAGNodeAgents(snap)
	return res
}

func (a *App) resolveDAGCwd(ctx context.Context, cwd, projectID string) string {
	if c := strings.TrimSpace(cwd); c != "" {
		return c
	}
	if strings.TrimSpace(projectID) != "" {
		if proj, err := a.projectByID(ctx, projectID); err == nil {
			return strings.TrimSpace(proj.Path)
		}
	}
	return ""
}

func (a *App) dagRPC(ctx context.Context, req ipc.Request) (any, error) {
	if a.tern == nil {
		return nil, domain.ErrInvalid
	}
	switch req.Method {
	case "dag.studio.get":
		var p DAGStudioParams
		if len(req.Params) > 0 {
			var err error
			p, err = params[DAGStudioParams](req)
			if err != nil {
				return nil, err
			}
		}
		savedList := a.tern.ListSavedWorkflows()
		savedNodes := a.tern.ListSavedNodePlugins()
		tplID := strings.TrimSpace(p.TemplateID)
		if tplID == "" {
			if len(savedList) == 0 {
				return DAGStudioState{
					Workflow:  tern.DAGWorkflow{Nodes: []tern.DAGNode{}, Edges: []tern.DAGEdge{}},
					Workflows: []tern.WorkflowMeta{},
					Nodes:     savedNodes,
				}, nil
			}
			return DAGStudioState{
				Workflow:  a.tern.LoadWorkflow(savedList[0].ID),
				Workflows: savedList,
				Nodes:     savedNodes,
			}, nil
		}
		return DAGStudioState{
			Workflow:  a.tern.LoadWorkflow(tplID),
			Workflows: savedList,
			Nodes:     savedNodes,
		}, nil

	case "dag.workflow.save":
		wf, err := params[DAGWorkflow](req)
		if err != nil {
			return nil, err
		}
		rw, rerr := tern.ResolveWorkflow(wf, a.tern.ListNodePlugins())
		if rerr != nil {
			return nil, fmt.Errorf("%w: %v", domain.ErrInvalid, rerr)
		}
		if verrs := tern.ValidateWorkflow(rw); len(verrs) > 0 {
			msgs := make([]string, len(verrs))
			for i, ve := range verrs {
				msgs[i] = ve.Message
			}
			return nil, fmt.Errorf("%w: %s", domain.ErrInvalid, strings.Join(msgs, "; "))
		}
		if err := a.validateDAGNodeModels(rw); err != nil {
			return nil, err
		}
		saved, _, err := a.tern.SaveWorkflow(wf)
		if err != nil {
			return nil, err
		}
		return DAGStudioState{
			Workflow:  saved,
			Workflows: a.tern.ListSavedWorkflows(),
			Nodes:     a.tern.ListSavedNodePlugins(),
		}, nil

	case "dag.workflow.delete":
		p, err := params[DAGDeleteParams](req)
		if err != nil {
			return nil, err
		}
		wf, list := a.tern.DeleteWorkflow(p.ID)
		return DAGStudioState{
			Workflow:  wf,
			Workflows: list,
			Nodes:     a.tern.ListSavedNodePlugins(),
		}, nil

	case "dag.plugin.save":
		np, err := params[DAGNodePlugin](req)
		if err != nil {
			return nil, err
		}
		saved, err := a.tern.SaveNodePlugin(np)
		if err != nil {
			return nil, err
		}
		return DAGPluginSaveResult{
			Node:  saved,
			Nodes: a.tern.ListSavedNodePlugins(),
		}, nil

	case "dag.plugin.delete":
		p, err := params[DAGDeleteParams](req)
		if err != nil {
			return nil, err
		}
		return DAGPluginSaveResult{
			Nodes: a.tern.DeleteNodePlugin(p.ID),
		}, nil

	case "dag.node.launch":
		p, err := params[DAGLaunchNodeParams](req)
		if err != nil {
			return nil, err
		}
		cwd := a.resolveDAGCwd(ctx, "", p.ProjectID)
		return a.tern.LaunchDAGNode(ctx, tern.LaunchNodeParams{
			Title:   p.Title,
			Colors:  p.Colors,
			Cwd:     cwd,
			Kind:    p.Kind,
			Runner:  p.Runner,
			Sandbox: p.Sandbox,
			Desc:    p.Desc,
			Prompt:  p.Prompt,
		}), nil

	case "dag.node.open_terminal":
		p, err := params[DAGOpenNodeTerminalParams](req)
		if err != nil {
			return nil, err
		}
		return a.openDAGNodeTerminal(ctx, p)

	case "dag.catalog.list":
		var p DAGCatalogListParams
		if len(req.Params) > 0 {
			var err error
			p, err = params[DAGCatalogListParams](req)
			if err != nil {
				return nil, err
			}
		}
		cwd := a.resolveDAGCwd(ctx, p.Cwd, p.ProjectID)
		return a.tern.ListCatalog(cwd), nil

	case "dag.run.start":
		if a.dag == nil {
			return nil, domain.ErrInvalid
		}
		p, err := params[DAGRunStartParams](req)
		if err != nil {
			return nil, err
		}
		if err := checkDAGNestingDepth(p.Depth); err != nil {
			return nil, err
		}
		a.inheritDAGParentCaller(ctx, &p)
		cwd := a.resolveDAGCwd(ctx, p.Cwd, p.ProjectID)
		cat := a.tern.ListCatalog(cwd)
		plugins := make([]tern.NodePlugin, 0, len(cat.Nodes)+1)
		for _, np := range cat.Nodes {
			plugins = append(plugins, np.Plugin)
		}

		kind := strings.ToLower(strings.TrimSpace(p.Kind))
		if kind == "" {
			kind = "flow"
		}
		var (
			wf      tern.DAGWorkflow
			skipped []tern.UntrustedPackage
		)
		switch kind {
		case "node":
			npkg, sk, rerr := a.tern.ResolveNodePlugin(p.Target, cwd)
			skipped = sk
			if rerr != nil {
				return nil, rerr
			}
			plugins = append(plugins, npkg.Plugin)
			runner := npkg.Plugin.Runner.Runtime
			if runner == "" && npkg.Plugin.Runner.Kind == "exec" {
				runner = "shell"
			}
			if runner == "" && npkg.Plugin.Runner.Kind == "human" {
				runner = "human"
			}
			wf = tern.DAGWorkflow{
				ID:          npkg.Plugin.ID,
				Name:        npkg.Plugin.Name,
				Description: npkg.Plugin.Description,
				Properties:  npkg.Plugin.Properties,
				Nodes: []tern.DAGNode{
					{
						ID:         "n1",
						PluginID:   npkg.Plugin.ID,
						Title:      npkg.Plugin.Name,
						Kind:       npkg.Plugin.Category,
						Runner:     runner,
						Outputs:    npkg.Plugin.Outputs,
						PropValues: p.Props,
					},
				},
				Edges: []tern.DAGEdge{},
			}
		case "flow":
			fpkg, sk, rerr := a.tern.ResolveFlow(p.Target, cwd)
			skipped = sk
			if rerr != nil {
				return nil, rerr
			}
			wf = fpkg.Workflow
		default:
			return nil, fmt.Errorf("%w: unsupported run kind %q", domain.ErrInvalid, p.Kind)
		}

		rw, rerr := tern.ResolveWorkflow(wf, plugins)
		if rerr != nil {
			return nil, fmt.Errorf("%w: %v", domain.ErrInvalid, rerr)
		}
		snap, serr := a.dag.StartRun(ctx, dagRunStartSpec{
			Kind:             kind,
			Workflow:         rw,
			ProjectID:        p.ProjectID,
			Cwd:              cwd,
			Goal:             p.Goal,
			Props:            p.Props,
			CallerKind:       p.CallerKind,
			CallerPaneID:     p.CallerPaneID,
			Caller:           a.buildInitialDAGCallerMeta(p),
			HumanTimeoutSec:  p.HumanTimeoutSec,
			Depth:            p.Depth,
			RequireIsolation: p.RequireIsolation,
		})
		if serr != nil {
			return nil, serr
		}
		return a.enrichDAGSnapshot(ctx, snap, skipped, false), nil

	case "dag.run.get":
		p, err := params[DAGRunGetParams](req)
		if err != nil {
			return nil, err
		}
		snap, err := a.db.GetDAGRun(ctx, strings.TrimSpace(p.RunID))
		if err != nil {
			return nil, err
		}
		return a.enrichDAGSnapshot(ctx, snap, nil, false), nil

	case "dag.run.list":
		var p DAGRunListParams
		if len(req.Params) > 0 {
			var err error
			p, err = params[DAGRunListParams](req)
			if err != nil {
				return nil, err
			}
		}
		runs, err := a.db.ListDAGRuns(ctx, store.DAGRunListFilter{
			States:    p.States,
			ProjectID: p.ProjectID,
			Limit:     p.Limit,
		})
		if err != nil {
			return nil, err
		}
		annotateDAGRunCallers(runs)
		a.annotateDAGRunParents(ctx, runs)
		return DAGRunListResult{Runs: runs}, nil

	case "dag.run.wait":
		p, err := params[DAGRunWaitParams](req)
		if err != nil {
			return nil, err
		}
		return a.waitDAGRun(ctx, p)

	case "dag.run.resolve":
		if a.dag == nil {
			return nil, domain.ErrInvalid
		}
		p, err := params[DAGRunResolveParams](req)
		if err != nil {
			return nil, err
		}
		snap, err := a.dag.ResolveHuman(ctx, strings.TrimSpace(p.RunID), p.NodeID, p.Port, p.Note)
		if err != nil {
			return nil, err
		}
		return a.enrichDAGSnapshot(ctx, snap, nil, false), nil

	case "dag.run.resume":
		if a.dag == nil {
			return nil, domain.ErrInvalid
		}
		p, err := params[DAGRunResumeParams](req)
		if err != nil {
			return nil, err
		}
		snap, err := a.dag.ResumeRun(ctx, strings.TrimSpace(p.RunID), DAGResumeOptions{
			RetryInterrupted: p.RetryInterrupted,
			RetryFailed:      p.RetryFailed,
			Caller:           a.dagResumeCaller(ctx, p),
		})
		if err != nil {
			return nil, err
		}
		return a.enrichDAGSnapshot(ctx, snap, nil, false), nil

	case "dag.run.cancel":
		if a.dag == nil {
			return nil, domain.ErrInvalid
		}
		p, err := params[DAGRunCancelParams](req)
		if err != nil {
			return nil, err
		}
		snap, err := a.dag.CancelRun(ctx, strings.TrimSpace(p.RunID), p.Reason)
		if err != nil {
			return nil, err
		}
		return a.enrichDAGSnapshot(ctx, snap, nil, false), nil

	case "dag.run.delete":
		p, err := params[DAGRunDeleteParams](req)
		if err != nil {
			return nil, err
		}
		if p.ClearFinished {
			if _, err := a.db.DeleteFinishedDAGRuns(ctx); err != nil {
				return nil, err
			}
		}
		for _, rid := range p.FinishedRunIDs {
			snap, gerr := a.db.GetDAGRun(ctx, strings.TrimSpace(rid))
			if gerr != nil || !tern.DAGRunExecState(strings.TrimSpace(snap.Run.State)).IsTerminal() {
				continue
			}
			if err := a.db.DeleteDAGRun(ctx, snap.Run.ID); err != nil {
				return nil, err
			}
		}
		if rid := strings.TrimSpace(p.RunID); rid != "" {
			if snap, gerr := a.db.GetDAGRun(ctx, rid); gerr == nil {
				st := tern.DAGRunExecState(strings.TrimSpace(snap.Run.State))
				if (st == tern.RunRunning || st == tern.RunWaitingHuman) && a.dag != nil {
					_, _ = a.dag.CancelRun(ctx, rid, "closed by user")
				}
			}
			if err := a.db.DeleteDAGRun(ctx, rid); err != nil {
				return nil, err
			}
		}
		runs, err := a.db.ListDAGRuns(ctx, store.DAGRunListFilter{Limit: 20})
		if err != nil {
			return nil, err
		}
		annotateDAGRunCallers(runs)
		a.annotateDAGRunParents(ctx, runs)
		return DAGRunListResult{Runs: runs}, nil

	case "dag.trust.set":
		p, err := params[DAGTrustSetParams](req)
		if err != nil {
			return nil, err
		}
		if strings.TrimSpace(p.Dir) == "" {
			return nil, fmt.Errorf("%w: dir is required", domain.ErrInvalid)
		}
		trust := true
		if p.Trusted != nil {
			trust = *p.Trusted
		}
		if !trust {
			if err := a.tern.RevokePackageTrust(p.Dir); err != nil {
				return nil, err
			}
			return DAGTrustSetResult{Dir: p.Dir, Trusted: false}, nil
		}
		rec, err := a.tern.TrustPackage(p.Dir)
		if err != nil {
			return nil, err
		}
		return DAGTrustSetResult{Dir: p.Dir, Trusted: true, Record: &rec}, nil

	case "dag.trust.list":
		return a.tern.ListTrustedPackages()

	default:
		return nil, domain.ErrInvalid
	}
}

func (a *App) openDAGNodeTerminal(ctx context.Context, p DAGOpenNodeTerminalParams) (TernTab, error) {
	runID := strings.TrimSpace(p.RunID)
	if runID == "" {
		return TernTab{}, fmt.Errorf("%w: run_id is required", domain.ErrInvalid)
	}
	snap, err := a.db.GetDAGRun(ctx, runID)
	if err != nil {
		return TernTab{}, err
	}

	var rw tern.ResolvedWorkflow
	if strings.TrimSpace(snap.Run.SnapshotJSON) != "" {
		_ = json.Unmarshal([]byte(snap.Run.SnapshotJSON), &rw)
	}

	nodeID := strings.TrimSpace(p.NodeID)
	if nodeID == "" {
		nodeID = pickDefaultDAGNodeForTerminal(snap, rw)
	}
	if nodeID == "" {
		return TernTab{}, fmt.Errorf("%w: no nodes found in DAG run %q", domain.ErrInvalid, runID)
	}

	nodeTitle := nodeID
	runner := ""
	for _, n := range rw.Nodes {
		if n.ID == nodeID {
			if strings.TrimSpace(n.Title) != "" {
				nodeTitle = strings.TrimSpace(n.Title)
			}
			runner = strings.ToLower(strings.TrimSpace(n.Runner))
			break
		}
	}

	var (
		att    store.DAGNodeAttemptRecord
		hasAtt bool
	)
	for _, cand := range snap.Attempts {
		if cand.NodeID != nodeID {
			continue
		}
		if p.Attempt > 0 {
			if cand.Attempt == p.Attempt {
				att = cand
				hasAtt = true
				break
			}
			continue
		}
		if !hasAtt || cand.Attempt >= att.Attempt {
			att = cand
			hasAtt = true
		}
	}

	cwd := firstNonEmpty(snap.Run.Cwd, a.resolveDAGCwd(ctx, "", snap.Run.ProjectID))
	if cwd == "" {
		cwd, _ = os.Getwd()
	}

	kephalExe := strings.TrimSpace(os.Getenv("KEPHAL_EXE"))
	if kephalExe == "" {
		if exe, eerr := os.Executable(); eerr == nil {
			kephalExe = exe
		}
	}
	if kephalExe == "" {
		kephalExe = "kephal"
	}

	mode := strings.ToLower(strings.TrimSpace(p.Mode))
	if mode != "attach" {
		mode = "logs"
	}

	var (
		thread     domain.Thread
		hasThread  bool
		effRunner  = runner
		providerID string
	)
	if hasAtt && strings.TrimSpace(att.ThreadID) != "" {
		if th, terr := a.db.Thread(att.ThreadID); terr == nil {
			thread = th
			hasThread = true
			if rt := strings.ToLower(strings.TrimSpace(th.Runtime)); rt != "" {
				effRunner = rt
			}
			providerID = strings.TrimSpace(th.ProviderID)
			if providerID == "" && effRunner != "" && len(th.RuntimeSessions) > 0 {
				providerID = strings.TrimSpace(th.RuntimeSessions[effRunner])
			}
		}
	}

	if mode == "attach" && (!hasThread || (effRunner != "pi" && effRunner != "claude" && effRunner != "codex")) {
		mode = "logs"
	}

	tabTitle := fmt.Sprintf("DAG实时 · %s (%s)", nodeTitle, runID)
	if mode == "attach" {
		tabTitle = fmt.Sprintf("%s接管 · %s (%s)", dagRunnerLabel(effRunner), nodeTitle, runID)
	}

	// Reuse an existing live built-in terminal tab for the same DAG node + mode.
	if a.cliTerms != nil {
		a.cliTerms.mu.Lock()
		for id, tab := range a.cliTerms.builtin {
			if tab == nil || tab.term == nil || tab.meta.Title != tabTitle {
				continue
			}
			if _, live, _ := tab.term.Status(); live {
				a.cliTerms.activeID = id
				a.cliTerms.lastSpawnID = id
				meta := tab.meta
				meta.Shown = true
				meta.Focused = true
				a.cliTerms.mu.Unlock()
				return meta, nil
			}
		}
		a.cliTerms.mu.Unlock()
	}

	cfg := domain.NormalizeCLITerminalConfig(a.runtimeSettings().CLITerminal)
	sh := tern.ResolveShell(cfg)
	shellPath := strings.TrimSpace(sh.Path)
	if shellPath == "" {
		shellPath = "/bin/sh"
	}

	agentKind := effRunner
	if agentKind == "" || agentKind == "human" {
		agentKind = "shell"
	}

	var (
		cmd      []string
		extraEnv []string
	)
	attemptStr := ""
	if p.Attempt > 0 {
		attemptStr = strconv.Itoa(p.Attempt)
	}

	if mode == "attach" {
		launchSpec, procEnv := a.buildCLIAgentLaunchSpec(effRunner, cwd)
		extraEnv = append(extraEnv, procEnv...)
		exe := effRunner
		sessionsDir := filepath.Join(a.dataDir, "runtime-profiles", "pi", "state", "sessions")
		if launchSpec != nil {
			if strings.TrimSpace(launchSpec.Executable) != "" {
				exe = strings.TrimSpace(launchSpec.Executable)
			}
			for _, kv := range launchSpec.Env {
				k := strings.TrimSpace(kv.Key)
				if k == "" {
					continue
				}
				extraEnv = append(extraEnv, k+"="+kv.Value)
				if k == "PI_CODING_AGENT_SESSION_DIR" && strings.TrimSpace(kv.Value) != "" {
					sessionsDir = strings.TrimSpace(kv.Value)
				}
			}
		}
		waitFirst := "0"
		if !hasAtt || att.State == string(tern.NodeRunning) {
			waitFirst = "1"
		}
		switch effRunner {
		case "pi":
			if goruntime.GOOS == "windows" {
				if sess := resolvePiSessionFileInDir(sessionsDir, providerID); sess != "" {
					cmd = []string{exe, "--session", sess}
				} else {
					cmd = []string{exe}
				}
			} else {
				script := `if [ "$9" = "1" ]; then
  if [ -n "${10}" ]; then
    "$1" flow logs --data-dir "$2" "$3" "$4" --follow --attempt "${10}" || true
  else
    "$1" flow logs --data-dir "$2" "$3" "$4" --follow || true
  fi
fi
SESS=""
PID="$7"
if [ -n "$PID" ] && [ -f "$PID" ]; then
  SESS="$PID"
elif [ -n "$PID" ] && [ -d "$6" ]; then
  SESS="$(find "$6" -maxdepth 3 -type f -name "*${PID}*.jsonl" 2>/dev/null | head -n 1)"
  if [ -z "$SESS" ]; then
    SHORT="${PID%%-*}"
    if [ -n "$SHORT" ]; then
      SESS="$(find "$6" -maxdepth 3 -type f -name "*${SHORT}*.jsonl" 2>/dev/null | head -n 1)"
    fi
  fi
fi
if [ -n "$SESS" ]; then
  printf '\n\033[1;36m[Kephal] 正在以交互模式重连 Pi 会话: %s\033[0m\n\n' "$SESS"
  "$5" --session "$SESS" || true
else
  printf '\n\033[1;33m[Kephal] 未定位到会话文件 (%s)，已进入隔离 Pi 会话目录，可用 /resume 选择会话。\033[0m\n\n' "${PID:-pending}"
  "$5" || true
fi
printf '\n\033[2m[Kephal] Pi 会话已退出，当前处于项目终端 (%s)\033[0m\n' "$PWD"
exec "$8"`
				cmd = []string{"/bin/sh", "-c", script, "_", kephalExe, a.dataDir, runID, nodeID, exe, sessionsDir, providerID, shellPath, waitFirst, attemptStr}
			}
		case "claude":
			if providerID != "" {
				if goruntime.GOOS == "windows" {
					cmd = []string{exe, "--resume", providerID}
				} else {
					script := `if [ "$7" = "1" ]; then
  "$1" flow logs --data-dir "$2" "$3" "$4" --follow || true
fi
printf '\n\033[1;36m[Kephal] 正在重连 Claude 会话: %s\033[0m\n\n' "$6"
"$5" --resume "$6" || true
exec "$8"`
					cmd = []string{"/bin/sh", "-c", script, "_", kephalExe, a.dataDir, runID, nodeID, exe, providerID, waitFirst, shellPath}
				}
			} else {
				mode = "logs"
			}
		case "codex":
			if providerID != "" {
				if goruntime.GOOS == "windows" {
					cmd = []string{exe, "resume", providerID}
				} else {
					script := `if [ "$7" = "1" ]; then
  "$1" flow logs --data-dir "$2" "$3" "$4" --follow || true
fi
printf '\n\033[1;36m[Kephal] 正在重连 Codex 会话: %s\033[0m\n\n' "$6"
"$5" resume "$6" || true
exec "$8"`
					cmd = []string{"/bin/sh", "-c", script, "_", kephalExe, a.dataDir, runID, nodeID, exe, providerID, waitFirst, shellPath}
				}
			} else {
				mode = "logs"
			}
		}
	}

	if len(cmd) == 0 {
		if goruntime.GOOS == "windows" {
			cmd = []string{kephalExe, "flow", "logs", "--data-dir", a.dataDir, runID, nodeID, "--follow"}
			if attemptStr != "" {
				cmd = append(cmd, "--attempt", attemptStr)
			}
		} else {
			script := `if [ -n "$6" ]; then
  "$1" flow logs --data-dir "$2" "$3" "$4" --follow --attempt "$6" || true
else
  "$1" flow logs --data-dir "$2" "$3" "$4" --follow || true
fi
printf '\n\033[2m[Kephal] 日志流已结束，当前处于项目终端 (%s)\033[0m\n' "$PWD"
exec "$5"`
			cmd = []string{"/bin/sh", "-c", script, "_", kephalExe, a.dataDir, runID, nodeID, shellPath, attemptStr}
		}
	}

	_ = thread
	return a.spawnCLITab(ctx, tern.SpawnParams{
		Name:      tabTitle,
		Cwd:       cwd,
		AgentKind: agentKind,
		Command:   cmd,
		ExtraEnv:  extraEnv,
		Colors:    p.Colors,
	})
}

func pickDefaultDAGNodeForTerminal(snap store.DAGRunSnapshot, rw tern.ResolvedWorkflow) string {
	for _, n := range snap.Nodes {
		if n.State == string(tern.NodeRunning) {
			return n.NodeID
		}
	}
	for _, n := range snap.Nodes {
		if n.State == string(tern.NodeWaitingHuman) {
			return n.NodeID
		}
	}
	if len(snap.Attempts) > 0 {
		best := snap.Attempts[len(snap.Attempts)-1]
		for _, a := range snap.Attempts {
			if a.StartedAt >= best.StartedAt {
				best = a
			}
		}
		if strings.TrimSpace(best.NodeID) != "" {
			return best.NodeID
		}
	}
	if len(snap.Nodes) > 0 {
		return snap.Nodes[0].NodeID
	}
	if len(rw.Nodes) > 0 {
		return rw.Nodes[0].ID
	}
	return ""
}

func dagRunnerLabel(runner string) string {
	switch strings.ToLower(strings.TrimSpace(runner)) {
	case "pi":
		return "Pi"
	case "claude":
		return "Claude"
	case "codex":
		return "Codex"
	case "agy":
		return "AGY"
	case "dim":
		return "Dim"
	default:
		return "Agent"
	}
}

func resolvePiSessionFileInDir(sessionsDir, providerID string) string {
	pid := strings.TrimSpace(providerID)
	if pid == "" {
		return ""
	}
	if st, err := os.Stat(pid); err == nil && !st.IsDir() {
		return pid
	}
	if strings.TrimSpace(sessionsDir) == "" {
		return ""
	}
	short := pid
	if idx := strings.IndexByte(pid, '-'); idx > 0 {
		short = pid[:idx]
	}
	var fallback string
	_ = filepath.WalkDir(sessionsDir, func(path string, d os.DirEntry, err error) error {
		if err != nil || d.IsDir() || !strings.HasSuffix(path, ".jsonl") {
			return nil
		}
		base := filepath.Base(path)
		if strings.Contains(base, pid) {
			fallback = path
			return filepath.SkipAll
		}
		if fallback == "" && short != "" && strings.Contains(base, short) {
			fallback = path
		}
		return nil
	})
	return fallback
}

func (a *App) waitDAGRun(ctx context.Context, p DAGRunWaitParams) (DAGRunSnapshotResult, error) {
	runID := strings.TrimSpace(p.RunID)
	if runID == "" {
		return DAGRunSnapshotResult{}, fmt.Errorf("%w: run_id is required", domain.ErrInvalid)
	}
	waitMs := p.WaitMs
	if waitMs <= 0 || waitMs > 25000 {
		waitMs = 25000
	}
	nowFn := time.Now
	if a.dag != nil {
		nowFn = a.dag.now
	}
	deadline := time.Now().Add(time.Duration(waitMs) * time.Millisecond)

	for {
		sig := a.db.Signal()
		snap, err := a.db.GetDAGRun(ctx, runID)
		if err != nil {
			return DAGRunSnapshotResult{}, err
		}
		st := tern.DAGRunExecState(snap.Run.State)
		if st.IsTerminal() || st == tern.RunInterrupted {
			return a.enrichDAGSnapshot(ctx, snap, nil, false), nil
		}

		waitDur := time.Until(deadline)
		if st == tern.RunWaitingHuman {
			humanTimeout := snap.Run.HumanTimeoutSec
			if p.HumanTimeoutSec != nil {
				humanTimeout = *p.HumanTimeoutSec
			}
			if humanTimeout == 0 {
				return a.enrichDAGSnapshot(ctx, snap, nil, false), nil
			}
			if humanTimeout > 0 {
				var earliest int64
				for _, ns := range snap.Nodes {
					if ns.State == string(tern.NodeWaitingHuman) && ns.BlockedSince != nil {
						if earliest == 0 || *ns.BlockedSince < earliest {
							earliest = *ns.BlockedSince
						}
					}
				}
				if earliest > 0 {
					elapsed := nowFn().Unix() - earliest
					if elapsed >= int64(humanTimeout) {
						return a.enrichDAGSnapshot(ctx, snap, nil, false), nil
					}
					remHuman := time.Duration(int64(humanTimeout)-elapsed) * time.Second
					if remHuman < waitDur {
						waitDur = remHuman
					}
				}
			}
		}

		if waitDur <= 0 {
			return a.enrichDAGSnapshot(ctx, snap, nil, true), nil
		}
		timer := time.NewTimer(waitDur)
		select {
		case <-sig:
			timer.Stop()
		case <-timer.C:
			latest, lerr := a.db.GetDAGRun(ctx, runID)
			if lerr != nil {
				return DAGRunSnapshotResult{}, lerr
			}
			return a.enrichDAGSnapshot(ctx, latest, nil, !tern.DAGRunExecState(latest.Run.State).IsTerminal()), nil
		case <-ctx.Done():
			timer.Stop()
			return DAGRunSnapshotResult{}, ctx.Err()
		}
	}
}
