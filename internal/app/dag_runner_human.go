package app

import (
	"context"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"kephal/internal/store"
	"kephal/internal/tern"
)

// enterHumanGate aggregates direct upstream evidence for a human gate node,
// persists its briefing summary, and fires the out-of-band notifier at most
// once per waiting_human cycle (guarded by dag_node_states.notified_at).
func (c *dagRunController) enterHumanGate(eff tern.SchedEffect) {
	rn, ok := c.wf.NodeByID(eff.NodeID)
	if !ok {
		return
	}
	snap, err := c.engine.app.db.GetDAGRun(c.engine.ctx, c.runID)
	if err != nil {
		return
	}
	upstreams := collectDirectUpstreams(c.wf, snap, rn.ID)
	var summaryParts []string
	var artifacts []string
	for _, up := range upstreams {
		if up.Summary != "" {
			summaryParts = append(summaryParts, fmt.Sprintf("[%s] %s", up.Title, up.Summary))
		}
		if up.OutputRel != "" && !slices.Contains(artifacts, up.OutputRel) {
			artifacts = append(artifacts, up.OutputRel)
		}
		for _, a := range up.Artifacts {
			if a != "" && !slices.Contains(artifacts, a) {
				artifacts = append(artifacts, a)
			}
		}
	}
	summary := truncateDAGSummary(strings.Join(summaryParts, "\n"), dagNodeSummaryMaxRunes)
	if summary == "" && strings.TrimSpace(rn.Prompt) != "" {
		summary = truncateDAGSummary(rn.Prompt, dagNodeSummaryMaxRunes)
	}

	// Write briefing to attempt directory so CLI/GUI/MCP can link to it.
	if snap.Run.RunDir != "" && eff.Attempt > 0 {
		attDir := filepath.Join(snap.Run.RunDir, "nodes", rn.ID, fmt.Sprintf("attempt-%d", eff.Attempt))
		_ = os.MkdirAll(attDir, 0o700)
		var b strings.Builder
		b.WriteString("# Human Gate: " + rn.Title + "\n\n")
		if summary != "" {
			b.WriteString(summary + "\n\n")
		}
		if len(artifacts) > 0 {
			b.WriteString("## Artifacts\n")
			for _, a := range artifacts {
				b.WriteString("- " + a + "\n")
			}
		}
		_ = os.WriteFile(filepath.Join(attDir, "output.md"), []byte(b.String()), 0o600)
	}

	if summary != "" {
		if recs := updateNodeSummaryRecord(snap, rn.ID, summary, c.engine.now().Unix()); len(recs) > 0 {
			_ = c.engine.app.db.UpsertDAGNodeStates(c.engine.ctx, c.runID, recs)
		}
	}

	// Notify at most once per waiting_human block cycle (checked via notified_at).
	alreadyNotified := false
	for _, ns := range snap.Nodes {
		if ns.NodeID == rn.ID && ns.NotifiedAt != nil {
			alreadyNotified = true
			break
		}
	}
	if !alreadyNotified {
		if notifier := c.engine.getNotifier(); notifier != nil {
			defaultPort := ""
			if len(rn.Outputs) > 0 {
				defaultPort = rn.Outputs[0]
			}
			if nerr := notifier.NotifyHumanGate(c.runCtx, dagHumanGateNotice{
				DAGRunID:       c.runID,
				WorkflowID:     snap.Run.WorkflowID,
				WorkflowName:   snap.Run.WorkflowName,
				NodeID:         rn.ID,
				NodeTitle:      rn.Title,
				AvailablePorts: slices.Clone(rn.Outputs),
				DefaultPort:    defaultPort,
				Summary:        summary,
				Artifacts:      artifacts,
			}); nerr == nil {
				_ = c.engine.app.db.MarkDAGNodeNotified(c.engine.ctx, c.runID, rn.ID, c.engine.now().Unix())
			} else {
				slog.Warn("dag human gate notification failed", "run_id", c.runID, "node_id", rn.ID, "error", nerr)
			}
		}
	}
}

// checkHumanExpired cancels the run with error code human_gate_expired if any
// waiting_human node has exceeded dagHumanExpireDuration (7 days).
func (c *dagRunController) checkHumanExpired() bool {
	snap, err := c.engine.app.db.GetDAGRun(c.engine.ctx, c.runID)
	if err != nil {
		return false
	}
	if tern.DAGRunExecState(snap.Run.State) != tern.RunWaitingHuman {
		return false
	}
	nowUnix := c.engine.now().Unix()
	limitSec := int64(dagHumanExpireDuration / time.Second)
	for _, ns := range snap.Nodes {
		if ns.State == string(tern.NodeWaitingHuman) && ns.BlockedSince != nil {
			if nowUnix-*ns.BlockedSince >= limitSec {
				c.runCancel()
				c.applyAndDispatch(tern.SchedEvent{
					Kind:   tern.EventCancel,
					Reason: "human_gate_expired",
				}, nil, nil)
				return true
			}
		}
	}
	return false
}

