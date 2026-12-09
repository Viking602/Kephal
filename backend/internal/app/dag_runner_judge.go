package app

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/MoeForge/moego/json"

	"kephal/internal/judge"
)

// dagJudgeDecider abstracts judge.Manager.Decide so tests can inject doubles.
type dagJudgeDecider interface {
	Decide(ctx context.Context, req judge.Request) (judge.Response, error)
}

type dagJudgeRunner struct {
	engine *dagEngine
}

func (r *dagJudgeRunner) Run(ctx context.Context, attempt nodeAttemptSpec) ([]string, string, []string, error) {
	outs := attempt.Node.Outputs
	if len(outs) == 0 {
		return nil, "", nil, fmt.Errorf("judge node %q declares no outputs", attempt.Node.ID)
	}
	hasHuman := slices.Contains(outs, "human")

	criteria := make(map[string]string, len(outs))
	for _, p := range outs {
		criteria[p] = fmt.Sprintf("Select %q when upstream evidence satisfies the %q branch.", p, p)
	}
	instructions := strings.TrimSpace(renderDAGTemplateText(attempt.Node.Prompt, attempt.Goal, attempt.Props))
	if instructions == "" {
		instructions = fmt.Sprintf("Choose the next output branch among [%s] based on upstream summaries.", strings.Join(outs, ", "))
	}

	req := judge.Request{
		Model: attempt.Node.Runner,
		State: map[string]any{
			"goal":      attempt.Goal,
			"props":     attempt.Props,
			"upstreams": attempt.Upstreams,
		},
		Questions: map[string]judge.Question{
			"route": {
				Type:         "choice",
				Instructions: instructions,
				Criteria:     criteria,
			},
		},
	}

	decider := r.engine.getJudgeDecider()
	if decider == nil {
		msg := fmt.Sprintf("judge service unavailable for node %q", attempt.Node.ID)
		writeJudgeOutput(attempt.AttemptDir, req, nil, msg)
		if hasHuman {
			return []string{"human"}, msg + "; escalated to human", nil, nil
		}
		return nil, msg, nil, fmt.Errorf("%s", msg)
	}

	resp, err := decider.Decide(ctx, req)
	if err != nil {
		msg := fmt.Sprintf("judge service error on node %q: %v", attempt.Node.ID, err)
		writeJudgeOutput(attempt.AttemptDir, req, nil, msg)
		if hasHuman {
			return []string{"human"}, truncateDAGSummary(msg+"; escalated to human", dagNodeSummaryMaxRunes), nil, nil
		}
		return nil, truncateDAGSummary(msg, dagNodeSummaryMaxRunes), nil, err
	}

	ans, ok := resp.Answers["route"]
	if !ok {
		for _, first := range resp.Answers {
			ans = first
			ok = true
			break
		}
	}
	choice := strings.TrimSpace(ans.Choice)
	if !ok || choice == "" || !slices.Contains(outs, choice) {
		msg := fmt.Sprintf("judge returned invalid choice %q (valid: %v)", choice, outs)
		writeJudgeOutput(attempt.AttemptDir, req, &resp, msg)
		if hasHuman {
			return []string{"human"}, msg + "; escalated to human", nil, nil
		}
		return nil, msg, nil, fmt.Errorf("%s", msg)
	}

	minConf := attempt.Node.MinConfidence
	if minConf > 0 && ans.Confidence < minConf && hasHuman {
		msg := fmt.Sprintf("judge selected %q with low confidence %.2f < %.2f; escalated to human", choice, ans.Confidence, minConf)
		writeJudgeOutput(attempt.AttemptDir, req, &resp, msg)
		return []string{"human"}, msg, nil, nil
	}

	summary := fmt.Sprintf("judge selected %q (confidence=%.2f)", choice, ans.Confidence)
	writeJudgeOutput(attempt.AttemptDir, req, &resp, summary)
	return []string{choice}, summary, nil, nil
}

func writeJudgeOutput(attemptDir string, req judge.Request, resp *judge.Response, summary string) {
	if attemptDir == "" {
		return
	}
	_ = os.MkdirAll(attemptDir, 0o700)
	payload := map[string]any{
		"summary": summary,
		"request": req,
	}
	if resp != nil {
		payload["response"] = resp
	}
	if b, err := json.MarshalIndent(payload, "", "  "); err == nil {
		_ = os.WriteFile(filepath.Join(attemptDir, "output.md"), append(b, '\n'), 0o600)
	}
}
