package app

import (
	"fmt"
	"strings"

	"vortex/internal/domain"
	agent "vortex/internal/runtime"
	"vortex/internal/store"
)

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
		if controls := a.active[id]; controls != nil {
			offer(controls, agent.Control{Kind: "cancel"})
		}
	}
	return result, err
}

func (a *App) promoteRun(commandID, queuedRunID string, commit commitCommand) (any, error) {
	q, err := a.db.Run(queuedRunID)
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

	// If the runtime supports mid-turn steering (Codex, AGY) and has a live running turn
	// on this thread, atomically promote the queued message straight into an in-flight
	// steer without interrupting the turn — unless it carries structured delegations,
	// attachments, skills, or empty text, which require a full delegated run.
	if len(q.Delegations) == 0 && len(q.Attachments) == 0 && len(q.Skills) == 0 && strings.TrimSpace(q.Input) != "" {
		if active, err := a.db.ActiveRun(q.ThreadID); err == nil &&
			active.State == domain.Running && active.ProviderID != "" &&
			active.Kind == "agent" && domain.RuntimeSupportsSteer(t.Runtime) && t.TaskID == "" {
			if control := a.active[active.ID]; control != nil && len(control) < cap(control)-1 {
				steerID := domain.Digest([]byte("promote-steer/" + commandID))[:24]
				var res store.PromoteResult
				out, err := commit(func(c *store.Command) (any, error) {
					var perr error
					res, perr = c.PromoteToSteer(queuedRunID, active.ID, steerID)
					return res, perr
				})
				if err == nil && res.Mode == "steer" {
					control <- agent.Control{Kind: "steer", ID: res.SteerID, Text: res.Text}
				}
				return out, err
			}
		}
	}

	// Otherwise reorder the queued message to the very front and interrupt any active turn
	// so the scheduler immediately dispatches this message next.
	var res store.PromoteResult
	out, err := commit(func(c *store.Command) (any, error) {
		var perr error
		res, perr = c.PromoteToFront(queuedRunID)
		return res, perr
	})
	if err == nil && res.InterruptedRunID != "" {
		if a.subagents != nil {
			a.subagents.cancelRun(res.InterruptedRunID, 0)
		}
		if controls := a.active[res.InterruptedRunID]; controls != nil {
			offer(controls, agent.Control{Kind: "cancel"})
		}
	}
	return out, err
}

func offer(ch chan agent.Control, c agent.Control) bool {
	select {
	case ch <- c:
		return true
	default:
		return false
	}
}

func (a *App) decide(p ApprovalParams, commit commitCommand) (any, error) {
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
	controls := a.active[approval.RunID]
	if controls == nil || len(controls) >= cap(controls)-1 {
		return nil, domain.ErrConflict
	}
	result, err := commit(func(c *store.Command) (any, error) { return c.Decide(p.ID, p.Digest, p.Decision) })
	if err == nil {
		controls <- agent.Control{Kind: "approval", ID: p.ID, Decision: p.Decision}
	}
	return result, err
}
