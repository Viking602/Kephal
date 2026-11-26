package app

import (
	"context"

	"vortex/internal/domain"
	"vortex/internal/ipc"
	"vortex/internal/judge"
)

type JudgeHealth = judge.HealthStatus
type JudgeRequest = judge.Request
type JudgeResponse = judge.Response
type JudgeWorkflowResult = judge.WorkflowRunResult

func (a *App) judgeRPC(ctx context.Context, req ipc.Request) (any, error) {
	if a.judge == nil {
		return JudgeHealth{Diagnostic: "judge manager unavailable"}, nil
	}
	switch req.Method {
	case "judge.health":
		return a.judge.Health(ctx), nil
	case "judge.ensure":
		return a.judge.EnsureRunning(ctx)
	case "judge.decide":
		p, err := params[JudgeRequest](req)
		if err != nil {
			return nil, err
		}
		return a.judge.Decide(ctx, p)
	case "judge.run_demo":
		return a.judge.RunDemoWorkflow(ctx)
	default:
		return nil, domain.ErrInvalid
	}
}