// CheckHumanGateExpirations immediately evaluates 7-day expiration across all
// waiting_human runs using the engine's injectable clock.
func (e *dagEngine) CheckHumanGateExpirations(ctx context.Context) int {
	if e == nil || e.app == nil || e.app.db == nil {
		return 0
	}
	runs, err := e.app.db.ListDAGRuns(ctx, store.DAGRunListFilter{
		States: []string{string(tern.RunWaitingHuman)},
		Limit:  200,
	})
	if err != nil {
		return 0
	}
	nowUnix := e.now().Unix()
	limitSec := int64(dagHumanExpireDuration / time.Second)
	expiredCount := 0
	for _, run := range runs {
		snap, gerr := e.app.db.GetDAGRun(ctx, run.ID)
		if gerr != nil {
			continue
		}
		expired := false
		for _, ns := range snap.Nodes {
			if ns.State == string(tern.NodeWaitingHuman) && ns.BlockedSince != nil && nowUnix-*ns.BlockedSince >= limitSec {
				expired = true
				break
			}
		}
		if !expired {
			continue
		}
		expiredCount++
		e.mu.Lock()
		ctrl := e.controllers[run.ID]
		e.mu.Unlock()
		if ctrl != nil {
			reply := make(chan error, 1)
			select {
			case ctrl.evCh <- dagControllerEvent{kind: "expire_human", reason: "human_gate_expired", reply: reply}:
				select {
				case <-reply:
				case <-ctx.Done():
				case <-ctrl.done:
				}
			case <-ctx.Done():
			case <-ctrl.done:
			}
		} else {
			_, _ = e.CancelRun(ctx, run.ID, "human_gate_expired")
		}
	}
	return expiredCount
}

// Recover resumes unfinished waiting_human and running DAG runs on Daemon startup
// according to Design 5.1.
func (e *dagEngine) Recover(ctx context.Context) {
	if e == nil || e.app == nil || e.app.db == nil {
		return
	}
	unfinished, err := e.app.db.ListDAGRuns(ctx, store.DAGRunListFilter{
		States: []string{string(tern.RunWaitingHuman), string(tern.RunRunning)},
		Limit:  200,
	})
	if err != nil {
		slog.Warn("dag recover list unfinished runs failed", "error", err)
		return
	}
	for _, run := range unfinished {
		snap, gerr := e.app.db.GetDAGRun(ctx, run.ID)
		if gerr != nil {
			continue
		}
		wf, props, err := dagRunWorkflowAndProps(snap.Run)
		if err != nil {
			continue
		}

		switch tern.DAGRunExecState(snap.Run.State) {
		case tern.RunWaitingHuman:
			e.spawnRecoveredController(snap.Run, wf, props, nil, true)

		case tern.RunRunning:
			e.recoverRunningDAG(ctx, snap, wf, props)
		}
	}
}

func (e *dagEngine) spawnRecoveredController(runRec store.DAGRunRecord, wf tern.ResolvedWorkflow, props map[string]string, effects []tern.SchedEffect, checkExpiry bool) {
	ctrl := e.newController(runRec, wf, props, 0)
	e.mu.Lock()
	if _, exists := e.controllers[runRec.ID]; exists {
		e.mu.Unlock()
		return
	}
	e.controllers[runRec.ID] = ctrl
	e.mu.Unlock()

	e.wg.Add(1)
	go func(id string, c *dagRunController) {
		defer e.wg.Done()
		defer func() {
			e.mu.Lock()
			if e.controllers[id] == c {
				delete(e.controllers, id)
			}
			e.mu.Unlock()
		}()
		if checkExpiry && c.checkHumanExpired() {
			return
		}
		for _, eff := range effects {
			c.scheduleOrLaunchEffect(eff)
		}
		c.run(false)
	}(runRec.ID, ctrl)
}

// interruptRunningAttempts closes every attempt of snap that is still running
// as interrupted with errText.
func interruptRunningAttempts(snap store.DAGRunSnapshot, errText string, now int64) []store.DAGAttemptFinish {
	var out []store.DAGAttemptFinish
	for _, att := range snap.Attempts {
		if att.State != string(tern.NodeRunning) {
			continue
		}
		out = append(out, store.DAGAttemptFinish{
			DAGRunID:   snap.Run.ID,
			NodeID:     att.NodeID,
			Attempt:    att.Attempt,
			State:      string(tern.NodeInterrupted),
			Error:      errText,
			EndedAt:    now,
			DurationMs: max(int64(0), (now-att.StartedAt)*1000),
		})
	}
	return out
}

// parkDAGRunInterrupted leaves run open as interrupted with errText, marking
// nodes interrupted, so `kephal flow resume --retry-interrupted` re-runs them.
func (e *dagEngine) parkDAGRunInterrupted(ctx context.Context, run store.DAGRunRecord, errText string, nodes []store.DAGNodeStateRecord, finish []store.DAGAttemptFinish, now int64) error {
	run.State = string(tern.RunInterrupted)
	run.Error = errText
	run.UpdatedAt = now
	nodes = slices.Clone(nodes)
	for i := range nodes {
		nodes[i].State = string(tern.NodeInterrupted)
		nodes[i].UpdatedAt = now
	}
	return e.commitDAGStep(ctx, store.DAGStepMutation{
		DAGRunID:       run.ID,
		Run:            &run,
		NodeStates:     nodes,
		FinishAttempts: finish,
		EventKind:      "DAGRunUpdated",
	})
}

