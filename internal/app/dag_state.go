package app

import (
	"fmt"
	"strings"

	"github.com/MoeForge/moego/json"

	"kephal/internal/store"
	"kephal/internal/tern"
)

type dagNodePersistMeta struct {
	LastSummary   *string
	LastRunID     *string
	LastOutputRel *string
	BlockedSince  *int64
	NotifiedAt    *int64
	ClearBlocked  bool
}

// dagRunStateFromSnapshot reconstructs the pure scheduler RunState from
// persisted dag_runs, dag_node_states, and dag_node_attempts rows.
func dagRunStateFromSnapshot(wf tern.ResolvedWorkflow, snap store.DAGRunSnapshot) tern.RunState {
	st := tern.NewRunState(wf)
	st.State = tern.DAGRunExecState(strings.TrimSpace(snap.Run.State))
	if st.State == "" {
		st.State = tern.RunPending
	}
	if raw := strings.TrimSpace(snap.Run.TerminalPortsJSON); raw != "" && raw != "[]" {
		var ports []string
		if json.Unmarshal([]byte(raw), &ports) == nil {
			st.TerminalPorts = ports
		}
	}
	if errText := strings.TrimSpace(snap.Run.Error); errText != "" {
		if code, msg, ok := strings.Cut(errText, ": "); ok && isDAGErrorCode(code) {
			st.ErrorCode = code
			st.ErrorMessage = msg
		} else {
			st.ErrorMessage = errText
		}
	}

	// Count total attempts per (node_id, iteration); retries in an iteration = max(count-1, 0).
	attemptsByNodeIter := make(map[string]map[int]int)
	for _, att := range snap.Attempts {
		byIter := attemptsByNodeIter[att.NodeID]
		if byIter == nil {
			byIter = make(map[int]int)
			attemptsByNodeIter[att.NodeID] = byIter
		}
		byIter[att.Iteration]++
	}

	for _, ns := range snap.Nodes {
		var lastPorts []string
		if raw := strings.TrimSpace(ns.LastPortsJSON); raw != "" && raw != "[]" {
			_ = json.Unmarshal([]byte(raw), &lastPorts)
		}
		state := tern.NodeExecState(strings.TrimSpace(ns.State))
		if state == "" {
			state = tern.NodePending
		}
		retries := 0
		if state != tern.NodePending && ns.Iterations > 0 {
			if byIter := attemptsByNodeIter[ns.NodeID]; byIter != nil && byIter[ns.Iterations] > 1 {
				retries = byIter[ns.Iterations] - 1
			}
		}
		st.Nodes[ns.NodeID] = tern.NodeRunState{
			State:      state,
			Iterations: ns.Iterations,
			Retries:    retries,
			Attempts:   ns.Attempts,
			LastPorts:  lastPorts,
		}
	}
	return st
}

// dagInitialNodeStates creates initial pending dag_node_states rows for a new run.
func dagInitialNodeStates(dagRunID string, wf tern.ResolvedWorkflow, now int64) []store.DAGNodeStateRecord {
	out := make([]store.DAGNodeStateRecord, 0, len(wf.Nodes))
	for _, n := range wf.Nodes {
		out = append(out, store.DAGNodeStateRecord{
			DAGRunID:      dagRunID,
			NodeID:        n.ID,
			State:         string(tern.NodePending),
			LastPortsJSON: "[]",
			UpdatedAt:     now,
		})
	}
	return out
}

