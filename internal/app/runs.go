package app

import (
	"errors"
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

func (a *App) promoteRun(commandID string, p PromoteRunParams, commit commitCommand) (any, error) {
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
		control := a.active[active.ID]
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
			control <- a.steerControl(t, res.SteerID, q)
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
		if a.subagents != nil {
			a.subagents.cancelRun(res.InterruptedRunID, 0)
		}
		if controls := a.active[res.InterruptedRunID]; controls != nil {
			offer(controls, agent.Control{Kind: "cancel"})
		}
	}
	return out, err
}

// Called while the mutation holds a.mu.
func (a *App) steerControl(t domain.Thread, id string, msg domain.Run) agent.Control {
	body := msg.Input
	if t.Runtime == "codex" && (len(msg.Delegations) > 0 || len(domain.ParseAgentMentions(body)) > 0) {
		body = a.delegationContextWithSettings(t, true, msg.Delegations, body, body, a.settings)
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
