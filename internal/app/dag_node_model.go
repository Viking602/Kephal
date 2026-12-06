package app

import (
	"context"
	"fmt"
	"strings"

	"kephal/internal/domain"
	"kephal/internal/tern"
)

// dagNodeRuntime returns the agent runtime an agent node runs on.
func dagNodeRuntime(n tern.ResolvedNode) string {
	if rt := strings.ToLower(strings.TrimSpace(n.Runner)); rt != "" {
		return rt
	}
	return "claude"
}

// applyDAGNodeModel pins the node's model and effort onto the node thread. Empty
// fields keep the runtime defaults, exactly like a session started without a pick.
func (a *App) applyDAGNodeModel(ctx context.Context, thread *domain.Thread, n tern.ResolvedNode) error {
	if strings.TrimSpace(n.Model) == "" && strings.TrimSpace(string(n.Effort)) == "" {
		return nil
	}
	rt := thread.Runtime
	var matched *domain.ModelInfo
	if raw := strings.TrimSpace(n.Model); raw != "" {
		modelID, _, m, _, err := a.resolveSubagentModel(ctx, rt, raw)
		if err != nil {
			return err
		}
		thread.Model = modelID
		matched = m
	}
	if raw := strings.TrimSpace(string(n.Effort)); raw != "" {
		_, effective, _, err := resolveSubagentEffort(raw, matched, a.runtimeSettings().ConfigFor(rt))
		if err != nil {
			return err
		}
		thread.Effort = effective
	}
	return nil
}

// validateDAGNodeModels is the save-time check for node model/effort pins. Models
// are checked against the runtime catalog Kephal already has cached (no probing on
// save); when nothing is cached the model is accepted and resolved at run time.
func (a *App) validateDAGNodeModels(rw tern.ResolvedWorkflow) error {
	settings := a.runtimeSettings()
	var msgs []string
	for _, n := range rw.Nodes {
		model := strings.TrimSpace(n.Model)
		effRaw := strings.TrimSpace(string(n.Effort))
		if model == "" && effRaw == "" {
			continue
		}
		if n.RunnerKind != "agent" {
			msgs = append(msgs, fmt.Sprintf("node %q: model/effort only apply to agent runners (runner %q)", n.ID, n.Runner))
			continue
		}
		rt := dagNodeRuntime(n)
		effort, ok := normalizeSubagentEffortInput(effRaw)
		if !ok {
			msgs = append(msgs, fmt.Sprintf("node %q: unsupported effort %q (valid: low, medium, high, xhigh, max, ultra)", n.ID, effRaw))
			continue
		}
		if effort != domain.EffortDefault && model == "" {
			supported := domain.SupportedEfforts(rt)
			found := false
			for _, e := range supported {
				if e == effort {
					found = true
				}
			}
			if !found {
				msgs = append(msgs, fmt.Sprintf("node %q: runtime %s does not support effort %q", n.ID, rt, effort))
			}
		}
		if model == "" {
			continue
		}
		models := a.cachedRuntimes(settings, rt)[rt].Models
		if len(models) == 0 {
			continue
		}
		m, ok := matchModelFromCatalog(models, model)
		if !ok {
			msgs = append(msgs, fmt.Sprintf("node %q: model %q is not available for %s", n.ID, model, runtimeDisplayName(rt)))
			continue
		}
		if effort != domain.EffortDefault && len(m.Efforts) > 0 && !m.SupportsEffort(effort) {
			msgs = append(msgs, fmt.Sprintf("node %q: model %s does not support effort %q", n.ID, m.ID, effort))
		}
	}
	if len(msgs) > 0 {
		return fmt.Errorf("%w: %s", domain.ErrInvalid, strings.Join(msgs, "; "))
	}
	return nil
}
