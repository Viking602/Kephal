package app

import (
	"context"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
	"kephal/internal/workspace"
	"kephal/internal/workspace/webcheck"
)

type BrowserParams struct {
	ThreadID string
	Spec     webcheck.Spec
}

type BrowserArtifact struct {
	SnapshotDigest string
	Evidence       webcheck.Evidence
}

type serviceOutput struct{ sink *streamSink }

func (w serviceOutput) Write(p []byte) (int, error) {
	return len(p), w.sink.Update(agent.Update{ID: "dev-service", Kind: "tool", Title: "Development service",
		Text: strings.ToValidUTF8(string(p), "�"), Append: true})
}

func (a *App) browser(ctx context.Context, t domain.Thread, r domain.Run, sink *streamSink, controls <-chan agent.Control) (agent.Outcome, *domain.Artifact) {
	var spec webcheck.Spec
	if err := json.Unmarshal([]byte(r.Input), &spec); err != nil {
		return agent.Result(domain.Failed, err.Error()), nil
	}
	if err := spec.Validate(); err != nil {
		return agent.Result(domain.Failed, err.Error()), nil
	}
	ctx, cancel := context.WithTimeout(ctx, 55*time.Second)
	defer cancel()
	interrupted := make(chan struct{})
	done := make(chan struct{})
	defer close(done)
	go func() {
		select {
		case <-done:
		case <-ctx.Done():
		case <-controls:
			close(interrupted)
			cancel()
		}
	}()
	before, err := workspace.Capture(ctx, t)
	if err == nil {
		err = sink.Started("")
	}
	if err != nil {
		return agent.Result(domain.Failed, err.Error()), nil
	}
	evidence, err := func() (webcheck.Evidence, error) {
		closeService, err := workspace.LaunchService(ctx, t.Worktree, spec.URL, spec.Service, serviceOutput{sink})
		if err != nil {
			return webcheck.Evidence{}, err
		}
		defer closeService()
		return webcheck.Check(ctx, a.dataDir, spec)
	}()
	select {
	case <-interrupted:
		return agent.Result(domain.Interrupted, "The browser check was interrupted."), nil
	default:
	}
	if err != nil {
		return agent.Result(domain.Failed, err.Error()), nil
	}
	after, err := workspace.Capture(ctx, t)
	if err != nil || fingerprint(before) != fingerprint(after) {
		evidence.Passed, evidence.Detail = false, "The worktree changed during browser verification."
	}
	artifact, err := a.makeArtifact(r.ID, "browser", BrowserArtifact{SnapshotDigest: fingerprint(before), Evidence: evidence})
	if err != nil {
		return agent.Result(domain.Failed, err.Error()), nil
	}
	if !evidence.Passed {
		return agent.Result(domain.Failed, evidence.Detail), artifact
	}
	return agent.Result(domain.Completed, "Browser assertion passed."), artifact
}
