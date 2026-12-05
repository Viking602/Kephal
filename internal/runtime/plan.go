package runtime

import (
	"strings"

	"github.com/MoeForge/moego/json"
)

// PlanStep is the canonical cross-agent checklist item exchanged between runtime
// adapters (AGY, Claude Code, Codex, DimAgent) and the Kephal UI.
type PlanStep struct {
	Step     string `json:"step"`
	Status   string `json:"status"`
	Priority string `json:"priority,omitempty"`
}

func normalizePlanStepPriority(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "high", "medium", "low":
		return strings.ToLower(strings.TrimSpace(raw))
	default:
		return ""
	}
}

// NormalizePlanStepStatus maps agent-specific step states onto Kephal's five
// canonical states: completed, inProgress, failed, skipped, or pending.
func NormalizePlanStepStatus(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "completed", "done", "finished", "success":
		return "completed"
	case "in_progress", "inprogress", "running", "active":
		return "inProgress"
	case "failed", "error":
		return "failed"
	case "skipped", "skip", "cancelled", "canceled":
		return "skipped"
	default:
		return "pending"
	}
}

// FormatPlanPayload serializes normalized steps (and optional explanation) into the
// canonical JSON text stored on Kind="plan" timeline entries, along with its overall
// lifecycle status ("inProgress", "completed", or "failed").
func FormatPlanPayload(steps []PlanStep, explanation string) (text string, status string, ok bool) {
	clean := make([]PlanStep, 0, len(steps))
	hasActiveOrPending := false
	hasFailed := false
	for _, st := range steps {
		label := strings.TrimSpace(st.Step)
		if label == "" {
			continue
		}
		norm := NormalizePlanStepStatus(st.Status)
		switch norm {
		case "inProgress", "pending":
			hasActiveOrPending = true
		case "failed":
			hasFailed = true
		}
		clean = append(clean, PlanStep{
			Step:     label,
			Status:   norm,
			Priority: normalizePlanStepPriority(st.Priority),
		})
	}
	expl := strings.TrimSpace(explanation)
	if len(clean) == 0 && expl == "" {
		return "", "", false
	}
	payload := map[string]any{}
	if expl != "" {
		payload["explanation"] = expl
	}
	if len(clean) > 0 {
		payload["steps"] = clean
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return "", "", false
	}
	status = "inProgress"
	if len(clean) > 0 && !hasActiveOrPending {
		if hasFailed {
			status = "failed"
		} else {
			status = "completed"
		}
	}
	return string(raw), status, true
}

func normalizePlanToolName(name string) string {
	low := strings.ToLower(strings.TrimSpace(name))
	if low == "" {
		return ""
	}
	if idx := strings.LastIndex(low, "__"); idx >= 0 && idx+2 < len(low) {
		low = low[idx+2:]
	}
	if idx := strings.LastIndexAny(low, ":/"); idx >= 0 && idx+1 < len(low) {
		low = low[idx+1:]
	}
	return strings.TrimSpace(low)
}

// IsPlanToolName reports whether a tool invocation updates the agent's live step checklist.
func IsPlanToolName(name string) bool {
	switch normalizePlanToolName(name) {
	case "update_steps", "update_plan", "todowrite", "todo_write":
		return true
	default:
		return false
	}
}

// DecodeStepsPlan parses plan/checklist payloads across AGY (`update_steps`, ACP `plan`),
// Claude Code (`TodoWrite`), Codex (`turn/plan/updated`, `update_plan`), and DimAgent
// (`TodoWrite` / `todo_write` with `todos` or `items`) into Kephal's canonical Kind="plan" JSON format.
func DecodeStepsPlan(raw json.RawMessage) (text string, status string, ok bool) {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" || trimmed == "null" {
		return "", "", false
	}
	type rawStep struct {
		Step       string `json:"step"`
		Title      string `json:"title"`
		Content    string `json:"content"`
		Text       string `json:"text"`
		ActiveForm string `json:"activeForm"`
		Status     string `json:"status"`
		Priority   string `json:"priority"`
	}
	convert := func(items []rawStep) []PlanStep {
		out := make([]PlanStep, 0, len(items))
		for _, it := range items {
			label := firstNonEmptyPlanText(it.Step, it.Title, it.Content, it.Text, it.ActiveForm)
			if label == "" {
				continue
			}
			out = append(out, PlanStep{
				Step:     label,
				Status:   it.Status,
				Priority: it.Priority,
			})
		}
		return out
	}

	var direct []rawStep
	if json.Unmarshal([]byte(trimmed), &direct) == nil && len(direct) > 0 {
		return FormatPlanPayload(convert(direct), "")
	}

	var wrapper struct {
		Explanation string    `json:"explanation"`
		Steps       []rawStep `json:"steps"`
		Entries     []rawStep `json:"entries"`
		Plan        []rawStep `json:"plan"`
		Todos       []rawStep `json:"todos"`
		Items       []rawStep `json:"items"`
	}
	if json.Unmarshal([]byte(trimmed), &wrapper) != nil {
		return "", "", false
	}
	var items []rawStep
	switch {
	case len(wrapper.Steps) > 0:
		items = wrapper.Steps
	case len(wrapper.Entries) > 0:
		items = wrapper.Entries
	case len(wrapper.Plan) > 0:
		items = wrapper.Plan
	case len(wrapper.Todos) > 0:
		items = wrapper.Todos
	case len(wrapper.Items) > 0:
		items = wrapper.Items
	}
	return FormatPlanPayload(convert(items), wrapper.Explanation)
}

func firstNonEmptyPlanText(vals ...string) string {
	for _, v := range vals {
		if s := strings.TrimSpace(v); s != "" {
			return s
		}
	}
	return ""
}