func (e *dagEngine) recoverRunningDAG(ctx context.Context, snap store.DAGRunSnapshot, wf tern.ResolvedWorkflow, props map[string]string) {
	now := e.now().Unix()
	var interruptedNodes []store.DAGNodeStateRecord
	hasWritableAgent := false
	for _, ns := range snap.Nodes {
		if ns.State != string(tern.NodeRunning) && ns.State != string(tern.NodeReady) {
			continue
		}
		interruptedNodes = append(interruptedNodes, ns)
		if rn, ok := wf.NodeByID(ns.NodeID); ok && rn.RunnerKind == "agent" && rn.IsWritable() {
			hasWritableAgent = true
		}
	}

	finishInterrupted := interruptRunningAttempts(snap, "interrupted by daemon restart", now)
	attemptsInIter := make(map[string]map[int]int)
	for _, att := range snap.Attempts {
		byIter := attemptsInIter[att.NodeID]
		if byIter == nil {
			byIter = make(map[int]int)
			attemptsInIter[att.NodeID] = byIter
		}
		byIter[att.Iteration]++
	}

	if len(interruptedNodes) == 0 {
		// No running nodes (e.g. crashed before initial EventStart); start normally.
		ctrl := e.newController(snap.Run, wf, props, 0)
		e.mu.Lock()
		e.controllers[snap.Run.ID] = ctrl
		e.mu.Unlock()
		e.wg.Add(1)
		go func() {
			defer e.wg.Done()
			defer func() {
				e.mu.Lock()
				if e.controllers[snap.Run.ID] == ctrl {
					delete(e.controllers, snap.Run.ID)
				}
				e.mu.Unlock()
			}()
			ctrl.run(true)
		}()
		return
	}

	if hasWritableAgent {
		// Writable agent node interrupted: preserve state as 'interrupted' for explicit resume.
		_ = e.parkDAGRunInterrupted(ctx, snap.Run,
			formatDAGError("interrupted", "writable agent node interrupted during daemon restart; run `kephal flow resume --retry-interrupted`"),
			interruptedNodes, finishInterrupted, now)
		return
	}

	// Read-only or shell/judge nodes: auto-retry once within the same iteration.
	var updatedNodes []store.DAGNodeStateRecord
	var newAttempts []store.DAGNodeAttemptRecord
	var effects []tern.SchedEffect
	retryExhausted := ""
	for _, ns := range interruptedNodes {
		iter := max(ns.Iterations, 1)
		if attemptsInIter[ns.NodeID][iter] >= 2 {
			retryExhausted = ns.NodeID
			break
		}
		ns.State = string(tern.NodeRunning)
		ns.Attempts++
		ns.Iterations = iter
		ns.UpdatedAt = now
		updatedNodes = append(updatedNodes, ns)
		newAttempts = append(newAttempts, store.DAGNodeAttemptRecord{
			DAGRunID:          snap.Run.ID,
			NodeID:            ns.NodeID,
			Attempt:           ns.Attempts,
			Iteration:         iter,
			State:             "running",
			SelectedPortsJSON: "[]",
			ArtifactsJSON:     "[]",
			StartedAt:         now,
		})
		effects = append(effects, tern.SchedEffect{
			Kind:      tern.EffectStartNode,
			NodeID:    ns.NodeID,
			Attempt:   ns.Attempts,
			Iteration: iter,
			Retry:     true,
		})
	}

	if retryExhausted != "" {
		runRec := snap.Run
		ended := now
		runRec.State = string(tern.RunFailed)
		runRec.Error = formatDAGError("interrupted_retry_exhausted", fmt.Sprintf("node %q already used its same-iteration retry before restart", retryExhausted))
		runRec.UpdatedAt = now
		runRec.EndedAt = &ended
		failNodes := make([]store.DAGNodeStateRecord, 0, len(interruptedNodes))
		for _, ns := range interruptedNodes {
			ns.State = string(tern.NodeFailed)
			ns.UpdatedAt = now
			failNodes = append(failNodes, ns)
		}
		_ = e.commitDAGStep(ctx, store.DAGStepMutation{
			DAGRunID:       snap.Run.ID,
			Run:            &runRec,
			NodeStates:     failNodes,
			FinishAttempts: finishInterrupted,
			EventKind:      "DAGRunUpdated",
		})
		return
	}

	if err := e.commitDAGStep(ctx, store.DAGStepMutation{
		DAGRunID:       snap.Run.ID,
		NodeStates:     updatedNodes,
		NewAttempts:    newAttempts,
		FinishAttempts: finishInterrupted,
		EventKind:      "DAGRunUpdated",
	}); err != nil {
		slog.Warn("dag recover commit retry failed", "run_id", snap.Run.ID, "error", err)
		return
	}
	e.spawnRecoveredController(snap.Run, wf, props, effects, false)
}
