package app

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"time"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
)

type pendingRunAbort struct {
	runID, threadID, detail string
}

func (a *App) forceAbortRun(r domain.Run, detail string) {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if err := a.db.ForceAbortRun(ctx, r.ID, r.ThreadID, detail); err != nil {
		a.mu.Lock()
		if a.pendingAborts == nil {
			a.pendingAborts = make(map[string]pendingRunAbort)
		}
		a.pendingAborts[r.ID] = pendingRunAbort{r.ID, r.ThreadID, detail}
		a.mu.Unlock()
		slog.Warn("run lease cleanup pending", "run", r.ID, "error", err)
	}
}

func (a *App) retryRunAbort(ctx context.Context) {
	a.mu.Lock()
	var abort pendingRunAbort
	for _, abort = range a.pendingAborts {
		break
	}
	a.mu.Unlock()
	if abort.runID == "" {
		return
	}
	ctx, cancel := context.WithTimeout(ctx, 500*time.Millisecond)
	defer cancel()
	err := a.db.ForceAbortRun(ctx, abort.runID, abort.threadID, abort.detail)
	if err == nil || errors.Is(err, domain.ErrConflict) {
		a.mu.Lock()
		delete(a.pendingAborts, abort.runID)
		a.mu.Unlock()
	}
}

func (a *App) changeRun(method, id string, commit commitCommand) (any, error) {
	var r domain.Run
	result, err := commit(func(c *store.Command) (any, error) {
		var err error
		if method == "run.reconcile" {
			return c.Reconcile(id)
		}
		r, err = c.Cancel(id)
		return r, err
	})
	if err == nil && r.State == domain.Cancelling {
		a.cancelHostAsksForRun(id)
		if a.subagents != nil {
			a.subagents.cancelRun(id, 0)
		}
		if !a.deliverRunCancel(id) {
			// Orphaned active run with no live worker: immediately release the thread lease.
			a.forceAbortRun(r, "Force-cancelled orphaned session run.")
			if updated, rerr := a.db.Run(r.ID); rerr == nil {
				return updated, nil
			}
		}
	}
	return result, err
}

const (
	PromoteFront     = "front"
	PromoteSteer     = "steer"
	PromoteInterrupt = "interrupt_and_run"
)

func QueuePromotionFor(q domain.Run, t domain.Thread, active domain.Run) PromoteRunParams {
	p := PromoteRunParams{RunID: q.ID, Mode: PromoteFront}
	if active.State != domain.Running && active.State != domain.Dispatching {
		return p
	}
	if canPromoteToSteer(q, t, active) {
		if active.State == domain.Running {
			p.Mode, p.ActiveRunID = PromoteSteer, active.ID
		}
		return p
	}
	return p
}

func canPromoteToSteer(q domain.Run, t domain.Thread, active domain.Run) bool {
	structured := len(q.Attachments)+len(q.Skills)+len(q.Delegations) > 0
	return active.Kind == "agent" && t.TaskID == "" && domain.RuntimeSupportsSteer(t.Runtime) &&
		(!structured || t.Runtime == "codex") && (structured || strings.TrimSpace(q.Input) != "")
}

func (a *App) promoteRun(ctx context.Context, commandID string, p PromoteRunParams, commit commitCommand) (any, error) {
	q, err := a.db.Run(p.RunID)
	if err != nil {
		return nil, err
	}
	if q.State != domain.Queued || q.Kind != "agent" || q.TaskID != "" {
		return nil, fmt.Errorf("%w: queued message is no longer pending", domain.ErrConflict)
	}
	t, err := a.db.Thread(q.ThreadID)
	if err != nil {
		return nil, err
	}

	active, err := a.db.ActiveRun(q.ThreadID)
	if err != nil && !errors.Is(err, domain.ErrNotFound) {
		return nil, err
	}
	if p.Mode == "" {
		p = QueuePromotionFor(q, t, active)
	}
	if p.Mode == PromoteSteer {
		unlock, err := a.lockEntity(ctx, "run:"+active.ID)
		if err != nil {
			return nil, err
		}
		defer unlock()
		control := a.activeControls(active.ID)
		// A stale button or a busy control channel must leave the message queued.
		if active.ID != p.ActiveRunID || active.State != domain.Running || active.ProviderID == "" ||
			!canPromoteToSteer(q, t, active) || control == nil || len(control) >= cap(control)-1 {
			return nil, fmt.Errorf("%w: the active turn cannot accept steering right now", domain.ErrConflict)
		}
		steerID := domain.Digest([]byte("promote-steer/" + commandID))[:24]
		var res store.PromoteResult
		out, err := commit(func(c *store.Command) (any, error) {
			var err error
			res, err = c.PromoteToSteer(q.ID, active.ID, steerID)
			return res, err
		})
		if err == nil && res.Mode == PromoteSteer {
			offer(control, a.steerControl(t, res.SteerID, q))
		}
		return out, err
	}

	var interruptRunID string
	switch p.Mode {
	case PromoteFront:
	case PromoteInterrupt:
		interruptRunID = p.ActiveRunID
	default:
		return nil, domain.ErrInvalid
	}
	var res store.PromoteResult
	out, err := commit(func(c *store.Command) (any, error) {
		var perr error
		res, perr = c.PromoteToFront(q.ID, interruptRunID)
		return res, perr
	})
	if err == nil && res.InterruptedRunID != "" {
		a.cancelHostAsksForRun(res.InterruptedRunID)
		if a.subagents != nil {
			a.subagents.cancelRun(res.InterruptedRunID, 0)
		}
		if !a.deliverRunCancel(res.InterruptedRunID) {
			a.forceAbortRun(domain.Run{ID: res.InterruptedRunID, ThreadID: q.ThreadID}, "Force-cancelled orphaned session run.")
		}
	}
	return out, err
}

func (a *App) steerControl(t domain.Thread, id string, msg domain.Run) agent.Control {
	body := msg.Input
	if t.Runtime == "codex" && (len(msg.Delegations) > 0 || len(domain.ParseAgentMentions(body)) > 0) {
		body = a.delegationContextWithSettings(t, true, msg.Delegations, body, body, a.runtimeSettings())
	}
	return agent.Control{Kind: "steer", ID: id, Text: body, Attachments: msg.Attachments, Skills: msg.Skills}
}

func offer(ch chan agent.Control, c agent.Control) bool {
	select {
	case ch <- c:
		return true
	default:
		return false
	}
}

func (a *App) decide(ctx context.Context, p ApprovalParams, commit commitCommand) (any, error) {
	approval, err := a.db.Approval(p.ID)
	if err != nil {
		return nil, err
	}
	if a.isHostAskApproval(p.ID) {
		result, err := commit(func(c *store.Command) (any, error) { return c.Decide(p.ID, p.Digest, p.Decision) })
		if err == nil {
			a.deliverHostAskDecision(p.ID, p.Decision)
		}
		return result, err
	}
	unlock, err := a.lockEntity(ctx, "run:"+approval.RunID)
	if err != nil {
		return nil, err
	}
	defer unlock()
	controls := a.activeControls(approval.RunID)
	if controls == nil || len(controls) >= cap(controls)-1 {
		return nil, domain.ErrConflict
	}
	result, err := commit(func(c *store.Command) (any, error) { return c.Decide(p.ID, p.Digest, p.Decision) })
	if err == nil {
		offer(controls, agent.Control{Kind: "approval", ID: p.ID, Decision: p.Decision})
	}
	return result, err
}