// dagStepMutationFromAdvance converts a pure Advance transition and its effects
// into a single-transaction store.DAGStepMutation while preserving per-node metadata.
func dagStepMutationFromAdvance(
	prevSnap store.DAGRunSnapshot,
	wf tern.ResolvedWorkflow,
	next tern.RunState,
	effects []tern.SchedEffect,
	finishAttempts []store.DAGAttemptFinish,
	nodeMeta map[string]dagNodePersistMeta,
	runSummary string,
	now int64,
) store.DAGStepMutation {
	runRec := prevSnap.Run
	runRec.State = string(next.State)
	runRec.UpdatedAt = now
	if len(next.TerminalPorts) > 0 {
		if b, err := json.Marshal(next.TerminalPorts); err == nil {
			runRec.TerminalPortsJSON = string(b)
		}
	} else {
		runRec.TerminalPortsJSON = "[]"
	}
	if strings.TrimSpace(runSummary) != "" {
		runRec.Summary = runSummary
	}
	if next.ErrorCode != "" || next.ErrorMessage != "" {
		runRec.Error = formatDAGError(next.ErrorCode, next.ErrorMessage)
	}
	if next.State.IsTerminal() && runRec.EndedAt == nil {
		ended := now
		runRec.EndedAt = &ended
	}

	prevNodeByID := make(map[string]store.DAGNodeStateRecord, len(prevSnap.Nodes))
	for _, pn := range prevSnap.Nodes {
		prevNodeByID[pn.NodeID] = pn
	}

	var newAttempts []store.DAGNodeAttemptRecord
	waitingHumanEffect := make(map[string]bool)
	for _, eff := range effects {
		switch eff.Kind {
		case tern.EffectStartNode:
			newAttempts = append(newAttempts, store.DAGNodeAttemptRecord{
				DAGRunID:          runRec.ID,
				NodeID:            eff.NodeID,
				Attempt:           eff.Attempt,
				Iteration:         max(eff.Iteration, 1),
				State:             "running",
				SelectedPortsJSON: "[]",
				ArtifactsJSON:     "[]",
				StartedAt:         now,
			})
		case tern.EffectWaitHuman:
			waitingHumanEffect[eff.NodeID] = true
			newAttempts = append(newAttempts, store.DAGNodeAttemptRecord{
				DAGRunID:          runRec.ID,
				NodeID:            eff.NodeID,
				Attempt:           eff.Attempt,
				Iteration:         max(eff.Iteration, 1),
				State:             "waiting_human",
				SelectedPortsJSON: "[]",
				ArtifactsJSON:     "[]",
				StartedAt:         now,
			})
		}
	}

	nodeRecords := make([]store.DAGNodeStateRecord, 0, len(wf.Nodes))
	for _, n := range wf.Nodes {
		ns := next.Nodes[n.ID]
		rec := prevNodeByID[n.ID]
		rec.DAGRunID = runRec.ID
		rec.NodeID = n.ID
		rec.State = string(ns.State)
		rec.Attempts = ns.Attempts
		rec.Iterations = ns.Iterations
		rec.UpdatedAt = now
		if len(ns.LastPorts) > 0 {
			if b, err := json.Marshal(ns.LastPorts); err == nil {
				rec.LastPortsJSON = string(b)
			}
		} else {
			rec.LastPortsJSON = "[]"
		}

		if waitingHumanEffect[n.ID] {
			blocked := now
			rec.BlockedSince = &blocked
			rec.NotifiedAt = nil
		} else if ns.State != tern.NodeWaitingHuman {
			rec.BlockedSince = nil
			rec.NotifiedAt = nil
		}

		if meta, ok := nodeMeta[n.ID]; ok {
			if meta.LastSummary != nil {
				rec.LastSummary = *meta.LastSummary
			}
			if meta.LastRunID != nil {
				rec.LastRunID = *meta.LastRunID
			}
			if meta.LastOutputRel != nil {
				rec.LastOutputRel = *meta.LastOutputRel
			}
			if meta.BlockedSince != nil {
				v := *meta.BlockedSince
				rec.BlockedSince = &v
			}
			if meta.NotifiedAt != nil {
				v := *meta.NotifiedAt
				rec.NotifiedAt = &v
			}
			if meta.ClearBlocked {
				rec.BlockedSince = nil
				rec.NotifiedAt = nil
			}
		}
		nodeRecords = append(nodeRecords, rec)
	}

	return store.DAGStepMutation{
		DAGRunID:       runRec.ID,
		Run:            &runRec,
		NodeStates:     nodeRecords,
		NewAttempts:    newAttempts,
		FinishAttempts: finishAttempts,
		EventKind:      "DAGRunUpdated",
	}
}

func formatDAGError(code, msg string) string {
	code = strings.TrimSpace(code)
	msg = strings.TrimSpace(msg)
	if code == "" {
		return msg
	}
	if msg == "" {
		return code
	}
	return fmt.Sprintf("%s: %s", code, msg)
}

func isDAGErrorCode(s string) bool {
	if s == "" || len(s) > 48 {
		return false
	}
	for _, r := range s {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '_' {
			continue
		}
		return false
	}
	return true
}
