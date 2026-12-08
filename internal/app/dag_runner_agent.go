package app

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"sync"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
	"kephal/internal/tern"
)

type dagAgentRunBinding struct {
	dagRunID       string
	nodeID         string
	attempt        int
	attemptDir     string
	depth          int
	env            []domain.EnvVar // DAG identity env exported to the agent CLI process
	outputs        []string
	rwPaths        []string
	allowSubagents bool
	allowAskUser   bool
	node           tern.ResolvedNode // sandbox_cfg source for the agent process
	runDir         string

	mu                sync.Mutex
	hasReport         bool
	reportedPorts     []string
	reportedSummary   string
	reportedArtifacts []string
	rejectedApprovals []string
	observedWrites    []string
}

func (e *dagEngine) registerAgentRunBinding(runID string, b *dagAgentRunBinding) {
	if e == nil || strings.TrimSpace(runID) == "" || b == nil {
		return
	}
	e.activeRunsMu.Lock()
	if e.activeRuns == nil {
		e.activeRuns = make(map[string]*dagAgentRunBinding)
	}
	e.activeRuns[runID] = b
	e.activeRunsMu.Unlock()
}

func (e *dagEngine) unregisterAgentRunBinding(runID string) {
	if e == nil || strings.TrimSpace(runID) == "" {
		return
	}
	e.activeRunsMu.Lock()
	delete(e.activeRuns, runID)
	e.activeRunsMu.Unlock()
}

func (e *dagEngine) bindingForAgentRun(runID string) *dagAgentRunBinding {
	if e == nil || strings.TrimSpace(runID) == "" {
		return nil
	}
	e.activeRunsMu.Lock()
	defer e.activeRunsMu.Unlock()
	return e.activeRuns[runID]
}

// processEnvForAgentRun returns the DAG identity environment for a node's agent
// run, or nil for runs that are not DAG node runs.
func (e *dagEngine) processEnvForAgentRun(runID string) []domain.EnvVar {
	b := e.bindingForAgentRun(runID)
	if b == nil {
		return nil
	}
	return slices.Clone(b.env)
}

func (e *dagEngine) recordRejectedApproval(runID string, req agent.ApprovalRequest) {
	b := e.bindingForAgentRun(runID)
	if b == nil {
		return
	}
	entry := fmt.Sprintf("[approval auto-rejected] method=%s summary=%s", strings.TrimSpace(req.Method), strings.TrimSpace(req.Summary))
	b.mu.Lock()
	b.rejectedApprovals = append(b.rejectedApprovals, entry)
	dir := b.attemptDir
	b.mu.Unlock()
	if dir != "" {
		_ = os.MkdirAll(dir, 0o700)
		f, err := os.OpenFile(filepath.Join(dir, "output.md"), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
		if err == nil {
			_, _ = f.WriteString("\n" + entry + "\n")
			_ = f.Close()
		}
	}
}

func (b *dagAgentRunBinding) setReport(ports []string, summary string, artifacts []string) {
	b.mu.Lock()
	b.hasReport = true
	b.reportedPorts = slices.Clone(ports)
	b.reportedSummary = truncateDAGSummary(summary, dagNodeSummaryMaxRunes)
	b.reportedArtifacts = slices.Clone(artifacts)
	b.mu.Unlock()
}

func (b *dagAgentRunBinding) addObservedWrites(paths []string) {
	if b == nil || len(paths) == 0 {
		return
	}
	b.mu.Lock()
	for _, p := range paths {
		p = tern.NormalizeMountPath(p)
		if p != "" && !slices.Contains(b.observedWrites, p) {
			b.observedWrites = append(b.observedWrites, p)
		}
	}
	b.mu.Unlock()
}

func (b *dagAgentRunBinding) getObservedWrites() []string {
	if b == nil {
		return nil
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	return slices.Clone(b.observedWrites)
}

func (b *dagAgentRunBinding) getReport() (ports []string, summary string, artifacts []string, ok bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if !b.hasReport {
		return nil, "", nil, false
	}
	return slices.Clone(b.reportedPorts), b.reportedSummary, slices.Clone(b.reportedArtifacts), true
}

type dagAgentRunner struct {
	engine *dagEngine
}

func (r *dagAgentRunner) Run(ctx context.Context, attempt nodeAttemptSpec) ([]string, string, []string, error) {
	a := r.engine.app
	if a == nil || a.db == nil {
		return nil, "", nil, fmt.Errorf("app store unavailable for agent node %q", attempt.Node.ID)
	}
	runtimeID := dagNodeRuntime(attempt.Node)
	if _, exists := a.adapters[runtimeID]; !exists {
		return nil, "", nil, fmt.Errorf("agent runtime %q is not registered", runtimeID)
	}

	role := domain.RoleDAGNode
	permMode := domain.ModeFullAccess
	if attempt.Node.IsReadOnly() {
		role = domain.RoleDAGNodeReadOnly
		permMode = domain.ModeApprovalRequired
	}

	threadTitle := fmt.Sprintf("[DAG %s] %s #%d", attempt.DAGRunID, attempt.Node.Title, attempt.Attempt)
	if strings.TrimSpace(attempt.Node.Title) == "" {
		threadTitle = fmt.Sprintf("[DAG %s] %s #%d", attempt.DAGRunID, attempt.Node.ID, attempt.Attempt)
	}

	thread := domain.Thread{
		ID:             domain.ID(),
		ProjectID:      attempt.ProjectID,
		Title:          threadTitle,
		Runtime:        runtimeID,
		Worktree:       attempt.Cwd,
		Role:           role,
		PermissionMode: permMode,
		WorkspaceMode:  domain.WorkspaceLocal,
	}

	// Node model / effort pins resolve through the same catalog matcher and effort
	// clamping used for agent-started sessions (resolveSubagentModel/Effort).
	if err := a.applyDAGNodeModel(ctx, &thread, attempt.Node); err != nil {
		return nil, "", nil, fmt.Errorf("agent node %q: %w", attempt.Node.ID, err)
	}

	binding := &dagAgentRunBinding{
		dagRunID:       attempt.DAGRunID,
		nodeID:         attempt.Node.ID,
		attempt:        attempt.Attempt,
		attemptDir:     attempt.AttemptDir,
		depth:          attempt.Depth,
		env:            dagNodeProcessEnv(attempt),
		outputs:        slices.Clone(attempt.Node.Outputs),
		rwPaths:        tern.NodeRWPaths(attempt.Node),
		allowSubagents: strings.EqualFold(strings.TrimSpace(attempt.Props["allow_subagents"]), "true"),
		allowAskUser:   strings.EqualFold(strings.TrimSpace(attempt.Props["allow_ask_user"]), "true"),
		node:           attempt.Node,
		runDir:         attempt.RunDir,
	}

	prompt := buildDAGAgentPrompt(attempt)
	var createdRun domain.Run
	_, err := a.db.Command(ctx, domain.ID(), "dag-agent-start:"+attempt.DAGRunID+":"+attempt.Node.ID, func(c *store.Command) (any, error) {
		pid, perr := c.EnsureDAGProject(attempt.ProjectID, attempt.Cwd)
		if perr != nil {
			return nil, perr
		}
		thread.ProjectID = pid
		if _, cerr := c.CreateThread(thread); cerr != nil {
			return nil, cerr
		}
		var eerr error
		createdRun, eerr = c.Enqueue(thread.ID, prompt, "agent", false)
		if eerr == nil {
			// Register binding before Command commits & signals the run scheduler so
			// eager MCP clients (e.g. pi_agent_rust) always observe Bound=true.
			r.engine.registerAgentRunBinding(createdRun.ID, binding)
		}
		return createdRun, eerr
	})
	if err != nil {
		if createdRun.ID != "" {
			r.engine.unregisterAgentRunBinding(createdRun.ID)
		}
		return nil, "", nil, fmt.Errorf("enqueue agent node %q: %w", attempt.Node.ID, err)
	}
	defer r.engine.unregisterAgentRunBinding(createdRun.ID)
	// The node thread gets no further turns: drop its warm CLI process (Pi
	// keeps one after an aborted turn) so a cancelled node leaves nothing behind.
	defer a.evictThreadSessions([]string{thread.ID})
	defer func() {
		if attempt.RecordObservedWrites != nil {
			attempt.RecordObservedWrites(binding.getObservedWrites())
		}
	}()

	_ = a.db.UpdateDAGNodeAttemptBinding(ctx, attempt.DAGRunID, attempt.Node.ID, attempt.Attempt, thread.ID, createdRun.ID)

	finalRun, waitErr := waitForDomainRunTerminal(ctx, a, createdRun.ID)
	timelineText, lastAssistant := collectDAGThreadOutput(a.db, thread.ID, binding)
	if attempt.AttemptDir != "" {
		_ = os.MkdirAll(attempt.AttemptDir, 0o700)
		_ = os.WriteFile(filepath.Join(attempt.AttemptDir, "output.md"), []byte(timelineText), 0o600)
	}

	if waitErr != nil {
		return nil, truncateDAGSummary(lastAssistant, dagNodeSummaryMaxRunes), nil, waitErr
	}
	if finalRun.State != domain.Completed {
		detail := strings.TrimSpace(finalRun.Detail)
		if detail == "" {
			detail = fmt.Sprintf("agent run %s ended with state %s", finalRun.ID, finalRun.State)
		}
		err := fmt.Errorf("agent node %q: %s", attempt.Node.ID, detail)
		if agent.IsAuthOrVerificationError(detail) {
			err = dagNodeAuthError{Err: err}
		}
		return nil, truncateDAGSummary(detail, dagNodeSummaryMaxRunes), nil, err
	}

	// 1. Check explicit dag_node_result report.
	if ports, summary, artifacts, ok := binding.getReport(); ok {
		if summary == "" {
			summary = truncateDAGSummary(lastAssistant, dagNodeSummaryMaxRunes)
		}
		return ports, summary, artifacts, nil
	}

	// 2. Fallback: single output port auto-selected when run completed without tool call.
	if len(attempt.Node.Outputs) == 1 {
		summary := truncateDAGSummary(lastAssistant, dagNodeSummaryMaxRunes)
		if summary == "" {
			summary = fmt.Sprintf("node %s completed", attempt.Node.ID)
		}
		return []string{attempt.Node.Outputs[0]}, summary, nil, nil
	}

	// 3. Multi-output fallback: send one concise follow-up turn asking for dag_node_result.
	followupPrompt := fmt.Sprintf(
		"You completed your work without calling `dag_node_result` (or `mcp__kephal__dag_node_result` when prefixed by your runtime). Call `dag_node_result` / `mcp__kephal__dag_node_result` now with `ports` chosen from [%s] and a concise `summary` (<= 1000 chars).",
		strings.Join(attempt.Node.Outputs, ", "),
	)
	var followupRun domain.Run
	_, ferr := a.db.Command(ctx, domain.ID(), "dag-agent-followup:"+attempt.DAGRunID+":"+attempt.Node.ID, func(c *store.Command) (any, error) {
		var eerr error
		followupRun, eerr = c.Enqueue(thread.ID, followupPrompt, "agent", false)
		if eerr == nil {
			r.engine.registerAgentRunBinding(followupRun.ID, binding)
		}
		return followupRun, eerr
	})
	if ferr != nil {
		if followupRun.ID != "" {
			r.engine.unregisterAgentRunBinding(followupRun.ID)
		}
		return nil, truncateDAGSummary(lastAssistant, dagNodeSummaryMaxRunes), nil, fmt.Errorf("enqueue followup for node %q: %w", attempt.Node.ID, ferr)
	}
	defer r.engine.unregisterAgentRunBinding(followupRun.ID)
	_ = a.db.UpdateDAGNodeAttemptBinding(ctx, attempt.DAGRunID, attempt.Node.ID, attempt.Attempt, thread.ID, followupRun.ID)

	followupFinal, fWaitErr := waitForDomainRunTerminal(ctx, a, followupRun.ID)
	timelineText, lastAssistant = collectDAGThreadOutput(a.db, thread.ID, binding)
	if attempt.AttemptDir != "" {
		_ = os.WriteFile(filepath.Join(attempt.AttemptDir, "output.md"), []byte(timelineText), 0o600)
	}
	if fWaitErr != nil {
		return nil, truncateDAGSummary(lastAssistant, dagNodeSummaryMaxRunes), nil, fWaitErr
	}
	if followupFinal.State == domain.Completed {
		if ports, summary, artifacts, ok := binding.getReport(); ok {
			if summary == "" {
				summary = truncateDAGSummary(lastAssistant, dagNodeSummaryMaxRunes)
			}
			return ports, summary, artifacts, nil
		}
	}

	return nil, truncateDAGSummary(lastAssistant, dagNodeSummaryMaxRunes), nil,
		fmt.Errorf("agent node %q finished without calling dag_node_result even after follow-up (valid outputs: %v)", attempt.Node.ID, attempt.Node.Outputs)
}

func waitForDomainRunTerminal(ctx context.Context, a *App, runID string) (domain.Run, error) {
	for {
		sig := a.db.Signal()
		r, err := a.db.Run(runID)
		if err != nil {
			return domain.Run{}, err
		}
		switch r.State {
		case domain.Completed, domain.Failed, domain.Cancelled, domain.Interrupted, domain.NeedsReconcile:
			return r, nil
		}
		select {
		case <-sig:
		case <-ctx.Done():
			a.cancelAgentRun(runID)
			return r, ctx.Err()
		}
	}
}

func (a *App) cancelAgentRun(runID string) {
	a.mu.Lock()
	ch := a.active[runID]
	a.mu.Unlock()
	if ch != nil {
		offer(ch, agent.Control{Kind: "cancel"})
	}
	_, _ = a.db.Command(context.Background(), domain.ID(), "dag-cancel:"+runID, func(c *store.Command) (any, error) {
		return c.Cancel(runID)
	})
}

func collectDAGThreadOutput(db *store.Store, threadID string, binding *dagAgentRunBinding) (full string, lastAssistant string) {
	entries, _, err := db.HistoryWithOptions(threadID, 0, store.TimelineOptions{Limit: 240})
	var b strings.Builder
	if err == nil {
		for _, e := range entries {
			if e.Kind == "input" {
				continue
			}
			txt := strings.TrimSpace(e.Text)
			if txt == "" {
				continue
			}
			if e.Kind == "assistant" {
				lastAssistant = txt
			}
			if b.Len() > 0 {
				b.WriteString("\n\n")
			}
			if e.Title != "" {
				b.WriteString(fmt.Sprintf("### %s (%s)\n", e.Title, e.Kind))
			}
			b.WriteString(txt)
		}
	}
	if binding != nil {
		binding.mu.Lock()
		rejected := slices.Clone(binding.rejectedApprovals)
		binding.mu.Unlock()
		for _, r := range rejected {
			if b.Len() > 0 {
				b.WriteString("\n\n")
			}
			b.WriteString(r)
		}
	}
	return b.String(), lastAssistant
}

func renderDAGTemplateText(tmpl, goal string, props map[string]string) string {
	out := strings.ReplaceAll(tmpl, "{{goal}}", goal)
	if len(props) > 0 {
		keys := make([]string, 0, len(props))
		for k := range props {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, k := range keys {
			out = strings.ReplaceAll(out, "{{"+k+"}}", props[k])
		}
	}
	return out
}

// buildDAGAgentPrompt builds the bounded node context according to Design 6.2:
// goal, rendered prompt + sandbox boundary rules, direct upstream summaries &
// file paths, and the dag_node_result output port contract.
func buildDAGAgentPrompt(attempt nodeAttemptSpec) string {
	var b strings.Builder
	b.WriteString("# Workflow Node Execution\n\n")
	if strings.TrimSpace(attempt.Goal) != "" {
		b.WriteString("## Goal\n")
		b.WriteString(strings.TrimSpace(attempt.Goal))
		b.WriteString("\n\n")
	}

	rendered := strings.TrimSpace(renderDAGTemplateText(attempt.Node.Prompt, attempt.Goal, attempt.Props))
	if rendered != "" {
		b.WriteString("## Instructions\n")
		b.WriteString(rendered)
		b.WriteString("\n\n")
	}

	if len(attempt.Node.Sandbox.Mounts) > 0 || attempt.Node.IsReadOnly() {
		b.WriteString("## Sandbox Path Rules\n")
		if attempt.Node.IsReadOnly() {
			b.WriteString("- Mode: readonly (do not modify workspace files).\n")
		} else {
			b.WriteString(fmt.Sprintf("- Mode: %s\n", attempt.Node.Sandbox.Mode))
		}
		for _, m := range attempt.Node.Sandbox.Mounts {
			b.WriteString(fmt.Sprintf("- `%s`: %s\n", tern.NormalizeMountPath(m.Path), strings.ToLower(strings.TrimSpace(m.Access))))
		}
		b.WriteByte('\n')
	}

	if len(attempt.Upstreams) > 0 {
		b.WriteString("## Upstream Context\n")
		for _, up := range attempt.Upstreams {
			b.WriteString(fmt.Sprintf("### %s (%s)\n", up.Title, up.NodeID))
			if len(up.Ports) > 0 {
				b.WriteString(fmt.Sprintf("- Selected ports: %s\n", strings.Join(up.Ports, ", ")))
			}
			if up.Summary != "" {
				b.WriteString("- Summary: " + truncateDAGSummary(up.Summary, dagNodeSummaryMaxRunes) + "\n")
			}
			if up.OutputRel != "" {
				b.WriteString("- Full output file: " + up.OutputRel + "\n")
			}
			for _, art := range up.Artifacts {
				b.WriteString("- Artifact: " + art + "\n")
			}
			b.WriteByte('\n')
		}
	}

	b.WriteString("## Output Contract\n")
	b.WriteString(fmt.Sprintf("Valid output ports: %s\n", strings.Join(attempt.Node.Outputs, ", ")))
	b.WriteString("Before finishing, call the `dag_node_result` (or `mcp__kephal__dag_node_result` when prefixed by your runtime) MCP tool with `ports` (subset of valid output ports), a concise `summary` (<= 1000 chars), and optional `artifacts` paths.\n")
	return b.String()
}
